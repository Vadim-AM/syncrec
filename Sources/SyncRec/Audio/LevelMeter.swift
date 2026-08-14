import AVFoundation

/// Thread-safe peak-level box. Capture pipelines call `update(with:)` from
/// their own audio queues; `RecordingController`'s 10 Hz UI timer calls
/// `setLevel`/`currentLevel` to relay the value on the main actor. One class
/// covers both uses so there's a single place that owns the lock.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Float = 0

    /// Computes peak absolute sample value across all channels of `buffer`
    /// and stores it. Exponential smoothing isn't needed here — a 10 Hz UI
    /// poll already smooths visually.
    func update(with buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            let data = channelData[channel]
            for i in 0..<frameLength {
                peak = max(peak, abs(data[i]))
            }
        }
        setLevel(peak)
    }

    /// Direct thread-safe write, used when the level was already computed
    /// upstream (capture classes report a level via `onLevel`, and the
    /// controller stores it in its own box for the UI timer to read).
    func setLevel(_ value: Float) {
        lock.lock()
        level = value
        lock.unlock()
    }

    var currentLevel: Float {
        lock.lock()
        defer { lock.unlock() }
        return level
    }
}
