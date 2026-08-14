import AVFoundation

/// Tracks consecutive seconds of exact digital silence on the system audio
/// channel. UI-only signal — a muted call and a broken tap look identical
/// from the sample values alone, so this never triggers a rebuild by itself,
/// it just powers the "тишина?" hint in the menu bar.
final class SilenceDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var silentFrameCount: Int = 0
    private var lastSampleRate: Double = 48000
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
        lastSampleRate = buffer.format.sampleRate
        if isSilent {
            silentFrameCount += frameLength
        } else {
            silentFrameCount = 0
        }
        suspected = Double(silentFrameCount) / lastSampleRate >= thresholdSeconds
        lock.unlock()
    }

    var isSuspectedSilent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return suspected
    }
}
