import AVFoundation

/// Tracks consecutive seconds of exact digital silence on the system audio
/// channel. UI-only signal — a muted call and a broken tap look identical
/// from the sample values alone, so this never triggers a rebuild by itself,
/// it just powers the "тишина?" hint in the menu bar.
///
/// Обрыв тапа ищется отдельно и по другому признаку — по отсутствию буферов
/// (`SystemAudioCapture.secondsSinceLastBuffer`). Разбор живой записи 25.08:
/// ровные нули занимают 84% канала собеседников и означают ровно то, что
/// собеседник молчит, пока говоришь ты.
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
        // Длительность снимается ДО обнуления счётчика: раньше `elapsed`
        // считался уже после `silentFrameCount = 0`, и в лог одиннадцать дней
        // подряд уходило «вернулся после 0 с тишины» — 376 раз, всегда ноль.
        let elapsed = Double(silentFrameCount) / lastSampleRate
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
        lock.unlock()

        // В лог НЕ пишем: это штатное состояние разговора, а не событие.
        // Прежние две строки на каждый эпизод давали 759 записей за 11 дней —
        // треть всего журнала, в которой тонули настоящие ошибки. Обрыв тапа
        // теперь логируется там, где он и определяется, — по отсутствию
        // буферов. Обратные вызовы оставлены для подсказки в интерфейсе.
        //
        // `elapsed` пригодится тому, кто захочет показать длительность
        // молчания; сейчас его читает только этот вызов.
        _ = elapsed
        if crossed {
            onSilenceStarted?()
        } else if recovered {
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
