import AudioToolbox
import AVFoundation
import os
import CoreAudio

/// Captures all system audio output via a Core Audio process tap into a
/// private aggregate device, resamples to 48 kHz mono and writes through
/// `CAFWriter`. First `start()` triggers the one-time "Screen & System Audio
/// Recording" TCC prompt.
final class SystemAudioCapture: @unchecked Sendable {
    enum CaptureError: Error, LocalizedError {
        case unsupportedOSVersion
        case tapCreationFailed(OSStatus)
        case tapFormatUnreadable(OSStatus)
        case outputDeviceUnavailable
        case aggregateCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)
        case watchdogTimeout

        var errorDescription: String? {
            switch self {
            case .unsupportedOSVersion: return "Захват системного звука требует macOS 14.4 или новее"
            case .tapCreationFailed(let s): return "Не удалось создать захват системного звука (OSStatus \(s))"
            case .tapFormatUnreadable(let s): return "Не удалось прочитать формат тапа (OSStatus \(s))"
            case .outputDeviceUnavailable: return "Устройство вывода по умолчанию недоступно"
            case .aggregateCreationFailed(let s): return "Не удалось создать агрегированное устройство (OSStatus \(s))"
            case .ioProcCreationFailed(let s): return "Не удалось создать IO-процесс (OSStatus \(s))"
            case .deviceStartFailed(let s): return "Не удалось запустить устройство (OSStatus \(s))"
            case .watchdogTimeout: return "Системный звук не поступил в течение 2 секунд после запуска"
            }
        }
    }

    var onLevel: ((Float) -> Void)?
    var onFirstBuffer: ((Date) -> Void)?
    var onFailure: ((Error) -> Void)?

    private let logger = Log.logger("SystemAudioCapture")
    // Own serial queue for the IO block — a nil queue silently fails to
    // register the block on macOS 26.
    private let ioQueue = DispatchQueue(label: "com.syncrec.systemtap.io", qos: .userInitiated)
    // All setup/teardown runs here; public entry points are asynchronous so
    // a wedged HAL call can never freeze the caller (the main actor).
    private let controlQueue = DispatchQueue(label: "com.syncrec.systemtap.control")

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?

    private var writer: CAFWriter?
    private var fileURL: URL?
    private let resampler = StreamResampler()
    private let levelMeter = LevelMeter()
    private let silenceDetector = SilenceDetector()

    // `everReportedFirstBuffer` gates onFirstBuffer to fire exactly once per
    // capture lifetime (the controller uses it to align tracks — refiring it
    // after a mid-session rebuild would corrupt that alignment).
    // `attemptProducedBuffer` resets on every start()/rebuild() attempt and
    // drives the watchdog, independent of whether an earlier attempt ever
    // succeeded.
    /// Момент последнего буфера от IOProc. Единственный надёжный признак
    /// живого тапа: пока он жив, буферы идут ~10 раз в секунду ВНЕ
    /// зависимости от того, звучит ли что-нибудь — молчащий Discord отдаёт
    /// цифровые нули, но отдаёт их исправно. Мёртвый тап перестаёт вызывать
    /// IOProc вовсе, и отличить одно от другого по содержимому сэмплов
    /// нельзя в принципе (чем и объяснялись 383 ложные тревоги за 11 дней).
    ///
    /// `OSAllocatedUnfairLock` вместо NSLock: сюда пишут из аудио-потока.
    private let lastBufferClock = OSAllocatedUnfairLock<Date?>(initialState: nil)

    /// Сколько прошло с последнего буфера; nil — тап ещё ничего не отдавал.
    var secondsSinceLastBuffer: TimeInterval? {
        lastBufferClock.withLock { last in
            last.map { Date().timeIntervalSince($0) }
        }
    }

    private var everReportedFirstBuffer = false
    private var attemptProducedBuffer = false
    private var watchdogFired = false
    private var loggedBufferShape = false

    private(set) var isRunning = false

    var isSuspectedSilent: Bool { silenceDetector.isSuspectedSilent }

    /// Fired when the system channel has been digitally silent long enough to
    /// be worth telling the person about, and again when sound returns. The
    /// controller turns the first into a notification: during a call nobody
    /// watches the menu bar, and a dead tap is otherwise indistinguishable
    /// from a quiet moment until the recording is over.
    var onSilenceStarted: (@Sendable () -> Void)? {
        get { silenceDetector.onSilenceStarted }
        set { silenceDetector.onSilenceStarted = newValue }
    }

    var onSilenceEnded: (@Sendable () -> Void)? {
        get { silenceDetector.onSilenceEnded }
        set { silenceDetector.onSilenceEnded = newValue }
    }

    // MARK: - Public API (asynchronous, never blocks the caller)

    func startAsync(writingTo url: URL, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        controlQueue.async { [self] in
            do {
                try startLocked(writingTo: url)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stopAsync(completion: @escaping @Sendable () -> Void) {
        controlQueue.async { [self] in
            stopLocked()
            completion()
        }
    }

    func rebuildAsync(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        controlQueue.async { [self] in
            do {
                try rebuildLocked()
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Last-resort cleanup when a stop/start times out (control queue wedged
    /// inside a HAL call): closes the writer so finalize can proceed; the
    /// wedged call, if it ever returns, writes into a closed writer (no-op).
    func forceDetachWriter() {
        writer?.close() // CAFWriter is internally locked
    }

    // MARK: - Control-queue internals

    private func startLocked(writingTo url: URL) throws {
        guard !isRunning else { return }
        everReportedFirstBuffer = false
        attemptProducedBuffer = false
        watchdogFired = false
        loggedBufferShape = false
        fileURL = url

        writer = try CAFWriter(url: url)

        do {
            try setupTapAndAggregate()
            try installIOProcAndStart()
        } catch {
            teardownAudioObjects()
            writer?.close()
            writer = nil
            throw error
        }

        isRunning = true
    }

    /// Tears down the tap/aggregate and rebuilds them against the current
    /// default output device — used when `DeviceMonitor` reports the output
    /// route changed. The `.caf` writer is NOT recreated: the same file keeps
    /// being appended to, so a successful retry just resumes writing (any gap
    /// while down is accepted, not padded).
    private func rebuildLocked() throws {
        teardownAudioObjects()
        attemptProducedBuffer = false
        watchdogFired = false
        lastBufferClock.withLock { $0 = nil }
        // If the original start() failed, it closed the writer on its way
        // out — recreate it here so a successful rebuild actually writes
        // audio again, and mark the capture running so a later stop() tears
        // the tap down instead of leaking it past the recording session.
        if writer == nil, let fileURL {
            writer = try CAFWriter(url: fileURL)
        }
        // Откат при частичном отказе — как в startLocked. Без него тап,
        // созданный до падения на агрегате, оставался жить: stopLocked
        // выходил по `guard isRunning`, а isRunning здесь ещё false.
        do {
            try setupTapAndAggregate()
            try installIOProcAndStart()
        } catch {
            teardownAudioObjects()
            throw error
        }
        isRunning = true
    }

    private func stopLocked() {
        // teardown БЕЗ guard на isRunning: после неудачной пересборки флаг
        // остаётся false, а тап и агрегат вполне могут быть созданы — раньше
        // они в этом случае переживали остановку записи и висели до конца
        // процесса.
        isRunning = false
        teardownAudioObjects()
        writer?.close()
        writer = nil
        lastBufferClock.withLock { $0 = nil }
    }

    // MARK: - Setup

    private func setupTapAndAggregate() throws {
        guard #available(macOS 14.4, *) else {
            throw CaptureError.unsupportedOSVersion
        }

        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard status == noErr else { throw CaptureError.tapCreationFailed(status) }
        tapID = newTapID

        var asbd = AudioStreamBasicDescription()
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw CaptureError.tapFormatUnreadable(status)
        }
        tapFormat = format
        // Формат тапа в лог: рассинхрон частоты выглядит как ускоренная,
        // «мультяшная» речь собеседников и дорожка, оборвавшаяся раньше
        // времени, — но в логе до 19.08 не было ничего, по чему это можно
        // было бы отличить от умершего тапа.
        Log.file("system", "формат тапа: \(Int(format.sampleRate)) Гц, \(format.channelCount) кан.")

        guard let outputDeviceID = CoreAudioUtils.defaultOutputDeviceID(),
              let outputUID = CoreAudioUtils.deviceUID(outputDeviceID) else {
            throw CaptureError.outputDeviceUnavailable
        }

        let aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SyncRec-Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ]
        ]

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &newAggregateID)
        guard status == noErr else { throw CaptureError.aggregateCreationFailed(status) }
        aggregateID = newAggregateID

        // Частота агрегата задаётся явно, а формат тапа перечитывается после
        // этого.
        //
        // Иначе бывает так: тап рапортует 48 кГц, а данные идут с частотой
        // sub-device — Bluetooth-гарнитура в режиме звонка работает на 24 кГц.
        // За секунду реального времени приходит вдвое меньше кадров, чем
        // заявлено, и час разговора записывается как полчаса: голоса выше,
        // речь быстрее, дорожка обрывается на середине. Замерено на четырёх
        // записях подряд 18-19.08, отношение длин ровно 2.0; вмешательств в
        // захват при этом не было ни одного, так что дело не в пересборках.
        let actualRate = aggregateSampleRate(fallback: format.sampleRate)
        if abs(actualRate - format.sampleRate) > 1 {
            // Агрегат не принял запрошенную частоту — верим ему, а не тапу:
            // темп данных задаёт устройство. Ресемплер приведёт что угодно
            // к 48 кГц моно.
            var alignedASBD = asbd
            alignedASBD.mSampleRate = actualRate
            if let alignedFormat = AVAudioFormat(streamDescription: &alignedASBD) {
                tapFormat = alignedFormat
            }
        }
        Log.file("system", "частота агрегата: \(Int(actualRate)) Гц, пишем как \(Int(tapFormat?.sampleRate ?? 0)) Гц")
    }

    /// Фактическая частота агрегата. Расхождение с форматом тапа означает,
    /// что данные пойдут не в том темпе, в каком мы их описываем.
    private func aggregateSampleRate(fallback desired: Double) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // ⛔ Частоту агрегата здесь НЕ задаём. Пробовали 19.08
        // (AudioObjectSetPropertyData на kAudioDevicePropertyNominalSampleRate):
        // устройство после этого перестаёт отдавать буферы вообще, watchdog
        // убивает захват через 2 секунды, пересборка ставит новый watchdog —
        // и так по кругу каждые 2 секунды всю запись. Канал собеседников
        // выходил пустым. Только читаем.
        let size = UInt32(MemoryLayout<Double>.size)
        var actual: Double = 0
        var actualSize = size
        let getStatus = AudioObjectGetPropertyData(aggregateID, &address, 0, nil, &actualSize, &actual)
        return getStatus == noErr && actual > 0 ? actual : desired
    }

    private func installIOProcAndStart() throws {
        guard #available(macOS 14.4, *) else {
            throw CaptureError.unsupportedOSVersion
        }
        guard let tapFormat else { throw CaptureError.tapFormatUnreadable(noErr) }

        var newProcID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, aggregateID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleIO(inInputData, format: tapFormat)
        }
        guard status == noErr, let newProcID else { throw CaptureError.ioProcCreationFailed(status) }
        ioProcID = newProcID

        let startStatus = AudioDeviceStart(aggregateID, newProcID)
        guard startStatus == noErr else { throw CaptureError.deviceStartFailed(startStatus) }

        // Watchdog: if nothing arrives within 2s this particular attempt is
        // stuck (seen with some Bluetooth outputs) — surface it as a failure
        // so the controller's retry/backoff cycle can try again, instead of
        // hanging silently forever.
        ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            if !self.attemptProducedBuffer && !self.watchdogFired {
                self.watchdogFired = true
                self.onFailure?(CaptureError.watchdogTimeout)
            }
        }
    }

    private func handleIO(_ inInputData: UnsafePointer<AudioBufferList>, format: AVAudioFormat) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInputData, deallocator: nil) else {
            return
        }

        // Разовый снимок первого буфера: как описан формат и что реально
        // пришло. Канал собеседников дважды записался вдвое быстрее реального
        // времени при формально верных 48 кГц - значит расходится не частота,
        // а трактовка раскладки буферов, и увидеть это можно только здесь.
        if !loggedBufferShape {
            loggedBufferShape = true
            let list = inInputData.pointee
            let asbd = format.streamDescription.pointee
            let shape = "буферов=\(list.mNumberBuffers) байт=\(list.mBuffers.mDataByteSize)"
                + " каналов_в_буфере=\(list.mBuffers.mNumberChannels)"
                + " frameLength=\(buffer.frameLength)"
                + " формат=\(Int(asbd.mSampleRate))Гц/\(asbd.mChannelsPerFrame)кан"
                + " bytesPerFrame=\(asbd.mBytesPerFrame)"
                + " interleaved=\(format.isInterleaved)"
            Log.file("system", "буфер тапа: " + shape)
        }

        attemptProducedBuffer = true
        lastBufferClock.withLock { $0 = Date() }
        if !everReportedFirstBuffer {
            everReportedFirstBuffer = true
            onFirstBuffer?(Date())
        }

        guard let resampled = resampler.resample(buffer) else { return }
        levelMeter.update(with: resampled)
        silenceDetector.observe(resampled)
        onLevel?(levelMeter.currentLevel)
        writer?.write(resampled)
    }

    // MARK: - Teardown

    /// Shared by stop() and rebuild(). Order matters: Stop before destroying
    /// the IO proc, aggregate before the tap it wraps.
    private func teardownAudioObjects() {
        if #available(macOS 14.4, *) {
            if let ioProcID {
                let stopStatus = AudioDeviceStop(aggregateID, ioProcID)
                let destroyStatus = AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                if stopStatus != noErr || destroyStatus != noErr {
                    Log.file("system", "IOProc: stop=\(stopStatus) destroy=\(destroyStatus)")
                }
                self.ioProcID = nil
            }
            // ID обнуляется только при успешном destroy: раньше он затирался
            // безусловно, и повторить неудавшееся разрушение было уже нечем —
            // объект утекал молча.
            if aggregateID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyAggregateDevice(aggregateID)
                if status == noErr {
                    aggregateID = AudioObjectID(kAudioObjectUnknown)
                } else {
                    Log.file("system", "не удалось разрушить агрегат: \(status)")
                }
            }
            if tapID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyProcessTap(tapID)
                if status == noErr {
                    tapID = AudioObjectID(kAudioObjectUnknown)
                } else {
                    Log.file("system", "не удалось разрушить тап: \(status)")
                }
            }
        }
    }

    deinit {
        teardownAudioObjects()
    }
}
