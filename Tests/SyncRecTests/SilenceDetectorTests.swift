import AVFoundation
import Testing
@testable import SyncRec

/// Подсказка «Тишина?» в панели. Обрыв захвата ищется не здесь, а по
/// отсутствию буферов: ровные нули — норма, пока собеседник молчит.
struct SilenceDetectorTests {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

    private func buffer(silent: Bool, frames: AVAudioFrameCount = 4800) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            data[i] = silent ? 0 : 0.25
        }
        return buffer
    }

    @Test func hintAppearsExactlyAtThreshold() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        for _ in 0..<9 { detector.observe(buffer(silent: true)) }
        #expect(!detector.isSuspectedSilent)
        detector.observe(buffer(silent: true))
        #expect(detector.isSuspectedSilent)
    }

    @Test func anySoundClearsTheHintAndRestartsTheCount() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        for _ in 0..<20 { detector.observe(buffer(silent: true)) }
        detector.observe(buffer(silent: false))
        #expect(!detector.isSuspectedSilent)

        for _ in 0..<9 { detector.observe(buffer(silent: true)) }
        #expect(!detector.isSuspectedSilent)
        detector.observe(buffer(silent: true))
        #expect(detector.isSuspectedSilent)
    }
}
