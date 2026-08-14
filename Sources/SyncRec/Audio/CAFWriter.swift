import AVFoundation

/// Wraps AVAudioFile configured to write AAC-compressed audio into a `.caf`
/// container. Unlike `.m4a`, CAF doesn't need a trailing finalization pass —
/// every buffer handed to `write(_:)` is durable on disk immediately, so a
/// crash mid-recording only loses whatever hasn't been written yet.
final class CAFWriter: @unchecked Sendable {
    private let logger = Log.logger("CAFWriter")
    // write() comes from audio callbacks; close() may come from another
    // queue (including the force-detach timeout path) — lock every access.
    private let lock = NSLock()
    private var file: AVAudioFile?
    let url: URL

    init(url: URL) throws {
        self.url = url
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        do {
            try file.write(from: buffer)
        } catch {
            logger.error("Write failed for \(self.url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
        }
    }

    /// Drops the AVAudioFile reference; its deinit flushes and finalizes the header.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        file = nil
    }
}
