import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var settings: SettingsStore
    @State private var folderError: String?
    @State private var inputDevices: [(id: AudioDeviceID, uid: String, name: String)] = []
    @State private var launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    @State private var launchAtLoginError: String?

    var body: some View {
        Form {
            Section {
                Picker("Режим записи", selection: Binding(
                    get: { settings.outputMode },
                    set: { settings.outputMode = $0 }
                )) {
                    Text("Стерео (мик / собеседники)").tag(OutputMode.stereo)
                    Text("Моно-микс").tag(OutputMode.monoMix)
                    Text("Раздельные файлы").tag(OutputMode.split)
                }
                .pickerStyle(.radioGroup)
                Text("Стерео: L = микрофон, R = собеседники — рекомендуемый режим. Моно-микс: оба канала усреднены в один. Раздельные файлы: два отдельных .m4a.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text(settings.destinationFolder.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Изменить…") { chooseFolder() }
                }
                if let folderError {
                    Text(folderError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle("Автотранскрипт после записи", isOn: Binding(
                    get: { settings.autoTranscribe },
                    set: { settings.autoTranscribe = $0 }
                ))
            } header: {
                Text("Запись")
            } footer: {
                Text("whisper.cpp (large-v3-turbo, q5_0) локально, .txt рядом с записью")
                    .font(.caption)
            }

            Section {
                Picker("Микрофон", selection: Binding(
                    get: { settings.micDeviceUID ?? "" },
                    set: { settings.micDeviceUID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("Авто").tag("")
                    ForEach(inputDevices, id: \.uid) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
            } header: {
                Text("Микрофон")
            } footer: {
                Text("Авто — микрофон активного звонка, иначе встроенный")
                    .font(.caption)
            }

            Section {
                Picker("Режим", selection: Binding(
                    get: { settings.callDetectMode },
                    set: { settings.callDetectMode = $0 }
                )) {
                    Text("Выключен").tag(CallDetectMode.off)
                    Text("Спрашивать уведомлением").tag(CallDetectMode.ask)
                    Text("Записывать автоматически").tag(CallDetectMode.auto)
                }
                .pickerStyle(.radioGroup)
                Text("Выключен: детект не влияет ни на что. Спрашивать: уведомление с кнопкой «Записать». Автоматически: запись стартует сама.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Только по будням", isOn: Binding(
                    get: { settings.detectWeekdaysOnly },
                    set: { settings.detectWeekdaysOnly = $0 }
                ))

                DatePicker("с", selection: Binding(
                    get: { Self.date(fromMinutes: settings.detectFromMinutes) },
                    set: { settings.detectFromMinutes = Self.minutes(from: $0) }
                ), displayedComponents: .hourAndMinute)

                DatePicker("до", selection: Binding(
                    get: { Self.date(fromMinutes: settings.detectToMinutes) },
                    set: { settings.detectToMinutes = Self.minutes(from: $0) }
                ), displayedComponents: .hourAndMinute)
                if settings.detectToMinutes <= settings.detectFromMinutes {
                    Text("«До» должно быть позже «с»: сейчас окно пустое, детект не сработает")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Автодетект звонков")
            } footer: {
                Text("Звонок = другое приложение захватило микрофон")
                    .font(.caption)
            }

            // Дубль тумблеров из панели меню — там они видны только когда
            // есть свежий транскрипт, и состояние «заметки выключены»
            // обнаружить было негде. Живьём это стоило недели: `packNote`
            // стоял в нуле, пакеты уходили одним HTML, волт не наполнялся, и
            // заметил это только разбор журнала.
            Section {
                Toggle("Заметка в волт", isOn: Binding(
                    get: { settings.packNote },
                    set: { settings.packNote = $0 }
                ))
                Toggle("HTML-пакет на Desktop", isOn: Binding(
                    get: { settings.packHtml },
                    set: { settings.packHtml = $0 }
                ))
                Toggle("Блок ТЗ", isOn: Binding(
                    get: { settings.packSpec },
                    set: { settings.packSpec = $0 }
                ))
            } header: {
                Text("Разбор встречи")
            } footer: {
                Text(settings.packArtifactsValue.isEmpty
                     ? "Ничего не выбрано — кнопка сборки пакета работать не будет"
                     : "Собирается: \(settings.packArtifactsValue.replacingOccurrences(of: ",", with: " · "))")
                    .font(.caption)
                    .foregroundStyle(settings.packArtifactsValue.isEmpty ? .red : .secondary)
            }

            Section {
                Toggle("Запускать при входе в систему", isOn: Binding(
                    get: { launchAtLoginEnabled },
                    set: { toggleLaunchAtLogin($0) }
                ))
                if let launchAtLoginError {
                    Text(launchAtLoginError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle("Глобальный хоткей ⌥⌘R", isOn: Binding(
                    get: { settings.hotkeyEnabled },
                    set: { settings.hotkeyEnabled = $0 }
                ))
                if let hotkeyError = settings.hotkeyError {
                    Text(hotkeyError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Система")
            } footer: {
                Text("⌥⌘R — начать/остановить запись из любого приложения")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .onAppear {
            inputDevices = CoreAudioUtils.listInputDevices()
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
    }

    /// Toggles the login item via `SMAppService.mainApp` — the no-helper
    /// login-item API (macOS 13+). Failures are shown inline, never crash.
    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = "Не удалось изменить автозапуск: \(error.localizedDescription)"
        }
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    /// Minutes-since-midnight <-> Date conversions for the "с"/"до"
    /// DatePickers — only hour/minute matter, the calendar day is irrelevant.
    private static func date(fromMinutes minutes: Int) -> Date {
        var components = DateComponents()
        components.hour = minutes / 60
        components.minute = minutes % 60
        return Calendar.current.date(from: components) ?? Date()
    }

    private static func minutes(from date: Date) -> Int {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    /// Fails fast on an unwritable destination (probe file write+delete)
    /// instead of discovering it mid-recording, when it's too late to react.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.destinationFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard settings.verifyWritable(url) else {
            folderError = "Папка недоступна для записи"
            return
        }
        folderError = nil
        settings.destinationFolder = url
    }
}
