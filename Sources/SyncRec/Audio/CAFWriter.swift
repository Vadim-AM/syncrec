import AVFoundation

/// Временная дорожка сессии: 48 кГц моно, PCM в `.caf`.
///
/// Именно PCM: таблица пакетов AAC пишется только при закрытии файла, и после
/// падения процесса такая дорожка открывается с нулевой длиной.
final class CAFWriter: @unchecked Sendable {
    // write() comes from audio callbacks; close() may come from another
    // queue (including the force-detach timeout path) — lock every access.
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var framesWritten: AVAudioFramePosition = 0
    private let origin: TimeInterval
    private var onFailure: ((Error) -> Void)?

    private static let format = StreamResampler.targetFormat
    /// PCM 16 бит моно.
    static let bytesPerSecond = Int(format.sampleRate) * 2
    /// Расхождение меньше 0,1 с — дрожание меток, а не пропуск звука.
    private static let gapTolerance = AVAudioFramePosition(format.sampleRate / 10)

    /// `origin` — начало записи по часам захвата, общее для обеих дорожек.
    /// `onFailure` вызывается один раз, на первой неудачной записи.
    init(url: URL, origin: TimeInterval, onFailure: ((Error) -> Void)? = nil) throws {
        self.origin = origin
        self.onFailure = onFailure
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.format.sampleRate,
            AVNumberOfChannelsKey: Self.format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Кладёт буфер на его место от начала записи. Чего до этого места не
    /// хватает — поздний старт, пересборка захвата, — заполняется тишиной.
    func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        // Метка из будущего — сбой драйвера: не писать же по ней часы тишины.
        let start = AVAudioTime.seconds(forHostTime: min(hostTime, mach_absolute_time()))
        let position = AVAudioFramePosition((start - origin) * Self.format.sampleRate)
        do {
            if position - framesWritten > Self.gapTolerance {
                try writeSilence(position - framesWritten, to: file)
            }
            try file.write(from: buffer)
            framesWritten += AVAudioFramePosition(buffer.frameLength)
        } catch {
            onFailure?(error)
            onFailure = nil
        }
    }

    private func writeSilence(_ frames: AVAudioFramePosition, to file: AVAudioFile) throws {
        let oneSecond = AVAudioFrameCount(Self.format.sampleRate)
        guard let silence = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: oneSecond), let data = silence.floatChannelData else { return }
        data[0].update(repeating: 0, count: Int(oneSecond))
        let end = framesWritten + frames
        while framesWritten < end {
            silence.frameLength = AVAudioFrameCount(min(end - framesWritten, AVAudioFramePosition(oneSecond)))
            try file.write(from: silence)
            framesWritten += AVAudioFramePosition(silence.frameLength)
        }
    }

    /// Drops the AVAudioFile reference; its deinit flushes and finalizes the header.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        file = nil
    }
}
