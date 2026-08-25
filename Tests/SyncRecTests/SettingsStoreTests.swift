import Foundation
import Testing
@testable import SyncRec

/// Настройки на изолированном домене — реальные значения пользователя тесты
/// не трогают.
struct SettingsStoreTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "com.syncrec.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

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

        settings.packHtml = false
        #expect(settings.packArtifactsValue.isEmpty, "нечего собирать — кнопка сборки обязана это заметить")
    }

    @Test func processedRegistryRoundTrips() {
        let defaults = freshDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.markProcessed(URL(fileURLWithPath: "/tmp/sync_2026-08-25_1003.txt"))

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.processedTranscripts.contains("sync_2026-08-25_1003"))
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
    }
}
