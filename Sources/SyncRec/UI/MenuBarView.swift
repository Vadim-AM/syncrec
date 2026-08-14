import AppKit
import SwiftUI

/// Panel content hosted by AppDelegate's NSStatusItem/MenuPanel. idle -> start
/// button + shortcuts; recording -> timer, level meters, stop button; other
/// phases -> a simple status line (start/stop are momentary transitions, not
/// spec'd with their own controls).
struct MenuBarView: View {
    var controller: RecordingController
    var openSettingsAction: () -> Void

    @State private var appeared = false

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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .scaleEffect(appeared ? 1 : 0.98)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: 0.12)) {
                appeared = true
            }
        }
    }

    private var idleContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Log.file("ui", "start button tapped")
                Task { await controller.startRecording() }
            } label: {
                Label("Начать запись", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .padding(.bottom, 8)

            Divider()
                .padding(.bottom, 4)

            MenuRow(title: "Папка записей", systemImage: "folder") {
                NSWorkspace.shared.open(controller.settings.destinationFolder)
            }

            MenuRow(title: "Настройки…", systemImage: "gearshape") {
                openSettingsAction()
            }

            Divider()
                .padding(.vertical, 4)

            MenuRow(title: "Выйти", systemImage: "power") {
                NSApp.terminate(nil)
            }

            Text(detectStatusLine)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
    }

    /// «Автодетект: выключен» / «…спрашивать · буд 09:00–18:00» /
    /// «…записывать · ежедневно 08:00–20:00», плюс « (сейчас вне окна)»,
    /// если режим включён, но текущее время вне расписания.
    private var detectStatusLine: String {
        let settings = controller.settings
        guard settings.callDetectMode != .off else { return "Автодетект: выключен" }

        let schedule = settings.detectWeekdaysOnly ? "буд" : "ежедневно"
        let range = String(
            format: "%02d:%02d–%02d:%02d",
            settings.detectFromMinutes / 60, settings.detectFromMinutes % 60,
            settings.detectToMinutes / 60, settings.detectToMinutes % 60
        )
        let verb = settings.callDetectMode == .ask ? "спрашивать" : "записывать"
        var line = "Автодетект: \(verb) · \(schedule) \(range)"
        if !settings.isWithinDetectionWindow() {
            line += " (сейчас вне окна)"
        }
        return line
    }

    private var recordingContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(formattedElapsed)
                .font(.system(size: 32, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .center)

            LevelMeterView(label: "Микрофон", level: controller.micLevel)
            if let name = controller.currentMicName {
                Text(name).font(.caption2).foregroundStyle(.tertiary)
            }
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
                Log.file("ui", "stop button tapped")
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

/// Flat, full-width row styled like a native menu item: quiet by default,
/// accent-tinted highlight with white content on hover.
private struct MenuRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .frame(width: 16)
                    .foregroundStyle(isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                Text(title)
                    .foregroundStyle(isHovered ? Color.white : Color.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.accentColor : Color.clear)
        )
        .onHover { isHovered = $0 }
    }
}
