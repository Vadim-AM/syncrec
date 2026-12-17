import AVFoundation

/// Подсказка «Тишина?» в панели: в системном канале давно ровные нули.
/// Это не обрыв, а молчащий собеседник; обрывы ищет `ChannelWatch`.
final class SilenceDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var silentFrameCount = 0
    private var suspected = false

    private let thresholdSeconds: Double

    init(thresholdSeconds: Double = 5.0) {
        self.thresholdSeconds = thresholdSeconds
    }

    func observe(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        var isSilent = true
        outer: for channel in 0..<Int(buffer.format.channelCount) {
            let data = channelData[channel]
            for i in 0..<frameLength {
                if data[i] != 0 {
                    isSilent = false
                    break outer
                }
            }
        }

        lock.lock()
        defer { lock.unlock() }
        silentFrameCount = isSilent ? silentFrameCount + frameLength : 0
        suspected = Double(silentFrameCount) / buffer.format.sampleRate >= thresholdSeconds
    }

    var isSuspectedSilent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return suspected
    }
}
