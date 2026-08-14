import AudioToolbox
import AVFoundation

/// Captures microphone input via AVAudioEngine, pinned to a specific device
/// (built-in mic by default, or a user-chosen one), resamples to 48 kHz mono
/// and writes through `CAFWriter`.
final class MicCapture: @unchecked Sendable {
    enum CaptureError: Error, LocalizedError {
        case deviceNotFound(String)
        case audioUnitUnavailable
        case deviceBindFailed(OSStatus)
        case engineStartFailed(Error)

        var errorDescription: String? {
            switch self {
            case .deviceNotFound(let hint): return "Микрофон не найден: \(hint)"
            case .audioUnitUnavailable: return "AudioUnit входного узла недоступен"
            case .deviceBindFailed(let status): return "Не удалось привязать устройство ввода (OSStatus \(status))"
            case .engineStartFailed(let error): return "Не удалось запустить аудио-движок: \(error.localizedDescription)"
            }
        }
    }

    var onLevel: ((Float) -> Void)?
    var onFirstBuffer: ((Date) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onDeviceResolved: ((String) -> Void)?

    private let logger = Log.logger("MicCapture")
    private let rebuildQueue = DispatchQueue(label: "com.syncrec.mic.rebuild")

    private var engine = AVAudioEngine()
    private var writer: CAFWriter?
    private let resampler = StreamResampler()
    private let levelMeter = LevelMeter()

    private var preferredDeviceUID: String?
    private var everReportedFirstBuffer = false
    private var configChangeObserver: NSObjectProtocol?

    private(set) var isRunning = false

    func start(writingTo url: URL, preferredDeviceUID: String?) throws {
        guard !isRunning else { return }
        self.preferredDeviceUID = preferredDeviceUID
        everReportedFirstBuffer = false

        writer = try CAFWriter(url: url)

        do {
            try attachEngine()
        } catch {
            writer?.close()
            writer = nil
            throw error
        }

        isRunning = true
        observeConfigurationChanges()
    }

    func stop() {
        // Serialized against rebuildEngine() — a config-change rebuild racing
        // a concurrent stop() would otherwise tear the engine down under it.
        rebuildQueue.sync {
            guard isRunning else { return }
            isRunning = false
            removeConfigurationObserver()
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            writer?.close()
            writer = nil
        }
    }

    // MARK: - Setup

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
        try bindInputDevice(device.id)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)

        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.handleBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineStartFailed(error)
        }

        onDeviceResolved?(CoreAudioUtils.deviceName(device.id) ?? device.uid)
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
            self?.rebuildQueue.async { self?.rebuildEngine() }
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
    /// engine, re-resolves the preferred device by UID and reinstalls the tap
    /// on the SAME CAFWriter (the file keeps growing, it isn't recreated).
    private func rebuildEngine() {
        guard isRunning else { return }
        logger.notice("Audio engine configuration changed, rebuilding")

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
