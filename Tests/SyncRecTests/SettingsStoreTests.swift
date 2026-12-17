import Foundation
import Testing
@testable import SyncRec

/// Пустые настройки во временной папке. Домен с обычным именем остался бы
/// файлом в ~/Library/Preferences после каждого прогона.
private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path)!
}

struct SettingsStoreTests {
    /// Грабля, из-за которой существует явная проверка присутствия ключа:
    /// `bool(forKey:)` и `integer(forKey:)` отвечают false/0 и на отсутствующий
    /// ключ тоже, так что дефолт `true` подменялся бы нулём на чистой машине.
    @Test func defaultsApplyOnAFreshMachine() {
        let settings = SettingsStore(defaults: freshDefaults())
        #expect(settings.packNote)
        #expect(settings.packHtml)
        #expect(settings.packSpec == false)
        #expect(settings.autoTranscribe)
        #expect(settings.hotkeyEnabled)
        #expect(settings.detectWeekdaysOnly)
    }

    /// Явный false обязан пережить перезапуск и не подмениться дефолтом.
    @Test func explicitFalseSurvivesReload() {
        let defaults = freshDefaults()
        let first = SettingsStore(defaults: defaults)
        first.packNote = false
        first.autoTranscribe = false

        let second = SettingsStore(defaults: defaults)
        #expect(second.packNote == false)
        #expect(second.autoTranscribe == false)
    }

    /// Строка для скрипта сборки — то, чем тумблеры превращаются в поведение.
    /// Именно из-за неё выключенная «Заметка» неделю оставляла волт пустым.
    @Test func artifactsValueReflectsToggles() {
        let settings = SettingsStore(defaults: freshDefaults())
        settings.packNote = true
        settings.packHtml = true
        settings.packSpec = false
        #expect(settings.packArtifactsValue == "note,html")

        settings.packNote = false
        #expect(settings.packArtifactsValue == "html")

        settings.packSpec = true
        #expect(settings.packArtifactsValue == "html,spec")

        settings.packHtml = false
        #expect(settings.packArtifactsValue.isEmpty, "одно ТЗ без заметки и HTML — это ничего")
    }
}

struct DetectionScheduleTests {
    private let settings = SettingsStore(defaults: freshDefaults())

    /// 21 декабря 2026 — понедельник.
    private func date(day: Int, _ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    /// По умолчанию 09:00–18:00, правая граница не входит.
    @Test(arguments: [(8, 59, false), (9, 0, true), (17, 59, true), (18, 0, false)])
    func windowIsHalfOpen(hour: Int, minute: Int, inside: Bool) {
        #expect(settings.isWithinDetectionWindow(date(day: 21, hour, minute)) == inside)
    }

    @Test func weekendsFollowTheToggle() {
        let friday = date(day: 25, 12, 0), saturday = date(day: 26, 12, 0), sunday = date(day: 27, 12, 0)
        #expect([friday, saturday, sunday].map { settings.isWithinDetectionWindow($0) } == [true, false, false])
        settings.detectWeekdaysOnly = false
        #expect([friday, saturday, sunday].allSatisfy { settings.isWithinDetectionWindow($0) })
    }

    @Test func snoozeUntilTomorrowEndsAtMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        let evening = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23, minute: 40)))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1)))
        #expect(SnoozeStep.endOfDay.until(from: evening, calendar: calendar) == midnight)
        #expect(SnoozeStep.minutes30.until(from: evening, calendar: calendar) == evening.addingTimeInterval(1800))
    }
}

struct ElapsedFormatTests {
    @Test func formatsAsClock() {
        #expect(TimeInterval(0).asElapsedClock == "00:00")
        #expect(TimeInterval(9).asElapsedClock == "00:09")
        #expect(TimeInterval(61).asElapsedClock == "01:01")
        #expect(TimeInterval(3599).asElapsedClock == "59:59")
        // Часы не выделяются намеренно: созвон на 72 минуты читается как 72:00.
        #expect(TimeInterval(4320).asElapsedClock == "72:00")
    }
}

struct FileNamingTests {
    @Test func buildsStableBaseName() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var components = DateComponents()
        components.year = 2026; components.month = 8; components.day = 25
        components.hour = 12; components.minute = 59
        let date = try #require(Calendar.current.date(from: components))

        let first = FileNaming.uniqueBaseName(startingAt: date, in: folder)
        #expect(first == "sync_2026-08-25_1259")

        // Занято — следующая сессия в ту же минуту не затирает предыдущую.
        FileManager.default.createFile(atPath: folder.appendingPathComponent("\(first).m4a").path, contents: nil)
        #expect(FileNaming.uniqueBaseName(startingAt: date, in: folder) == "sync_2026-08-25_1259_2")

        // То же для раздельного режима: там файла без суффикса нет.
        FileManager.default.createFile(atPath: folder.appendingPathComponent("\(first)_2_mic.m4a").path, contents: nil)
        #expect(FileNaming.uniqueBaseName(startingAt: date, in: folder) == "sync_2026-08-25_1259_3")
    }
}
