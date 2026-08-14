import AppKit
import SwiftUI

/// MenuBarExtra content (`.window` style). idle -> start button + shortcuts;
/// recording -> timer, level meters, stop button; other phases -> a simple
/// status line (start/stop are momentary transitions, not spec'd with their
/// own controls).
struct MenuBarView: View {
    var controller: RecordingController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch controller.phase {
            case .idle:
                idleContent
            case .starting:
                statusContent(text: "Подготовка…")
            case .recording:
                recordingContent
            case .stopping:
                statusContent(text: "Остановка…")
            case .finalizing:
                statusContent(text: "Сохранение…")
            }

            if let lastError = controller.lastError {
                Divider()
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private var idleContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Task { await controller.startRecording() }
            } label: {
                Label("Начать запись", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)

            Divider()

            Button("Папка записей") {
                NSWorkspace.shared.open(controller.settings.destinationFolder)
            }

            Button("Настройки…") {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }

            Button("Выйти") {
                NSApp.terminate(nil)
            }
        }
    }

    private var recordingContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(formattedElapsed)
                .font(.system(size: 32, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .center)

            LevelMeterView(label: "Микрофон", level: controller.micLevel)
            LevelMeterView(label: "Собеседники", level: controller.systemLevel)

            if !controller.systemAlive {
                Text("Системный канал недоступен")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if controller.isSuspectedSilent {
                Text("Тишина?")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await controller.stopRecording() }
            } label: {
                Label("Остановить", systemImage: "stop.circle")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    private func statusContent(text: String) -> some View {
        HStack {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var formattedElapsed: String {
        let total = Int(controller.elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
