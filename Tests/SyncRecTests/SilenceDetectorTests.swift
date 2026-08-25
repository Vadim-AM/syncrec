import AVFoundation
import Testing
@testable import SyncRec

/// `SilenceDetector` — единственный кусок аудио-тракта, который проверяется
/// без живого железа: он смотрит только на сэмплы.
///
/// Важно, чем он НЕ является: обрывом захвата. Разбор живой записи 25.08
/// показал, что ровные нули занимают 84% канала собеседников и это норма —
/// Discord отдаёт цифровую тишину, пока говорит хозяин машины. Смерть тапа
/// ищется по отсутствию буферов, а не по их содержимому.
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

    @Test func staysQuietBelowThreshold() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        var started = 0
        detector.onSilenceStarted = { started += 1 }

        // 0,9 с тишины — порога ещё нет.
        for _ in 0..<9 { detector.observe(buffer(silent: true)) }
        #expect(started == 0)
        #expect(detector.isSuspectedSilent == false)
    }

    @Test func firesOnceWhenThresholdCrossed() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        var started = 0
        detector.onSilenceStarted = { started += 1 }

        for _ in 0..<30 { detector.observe(buffer(silent: true)) }
        #expect(started == 1, "тревога должна сработать ровно на переходе, а не на каждом буфере")
        #expect(detector.isSuspectedSilent)
    }

    @Test func recoversOnFirstNonSilentBuffer() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        var ended = 0
        detector.onSilenceEnded = { ended += 1 }

        for _ in 0..<20 { detector.observe(buffer(silent: true)) }
        detector.observe(buffer(silent: false))

        #expect(ended == 1)
        #expect(detector.isSuspectedSilent == false)
    }

    /// Регрессия: счётчик обнулялся ДО того, как из него читали длительность,
    /// и в журнал одиннадцать дней подряд уходило «вернулся после 0 с
    /// тишины» — 376 раз, всегда ноль. Проверяем сам порядок: после возврата
    /// детектор снова чист и готов отсчитывать заново.
    @Test func silenceCounterResetsAfterRecovery() {
        let detector = SilenceDetector(thresholdSeconds: 1.0)
        for _ in 0..<20 { detector.observe(buffer(silent: true)) }
        detector.observe(buffer(silent: false))
        #expect(detector.isSuspectedSilent == false)

        // Второй эпизод должен потребовать полного порога заново.
        for _ in 0..<9 { detector.observe(buffer(silent: true)) }
        #expect(detector.isSuspectedSilent == false)
        detector.observe(buffer(silent: true))
        #expect(detector.isSuspectedSilent)
    }

    /// Ненулевой сэмпл в любом канале — уже не тишина.
    @Test func nonZeroSampleBreaksSilence() {
        let detector = SilenceDetector(thresholdSeconds: 0.5)
        for _ in 0..<10 { detector.observe(buffer(silent: true)) }
        #expect(detector.isSuspectedSilent)
        detector.observe(buffer(silent: false))
        #expect(detector.isSuspectedSilent == false)
    }
}
