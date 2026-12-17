import Foundation
import Observation

/// Автодетект звонков: `off` — не влияет ни на что, `ask` — при старте
/// звонка приходит уведомление с кнопкой «Записать», `auto` — запись
/// стартует сама.
enum CallDetectMode: String, CaseIterable {
    case off
    case ask
    case auto
}

/// UserDefaults-backed settings, observable so SettingsView and
/// RecordingController pick up changes live.
@Observable
final class SettingsStore {
    private enum Keys {
        static let outputMode = "outputMode"
        static let destinationFolderPath = "destinationFolderPath"
        static let micDeviceUID = "micDeviceUID"
        static let callDetectMode = "callDetectMode"
        static let detectWeekdaysOnly = "detectWeekdaysOnly"
        static let detectSnoozeUntil = "detectSnoozeUntil"
        static let packNote = "packNote"
        static let packHtml = "packHtml"
        static let packSpec = "packSpec"
        static let detectFromMinutes = "detectFromMinutes"
        static let detectToMinutes = "detectToMinutes"
        static let hotkeyEnabled = "hotkeyEnabled"
        static let autoTranscribe = "autoTranscribe"
    }

    private let defaults: UserDefaults

    var outputMode: OutputMode {
        didSet { defaults.set(outputMode.rawValue, forKey: Keys.outputMode) }
    }

    /// Real filesystem URL resolved via FileManager, never a hardcoded
    /// `"~/Desktop"` string — the account's actual home directory may differ.
    var destinationFolder: URL {
        didSet { defaults.set(destinationFolder.path, forKey: Keys.destinationFolderPath) }
    }

    /// Set only by the --smoke-test QA mode: overrides the destination for
    /// this process without touching the persisted user setting (a smoke run
    /// must never permanently redirect real recordings to /tmp — that
    /// happened live on 14.08).
    var destinationOverride: URL?

    var effectiveDestinationFolder: URL { destinationOverride ?? destinationFolder }

    /// nil = "Авто": pick the mic of the active call at recording time
    /// (`CoreAudioUtils.autoSelectInputDevice()`), falling back to the
    /// built-in mic when nothing is running yet.
    var micDeviceUID: String? {
        didSet { defaults.set(micDeviceUID, forKey: Keys.micDeviceUID) }
    }

    /// Режим автодетекта звонков (Настройки → «Автодетект звонков»).
    var callDetectMode: CallDetectMode {
        didSet { defaults.set(callDetectMode.rawValue, forKey: Keys.callDetectMode) }
    }

    /// Что входит в пакет. Раздельно, потому что нужны они с разной
    /// частотой: заметка в волт — почти всегда, ТЗ-блоки — в лучшем случае
    /// каждой третьей встрече. Просить модель составить ТЗ по статус-синку
    /// значит просить её выдумать требования, которых не было.
    var packNote: Bool {
        didSet { defaults.set(packNote, forKey: Keys.packNote) }
    }

    var packHtml: Bool {
        didSet { defaults.set(packHtml, forKey: Keys.packHtml) }
    }

    var packSpec: Bool {
        didSet { defaults.set(packSpec, forKey: Keys.packSpec) }
    }

    /// Заполняется, если ⌥⌘R не удалось зарегистрировать (обычно её занял
    /// кто-то другой). Живёт здесь, а не в контроллере, потому что показывает
    /// её окно настроек — оно контроллера не видит. Не персистится: состояние
    /// текущего запуска.
    var hotkeyError: String?

    /// Корень Obsidian-волта. Переопределяется тем же `SYNCPACK_VAULT`, что
    /// читает скрипт сборки, — раньше путь был захардкожен в двух местах и
    /// расходился между приложением и скриптом.
    var vaultRoot: URL {
        if let override = ProcessInfo.processInfo.environment["SYNCPACK_VAULT"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Vault")
    }

    /// Значение для переменной окружения скрипта сборки. Пустое — собирать
    /// нечего: блоки ТЗ живут внутри заметки и HTML, сами по себе не файл.
    var packArtifactsValue: String {
        guard packNote || packHtml else { return "" }
        var parts: [String] = []
        if packNote { parts.append("note") }
        if packHtml { parts.append("html") }
        if packSpec { parts.append("spec") }
        return parts.joined(separator: ",")
    }

    /// До какого момента детект молчит — выставляется кнопками `SnoozeStep` на
    /// уведомлении. nil или прошедшая дата означают «спрашивать как обычно».
    var detectSnoozeUntil: Date? {
        didSet { defaults.set(detectSnoozeUntil, forKey: Keys.detectSnoozeUntil) }
    }

    /// Молчит ли детект прямо сейчас.
    var isDetectSnoozed: Bool {
        guard let until = detectSnoozeUntil else { return false }
        return until > Date()
    }

    /// Если true, детект игнорирует звонки в выходные (Calendar.weekday 1/7).
    var detectWeekdaysOnly: Bool {
        didSet { defaults.set(detectWeekdaysOnly, forKey: Keys.detectWeekdaysOnly) }
    }

    /// Начало окна детекта, в минутах от полуночи (540 = 09:00).
    var detectFromMinutes: Int {
        didSet { defaults.set(detectFromMinutes, forKey: Keys.detectFromMinutes) }
    }

    /// Конец окна детекта, в минутах от полуночи (1080 = 18:00).
    var detectToMinutes: Int {
        didSet { defaults.set(detectToMinutes, forKey: Keys.detectToMinutes) }
    }

    /// Глобальный хоткей ⌥⌘R (старт/стоп записи из любого приложения).
    var hotkeyEnabled: Bool {
        didSet {
            defaults.set(hotkeyEnabled, forKey: Keys.hotkeyEnabled)
            onHotkeyEnabledChanged?(hotkeyEnabled)
        }
    }

    /// AppDelegate вешает сюда re-register/unregister хоткея — SettingsStore
    /// сам не знает про AppKit/Carbon.
    var onHotkeyEnabledChanged: ((Bool) -> Void)?

    /// Автотранскрипт после записи (whisper.cpp, нативно, без сети после
    /// разового скачивания весов).
    var autoTranscribe: Bool {
        didSet { defaults.set(autoTranscribe, forKey: Keys.autoTranscribe) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let raw = defaults.string(forKey: Keys.outputMode), let mode = OutputMode(rawValue: raw) {
            outputMode = mode
        } else {
            outputMode = .stereo
        }

        if let path = defaults.string(forKey: Keys.destinationFolderPath) {
            destinationFolder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            destinationFolder = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        }

        micDeviceUID = defaults.string(forKey: Keys.micDeviceUID)

        if let raw = defaults.string(forKey: Keys.callDetectMode), let mode = CallDetectMode(rawValue: raw) {
            callDetectMode = mode
        } else {
            callDetectMode = .ask
        }

        // bool(forKey:)/integer(forKey:) return false/0 for a missing key
        // too, indistinguishable from "explicitly set to false/0" — an
        // explicit presence check is required to apply the true/540/1080
        // defaults only on a fresh install, not overwrite them with the
        // Swift-side zero values every launch.
        detectSnoozeUntil = defaults.object(forKey: Keys.detectSnoozeUntil) as? Date

        // Заметка и HTML включены, ТЗ — нет: включённое по умолчанию ТЗ
        // означало бы, что на каждой встрече кто-то должен заметить и снять
        // галочку, иначе в пакет попадут выдуманные требования.
        packNote = defaults.object(forKey: Keys.packNote) as? Bool ?? true
        packHtml = defaults.object(forKey: Keys.packHtml) as? Bool ?? true
        packSpec = defaults.object(forKey: Keys.packSpec) as? Bool ?? false

        if defaults.object(forKey: Keys.detectWeekdaysOnly) != nil {
            detectWeekdaysOnly = defaults.bool(forKey: Keys.detectWeekdaysOnly)
        } else {
            detectWeekdaysOnly = true
        }

        if defaults.object(forKey: Keys.detectFromMinutes) != nil {
            detectFromMinutes = defaults.integer(forKey: Keys.detectFromMinutes)
        } else {
            detectFromMinutes = 540
        }

        if defaults.object(forKey: Keys.detectToMinutes) != nil {
            detectToMinutes = defaults.integer(forKey: Keys.detectToMinutes)
        } else {
            detectToMinutes = 1080
        }

        if defaults.object(forKey: Keys.hotkeyEnabled) != nil {
            hotkeyEnabled = defaults.bool(forKey: Keys.hotkeyEnabled)
        } else {
            hotkeyEnabled = true
        }

        if defaults.object(forKey: Keys.autoTranscribe) != nil {
            autoTranscribe = defaults.bool(forKey: Keys.autoTranscribe)
        } else {
            autoTranscribe = true
        }
    }

    /// Tries writing (and immediately removing) a marker file in `folder` —
    /// used by SettingsView to fail fast when the user picks a
    /// read-only/unavailable destination instead of discovering it mid-recording.
    func verifyWritable(_ folder: URL) -> Bool {
        let probe = folder.appendingPathComponent(".syncrec-write-test-\(UUID().uuidString)")
        let fm = FileManager.default
        guard fm.createFile(atPath: probe.path, contents: Data()) else { return false }
        try? fm.removeItem(at: probe)
        return true
    }

    /// True when `date` falls inside the configured detection window: if
    /// `detectWeekdaysOnly`, Saturday(7)/Sunday(1) are excluded; the time of
    /// day (in minutes since midnight) must fall in
    /// `[detectFromMinutes, detectToMinutes)`.
    func isWithinDetectionWindow(_ date: Date = Date()) -> Bool {
        let calendar = Calendar.current
        if detectWeekdaysOnly {
            let weekday = calendar.component(.weekday, from: date)
            guard weekday != 1, weekday != 7 else { return false }
        }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let minutesOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        return minutesOfDay >= detectFromMinutes && minutesOfDay < detectToMinutes
    }
}
