import Foundation
import UserNotifications

/// На сколько замолчать детекту звонков. Кнопки прямо на уведомлении: решение
/// «не сейчас» принимается в ту секунду, когда спросили не вовремя, и уходить
/// за ним в настройки никто не станет.
///
/// Шаги разной природы: «15/30/60 минут» отмеряют кусок дня от текущего
/// момента, «до завтра» — до ближайшей полуночи, то есть само обнуляется со
/// сменой даты и не тянется в следующий рабочий день.
enum SnoozeStep: String, CaseIterable {
    case minutes15 = "SNOOZE_15"
    case minutes30 = "SNOOZE_30"
    case minutes60 = "SNOOZE_60"
    case endOfDay = "SNOOZE_EOD"

    var title: String {
        switch self {
        case .minutes15: return "15 минут"
        case .minutes30: return "30 минут"
        case .minutes60: return "1 час"
        case .endOfDay: return "До завтра"
        }
    }

    /// До какого момента молчать. Конец дня считается как начало следующего
    /// через календарь, а не «плюс 24 часа»: перевод часов и переезд в другой
    /// пояс не должны сдвигать полночь.
    func until(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .minutes15: return now.addingTimeInterval(15 * 60)
        case .minutes30: return now.addingTimeInterval(30 * 60)
        case .minutes60: return now.addingTimeInterval(60 * 60)
        case .endOfDay:
            let startOfToday = calendar.startOfDay(for: now)
            return calendar.date(byAdding: .day, value: 1, to: startOfToday)
                ?? now.addingTimeInterval(12 * 60 * 60)
        }
    }
}

/// Posts "recording saved" / "finalize failed" notifications. Falls back to
/// `osascript display notification` when UNUserNotificationCenter doesn't
/// cooperate — a known issue for ad-hoc/self-signed app bundles.
final class RecordingNotifier: @unchecked Sendable {
    static let savedCategoryIdentifier = "SYNCREC_SAVED"
    static let showInFinderActionIdentifier = "SHOW_IN_FINDER"
    static let callCategoryIdentifier = "SYNCREC_CALL"
    static let startRecordingActionIdentifier = "START_RECORDING"
    // «Не сейчас» на уведомлении о звонке — это `SnoozeStep`: детект живёт
    // дальше, но молчит выбранный срок. Отдельные действия, а не выключение
    // детекта совсем: человек, которого спрашивают не вовремя, обычно не хочет
    // отказаться от функции навсегда, он хочет тишины на этот кусок дня.
    static let packReadyCategoryIdentifier = "SYNCREC_PACK_READY"
    static let openNoteActionIdentifier = "OPEN_NOTE"
    static let openHtmlActionIdentifier = "OPEN_HTML"

    private let logger = Log.logger("RecordingNotifier")
    private var authorizationRequested = false

    /// Requests alert+sound authorization. Safe to call repeatedly — the
    /// system only prompts once; later calls just report current status.
    func requestAuthorizationIfNeeded() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] _, error in
            if let error {
                self?.logger.warning("Notification authorization error: \(error, privacy: .public)")
            }
        }
    }

    func notifySaved(url: URL, duration: TimeInterval, sizeBytes: Int64) {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        let megabytes = Double(sizeBytes) / 1_048_576.0
        let body = String(format: "Длительность %02d:%02d · %.0f МБ", minutes, seconds, megabytes)

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.categoryIdentifier = Self.savedCategoryIdentifier
        content.userInfo = ["fileURL": url.path]
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: url)
    }

    func notifyFinalizeFailed(micURL: URL, systemURL: URL) {
        let body = "Не удалось объединить дорожки. Исходники сохранены: \(micURL.lastPathComponent), \(systemURL.lastPathComponent)"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — ошибка сохранения"
        content.body = body
        content.categoryIdentifier = Self.savedCategoryIdentifier
        content.userInfo = ["fileURL": micURL.path]
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: micURL)
    }

    /// Микрофон умолк посреди записи и не поднялся: пишутся только собеседники.
    func notifyMicLost() {
        let body = "Твой голос не пишется. Проверь микрофон, а лучше останови запись и начни новую."

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — микрофон отказал"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    /// Звук идёт, но дорожка не пишется на диск.
    func notifyWriteFailed() {
        let body = "Звук не пишется на диск. Проверь свободное место: час записи занимает около 700 МБ."

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — ошибка записи"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    /// Старт записи не состоялся.
    ///
    /// Раньше об этом не сообщалось вообще: причина оседала в
    /// `controller.lastError`, то есть в панели, которую надо открыть кликом.
    /// За 11 дней журнала таких отказов было 9 из 34 стартов, и в режиме
    /// автодетекта — когда запись начинается сама, а панель никто не
    /// открывает — человек узнавал о них только по отсутствию файла.
    func notifyStartFailed(reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "SyncRec — запись не началась"
        content.body = reason
        content.sound = .default

        deliver(content: content, fallbackBody: reason, fallbackURL: nil)
    }

    /// Найдены недособранные записи. Напоминание приходит при каждом запуске,
    /// пока папка лежит: само приложение её не удалит.
    func notifyOrphanedSessions(count: Int, folder: URL) {
        let body = count == 1
            ? "Осталась незавершённая запись, исходники целы. Собери её или удали папку."
            : "Незавершённых записей: \(count), исходники целы. Собери их или удали папки."

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.categoryIdentifier = Self.savedCategoryIdentifier
        content.userInfo = ["fileURL": folder.path]

        deliver(content: content, fallbackBody: body, fallbackURL: folder)
    }

    func notifyCallDetected(appName: String?) {
        let body = appName.map { "Похоже, идёт звонок в \($0) — записать?" } ?? "Похоже, идёт звонок — записать?"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.categoryIdentifier = Self.callCategoryIdentifier
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    func notifyAutoRecordStarted(appName: String?) {
        let body = appName.map { "Запись звонка началась — \($0)" } ?? "Запись звонка началась"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    /// The system channel has gone digitally silent mid-recording.
    ///
    /// Deliberately a notification and not just the menu-bar hint that existed
    /// before: during a call nobody looks at the menu bar, and the two causes
    /// — everyone happens to be quiet, or the tap died — are indistinguishable
    /// from inside. Only the person can tell, and only if asked at the time.
    /// Cost of not asking, measured live 17.08: eight minutes of a sixteen
    /// minute call recorded as silence, discovered after the fact.
    func notifySystemAudioSilent() {
        let body = "Собеседников не слышно — проверь, идёт ли звук. Микрофон пишется как обычно."

        let content = UNMutableNotificationContent()
        content.title = "SyncRec: тишина в системном звуке"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    /// Fires once, the first time `Transcriber` actually has to download the
    /// recognition weights (never on later launches, once they're on disk).
    func notifyModelReady() {
        let body = "Модель распознавания речи загружена, транскрипция продолжается"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    func notifyTranscriptReady(txtURL: URL) {
        let body = "Транскрипт готов — \(txtURL.lastPathComponent)"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec"
        content.body = body
        content.categoryIdentifier = Self.savedCategoryIdentifier
        content.userInfo = ["fileURL": txtURL.path]
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: txtURL)
    }

    func notifyTranscriptFailed(audioURL: URL, reason: String) {
        let body = "Не удалось транскрибировать \(audioURL.lastPathComponent): \(reason)"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — ошибка транскрипции"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    /// Уведомление называет то, что действительно собрано: части пакета
    /// выбираются тумблерами, и обещать «заметку и пакет», когда собрана одна
    /// заметка, значит врать в интерфейсе о собственной работе.
    func notifyPackReady(noteURL: URL?, htmlURL: URL?) {
        let body: String
        switch (noteURL, htmlURL) {
        case (.some, .some): body = "Заметка в волт и HTML-пакет собраны"
        case (.some, .none): body = "Заметка в волт собрана"
        case (.none, .some): body = "HTML-пакет собран"
        case (.none, .none): return
        }

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — пакет готов"
        content.body = body
        content.categoryIdentifier = Self.packReadyCategoryIdentifier
        var info: [String: String] = [:]
        if let noteURL { info["notePath"] = noteURL.path }
        if let htmlURL { info["htmlPath"] = htmlURL.path }
        content.userInfo = info
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: noteURL ?? htmlURL)
    }

    /// Итог пачки — одним сообщением на всю очередь.
    ///
    /// Отдельно от `notifyPackReady` именно поэтому: разбор десяти встреч,
    /// уведомляющий о каждой, — это девять сообщений, которых никто не просил.
    func notifyBatchDone(succeeded: Int, failed: Int) {
        var body = "Разобрано встреч: \(succeeded)"
        if failed > 0 {
            body += ", не удалось: \(failed)"
        }

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — пачка готова"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    func notifyPackFailed(reason: String) {
        let truncated = reason.count > 180 ? String(reason.prefix(180)) : reason
        let body = "Пакет не собрался: \(truncated)"

        let content = UNMutableNotificationContent()
        content.title = "SyncRec — ошибка сборки пакета"
        content.body = body
        content.sound = .default

        deliver(content: content, fallbackBody: body, fallbackURL: nil)
    }

    // MARK: -

    private func deliver(content: UNMutableNotificationContent, fallbackBody: String, fallbackURL: URL?) {
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        let fallbackGuard = OnceGuard()

        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus != .authorized else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if fallbackGuard.fireOnce() {
                    self?.postFallback(body: fallbackBody, url: fallbackURL)
                }
            }
        }

        center.add(request) { [weak self] error in
            guard let error else { return }
            self?.logger.warning("UNUserNotificationCenter add() failed: \(error, privacy: .public)")
            if fallbackGuard.fireOnce() {
                self?.postFallback(body: fallbackBody, url: fallbackURL)
            }
        }
    }

    private func postFallback(body: String, url: URL?) {
        var text = body
        if let url {
            text += " — \(url.path)"
        }

        // Текст — аргументом, а не внутрь скрипта: в нём бывает чужой вывод.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "display notification (item 1 of argv) with title \"SyncRec\"",
            "-e", "end run",
            "--", text
        ]
        do {
            try process.run()
        } catch {
            logger.error("osascript fallback failed: \(error, privacy: .public)")
        }
    }
}

