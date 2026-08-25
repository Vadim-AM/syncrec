import AudioToolbox
import AVFoundation
import CSyncRecException

/// Captures microphone input via AVAudioEngine, pinned to a specific device
/// (auto-selected call mic / built-in by default, or a user-chosen one),
/// resamples to 48 kHz mono and writes through `CAFWriter`.
///
/// All state mutation happens on `workQueue`, and the public entry points
/// are asynchronous with completions — they never block the caller.
/// engine.start() can wedge forever inside the HAL when the TCC grant is
/// out of sync (seen live: main thread deadlocked waiting on this queue),
/// so callers pair these with a timeout + `forceDetachWriter()`.
final class MicCapture: @unchecked Sendable {
    enum CaptureError: Error, LocalizedError {
        case deviceNotFound(String)
        case audioUnitUnavailable
        case deviceBindFailed(OSStatus)
        case engineStartFailed(Error)
        case rebuildLimitReached
        /// The device answered with a zero audio format — typically a
        /// Bluetooth headset that hasn't finished switching into call mode.
        case deviceNotReady(String)
        /// AVFoundation отказала Objective-C исключением (перехвачено, а не
        /// уронило процесс) — обычно смена формата устройства на лету.
        case tapRejected(String)

        var errorDescription: String? {
            switch self {
            case .deviceNotFound(let hint): return "Микрофон не найден: \(hint)"
            case .audioUnitUnavailable: return "AudioUnit входного узла недоступен"
            case .deviceBindFailed(let status): return "Не удалось привязать устройство ввода (OSStatus \(status))"
            case .engineStartFailed(let error): return "Не удалось запустить аудио-движок: \(error.localizedDescription)"
            case .deviceNotReady(let name): return "Микрофон «\(name)» ещё не готов — подожди пару секунд и повтори"
            case .rebuildLimitReached: return "Микрофонный тракт нестабилен (лимит пересозданий исчерпан)"
            case .tapRejected(let reason): return "Аудио-движок отклонил захват: \(reason)"
            }
        }
    }

    var onLevel: ((Float) -> Void)?
    var onFirstBuffer: ((Date) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onDeviceResolved: ((String) -> Void)?

    private let logger = Log.logger("MicCapture")
    private let workQueue = DispatchQueue(label: "com.syncrec.mic.work")

    private var engine = AVAudioEngine()
    private var writer: CAFWriter?
    private let resampler = StreamResampler()
    private let levelMeter = LevelMeter()

    private var preferredDeviceUID: String?
    private var everReportedFirstBuffer = false
    private var configChangeObserver: NSObjectProtocol?
    private var rebuildsThisSession = 0
    private let maxRebuildsPerSession = 3

    private let stateLock = NSLock()
    private var _isRunning = false

    private(set) var isRunning: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isRunning }
        set { stateLock.lock(); _isRunning = newValue; stateLock.unlock() }
    }

    // MARK: - Public API (asynchronous, never blocks the caller)

    func startAsync(
        writingTo url: URL,
        preferredDeviceUID: String?,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        workQueue.async { [self] in
            guard !isRunning else {
                completion(.success(()))
                return
            }
            self.preferredDeviceUID = preferredDeviceUID
            everReportedFirstBuffer = false
            rebuildsThisSession = 0
            do {
                writer = try CAFWriter(url: url)
                try attachEngine()
            } catch {
                writer?.close()
                writer = nil
                completion(.failure(error))
                return
            }
            isRunning = true
            observeConfigurationChanges()
            completion(.success(()))
        }
    }

    func stopAsync(completion: @escaping @Sendable () -> Void) {
        workQueue.async { [self] in
            teardown()
            completion()
        }
    }

    /// Last-resort cleanup when stopAsync/startAsync times out (work queue
    /// wedged inside a stuck engine.start()): closes the writer so finalize
    /// can proceed with whatever was written. The wedged engine, if it ever
    /// unwedges, writes into a closed writer — a guarded no-op.
    func forceDetachWriter() {
        isRunning = false
        writer?.close() // CAFWriter is internally locked

        // Уборка ставится в очередь, а не делается здесь. Причина: сюда
        // приходят с главного потока, а очередь заклинена внутри HAL —
        // `engine.stop()` отсюда рискует заклинить и вызывающий поток тоже.
        // Если очередь когда-нибудь разгребётся, движок остановится там.
        //
        // Без этого движок оставался жить до конца процесса: `teardown()`
        // начинается с `guard isRunning`, а мы его только что сбросили, так
        // что ни removeTap, ни engine.stop, ни снятие наблюдателя не
        // случались уже никогда.
        workQueue.async { [self] in
            removeConfigurationObserver()
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    // MARK: - Work-queue internals

    private func teardown() {
        guard isRunning else { return }
        isRunning = false
        removeConfigurationObserver()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // Закрываем, но ссылку НЕ обнуляем: `writer` читается из аудио-потока,
        // и обнуление ссылки — гонка, пусть и в узком окне после removeTap.
        // Закрытый CAFWriter уже безопасен — write() по нему штатный no-op, а
        // сама ссылка переприсвоится на следующем старте.
        writer?.close()
    }

    /// nil preferredDeviceUID (Settings "Авто") или пропавший UID (устройство
    /// отключили) уходят в autoSelectInputDevice() — берём мик активного
    /// звонка, иначе встроенный. Ошибка бросается, только если вообще нечего
    /// открыть.
    private func resolveDevice() throws -> (id: AudioDeviceID, uid: String) {
        if let preferredDeviceUID {
            if let id = CoreAudioUtils.deviceID(forUID: preferredDeviceUID) {
                return (id, preferredDeviceUID)
            }
            logger.warning("Preferred mic UID unavailable (device unplugged?), falling back to auto-select: \(preferredDeviceUID, privacy: .public)")
        }
        if let auto = CoreAudioUtils.autoSelectInputDevice() {
            return (auto.id, auto.uid)
        }
        if let builtIn = CoreAudioUtils.findBuiltInInputDevice() {
            return builtIn
        }
        throw CaptureError.deviceNotFound("встроенный микрофон не найден, выбранное устройство недоступно")
    }

    private func bindInputDevice(_ deviceID: AudioDeviceID) throws {
        guard let audioUnit = engine.inputNode.audioUnit else {
            throw CaptureError.audioUnitUnavailable
        }
        var mutableDeviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw CaptureError.deviceBindFailed(status) }
    }

    private func attachEngine() throws {
        let device = try resolveDevice()
        let deviceName = CoreAudioUtils.deviceName(device.id) ?? device.uid
        try bindInputDevice(device.id)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)

        // A device that isn't ready yet reports a zero format, and `installTap`
        // answers that with an Objective-C exception. Crashed live 17.08 on a
        // Bluetooth headset already held by the call app.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Log.file("mic", "устройство не готово (формат \(format.sampleRate) Гц, \(format.channelCount) кан.) — старт отменён")
            throw CaptureError.deviceNotReady(deviceName)
        }

        // format: nil, а не прочитанный выше `format`, — сознательно.
        // Проверка выше закрыла только нулевой формат; настоящей причиной
        // трёх крашей 24-25.08 была ГОНКА: AirPods переключаются между A2DP и
        // HFP ровно в момент старта звонка, и формат узла успевает смениться
        // между чтением и установкой тапа. С nil движок берёт свой формат
        // сам, атомарно, и рассинхронизировать нечего. Резампler смену
        // формата на лету уже переваривает — ради этого он и писался
        // (StreamResampler: converter пересоздаётся при новом входном формате).
        //
        // Поверх — перехват NSException: Swift их не ловит, а AVFoundation
        // бросает не только отсюда. Без него исключение уходит в
        // std::terminate и убивает процесс вместе с недописанной встречей.
        if let error = SyncRecCatchException({
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
                self?.handleBuffer(buffer)
            }
        }) {
            Log.file("mic", "installTap отклонён: \(error.localizedDescription)")
            throw CaptureError.tapRejected(error.localizedDescription)
        }

        engine.prepare()
        var startError: Error?
        if let exception = SyncRecCatchException({
            do { try self.engine.start() } catch { startError = error }
        }) {
            input.removeTap(onBus: 0)
            Log.file("mic", "engine.start отклонён: \(exception.localizedDescription)")
            throw CaptureError.tapRejected(exception.localizedDescription)
        }
        if let startError {
            input.removeTap(onBus: 0)
            throw CaptureError.engineStartFailed(startError)
        }

        // Логируем ПОСЛЕ установки тапа, а не до: Log.file открывает и
        // закрывает файловый дескриптор, и раньше этот вызов стоял ровно
        // между чтением формата и installTap — то есть сам растягивал окно
        // гонки, из-за которой приложение и падало.
        Log.file("mic", "устройство: \(deviceName)")
        onDeviceResolved?(deviceName)
    }

    private func handleBuffer(_ buffer: AVAudioPCMBuffer) {
        if !everReportedFirstBuffer {
            everReportedFirstBuffer = true
            onFirstBuffer?(Date())
        }
        guard let resampled = resampler.resample(buffer) else { return }
        levelMeter.update(with: resampled)
        onLevel?(levelMeter.currentLevel)
        writer?.write(resampled)
    }

    // MARK: - Reconfiguration

    private func observeConfigurationChanges() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { self?.rebuildEngine() }
        }
    }

    private func removeConfigurationObserver() {
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
    }

    /// Route changed under us (device unplugged, sample rate renegotiated).
    /// AVAudioEngine instances can't be restarted after such a change —
    /// reusing one crashes in `installTapOnBus` — so this builds a fresh
    /// engine, re-resolves the device and reinstalls the tap on the SAME
    /// CAFWriter (the file keeps growing, it isn't recreated).
    private func rebuildEngine() {
        guard isRunning else { return }
        // Never "repair" an engine that hasn't produced a single buffer: a
        // config change during a wedged start (TCC grant out of sync) would
        // just wedge another engine.start() on the same HAL mutex.
        guard everReportedFirstBuffer else {
            logger.warning("Config change before first mic buffer — skipping rebuild")
            return
        }
        guard rebuildsThisSession < maxRebuildsPerSession else {
            logger.error("Mic rebuild limit (\(self.maxRebuildsPerSession)) reached, giving up for this session")
            onFailure?(CaptureError.rebuildLimitReached)
            return
        }
        rebuildsThisSession += 1
        logger.notice("Audio engine configuration changed, rebuilding (attempt \(self.rebuildsThisSession))")

        // `object:` in addObserver is captured by value at registration time,
        // so it still points at the discarded engine after we swap it below —
        // re-subscribe against the new instance or future notifications are
        // silently dropped.
        removeConfigurationObserver()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()

        do {
            try attachEngine()
            observeConfigurationChanges()
        } catch {
            logger.error("Mic rebuild failed: \(error, privacy: .public)")
            onFailure?(error)
        }
    }

    deinit {
        removeConfigurationObserver()
    }
}
