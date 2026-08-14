import AppKit
import CoreAudio
import SwiftUI

struct SettingsView: View {
    var settings: SettingsStore
    @State private var folderError: String?
    @State private var inputDevices: [(id: AudioDeviceID, uid: String, name: String)] = []

    var body: some View {
        Form {
            Picker("Режим записи", selection: Binding(
                get: { settings.outputMode },
                set: { settings.outputMode = $0 }
            )) {
                Text("Стерео (мик / собеседники)").tag(OutputMode.stereo)
                Text("Моно-микс").tag(OutputMode.monoMix)
                Text("Раздельные файлы").tag(OutputMode.split)
            }
            .pickerStyle(.radioGroup)

            HStack {
                Text(settings.destinationFolder.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Выбрать…") { chooseFolder() }
            }
            if let folderError {
                Text(folderError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Picker("Микрофон", selection: Binding(
                get: { settings.micDeviceUID ?? "" },
                set: { settings.micDeviceUID = $0.isEmpty ? nil : $0 }
            )) {
                Text("Авто — микрофон активного звонка, иначе встроенный").tag("")
                ForEach(inputDevices, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { inputDevices = CoreAudioUtils.listInputDevices() }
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
