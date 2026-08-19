import AudioToolbox
import AVFoundation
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
    private var formatListenerTapID: AudioObjectID?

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
    private var everReportedFirstBuffer = false
    private var attemptProducedBuffer = false
    private var watchdogFired = false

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
        // If the original start() failed, it closed the writer on its way
        // out — recreate it here so a successful rebuild actually writes
        // audio again, and mark the capture running so a later stop() tears
        // the tap down instead of leaking it past the recording session.
        if writer == nil, let fileURL {
            writer = try CAFWriter(url: fileURL)
        }
        try setupTapAndAggregate()
        try installIOProcAndStart()
        isRunning = true
    }

    private func stopLocked() {
        guard isRunning else { return }
        isRunning = false
        teardownAudioObjects()
        writer?.close()
        writer = nil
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

        installFormatListener()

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

        attemptProducedBuffer = true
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

    /// Следит за форматом тапа. Прочитанный один раз при старте, он врёт,
    /// стоит устройству вывода сменить частоту: Bluetooth-гарнитура при входе
    /// в звонок уходит в режим HFP, тап продолжает отдавать данные, а мы
    /// интерпретируем их по старому описанию. Живьём 19.08 это дало вдвое
    /// ускоренную речь собеседников и дорожку, кончившуюся на пятой минуте
    /// двенадцатиминутного созвона.
    private func installFormatListener() {
        guard #available(macOS 14.4, *), tapID != kAudioObjectUnknown else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectAddPropertyListenerBlock(tapID, &address, controlQueue) { [weak self] _, _ in
            guard let self else { return }
            Log.file("system", "формат тапа изменился — пересобираю захват")
            do {
                try self.rebuildLocked()
            } catch {
                self.onFailure?(error)
            }
        }
        if status == noErr {
            formatListenerTapID = tapID
        }
    }

    private func removeFormatListener() {
        guard #available(macOS 14.4, *), let listenerTapID = formatListenerTapID else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(listenerTapID, &address, controlQueue) { _, _ in }
        formatListenerTapID = nil
    }

    /// Shared by stop() and rebuild(). Order matters: Stop before destroying
    /// the IO proc, aggregate before the tap it wraps.
    private func teardownAudioObjects() {
        removeFormatListener()
        if #available(macOS 14.4, *) {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                self.ioProcID = nil
            }
            if aggregateID != kAudioObjectUnknown {
                AudioHardwareDestroyAggregateDevice(aggregateID)
                aggregateID = AudioObjectID(kAudioObjectUnknown)
            }
            if tapID != kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(tapID)
                tapID = AudioObjectID(kAudioObjectUnknown)
            }
        }
    }

    deinit {
        teardownAudioObjects()
    }
}
