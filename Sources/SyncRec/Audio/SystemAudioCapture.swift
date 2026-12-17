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
    var onFailure: ((Error) -> Void)?
    var onWriteFailure: ((Error) -> Void)?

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
    private var makeWriter: (() throws -> CAFWriter)?
    private let resampler = StreamResampler()
    private let levelMeter = LevelMeter()
    private let silenceDetector = SilenceDetector()

    /// Обнуляется с каждой попыткой захвата: nil — эта ещё ничего не отдала.
    private let clock = BufferClock()
    var secondsSinceLastBuffer: TimeInterval? { clock.secondsSinceLast }

    private var loggedBufferShape = false
    /// Таймер «попытка не отдала ни одного буфера». Живёт ровно одну попытку.
    private var watchdog: DispatchWorkItem?

    private(set) var isRunning = false

    var isSuspectedSilent: Bool { silenceDetector.isSuspectedSilent }

    // MARK: - Public API (asynchronous, never blocks the caller)

    func startAsync(writingTo url: URL, origin: TimeInterval, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        controlQueue.async { [self] in
            do {
                try startLocked(writingTo: url, origin: origin)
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

    private func startLocked(writingTo url: URL, origin: TimeInterval) throws {
        guard !isRunning else { return }
        loggedBufferShape = false
        let makeWriter = { [weak self] in
            try CAFWriter(url: url, origin: origin) { self?.onWriteFailure?($0) }
        }
        self.makeWriter = makeWriter
        writer = try makeWriter()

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
    /// being appended to, and `CAFWriter` pads the downtime with silence.
    private func rebuildLocked() throws {
        teardownAudioObjects()
        // If the original start() failed, it closed the writer on its way
        // out — recreate it here so a successful rebuild actually writes
        // audio again, and mark the capture running so a later stop() tears
        // the tap down instead of leaking it past the recording session.
        if writer == nil {
            writer = try makeWriter?()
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

        // Тап рапортует 48 кГц, а темп данных задаёт устройство вывода:
        // Bluetooth-гарнитура в режиме звонка отдаёт 24 кГц. Верим агрегату.
        let actualRate = aggregateSampleRate(fallback: format.sampleRate)
        if abs(actualRate - format.sampleRate) > 1 {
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
        // ⛔ Только читаем. После записи в kAudioDevicePropertyNominalSampleRate
        // агрегат перестаёт отдавать буферы совсем.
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
        let status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, aggregateID, ioQueue) { [weak self] _, inInputData, inInputTime, _, _ in
            self?.handleIO(inInputData, at: inInputTime.pointee, format: tapFormat)
        }
        guard status == noErr, let newProcID else { throw CaptureError.ioProcCreationFailed(status) }
        ioProcID = newProcID

        let startStatus = AudioDeviceStart(aggregateID, newProcID)
        guard startStatus == noErr else { throw CaptureError.deviceStartFailed(startStatus) }

        // Watchdog: if nothing arrives within 2s this particular attempt is
        // stuck (seen with some Bluetooth outputs) — surface it as a failure
        // so the controller's retry/backoff cycle can try again, instead of
        // hanging silently forever.
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.secondsSinceLastBuffer == nil else { return }
            self.onFailure?(CaptureError.watchdogTimeout)
        }
        self.watchdog = watchdog
        ioQueue.asyncAfter(deadline: .now() + 2.0, execute: watchdog)
    }

    private func handleIO(_ inInputData: UnsafePointer<AudioBufferList>, at time: AudioTimeStamp, format: AVAudioFormat) {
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
                + " метка_времени=\(time.mFlags.contains(.hostTimeValid))"
            Log.file("system", "буфер тапа: " + shape)
        }

        clock.tick()
        guard let resampled = resampler.resample(buffer) else { return }
        levelMeter.update(with: resampled)
        silenceDetector.observe(resampled)
        onLevel?(levelMeter.currentLevel)
        let hostTime = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : mach_absolute_time()
        writer?.write(resampled, hostTime: hostTime)
    }

    // MARK: - Teardown

    /// Shared by stop() and rebuild(). Order matters: Stop before destroying
    /// the IO proc, aggregate before the tap it wraps.
    private func teardownAudioObjects() {
        watchdog?.cancel()
        watchdog = nil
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
        clock.reset()
    }

    deinit {
        teardownAudioObjects()
    }
}
