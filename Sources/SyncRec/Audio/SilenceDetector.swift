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
        let seconds = Double(silentFrameCount) / lastSampleRate
        let wasSuspected = suspected
        suspected = seconds >= thresholdSeconds
        let crossed = suspected && !wasSuspected
        let recovered = !suspected && wasSuspected
        let elapsed = seconds
        lock.unlock()

        // Logged, not just surfaced in the menu bar. A tap that dies mid-call
        // is invisible: the recording keeps going, the file keeps growing, and
        // the only sign is a hint on an icon nobody looks at while talking.
        // Seen live 17.08 — the system channel went to exact zeros at minute 8
        // of a 16-minute call and nothing was written down, so afterwards
        // there was no way to tell whether the call had been muted or the
        // capture had broken.
        if crossed {
            Log.file("system", "тишина в системном канале — тап мог умереть")
            onSilenceStarted?()
        } else if recovered {
            Log.file("system", "системный звук вернулся после \(Int(elapsed)) с тишины")
            onSilenceEnded?()
        }
    }

    /// Called once when the channel has been digitally silent past the
    /// threshold, and once when sound returns. Both hops happen on the audio
    /// callback's thread — hop to the main actor before touching UI.
    var onSilenceStarted: (@Sendable () -> Void)?
    var onSilenceEnded: (@Sendable () -> Void)?

    var isSuspectedSilent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return suspected
    }
}
