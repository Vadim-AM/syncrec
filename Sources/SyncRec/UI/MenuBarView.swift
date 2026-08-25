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

    /// Есть чем управлять: либо свежий транскрипт этой сессии, либо
    /// накопившиеся на диске.
    private var showsPackSection: Bool {
        controller.lastTranscriptURL != nil || controller.pendingTranscriptCount > 0
    }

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
                Label("Начать запись", systemImage: "record.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .frame(height: 40)
            .padding(.bottom, 8)

            Divider()
                .padding(.bottom, 4)

            if let lastRecording = controller.lastRecording {
                MenuRow(title: lastRecordingLabel(lastRecording), systemImage: "waveform") {
                    NSWorkspace.shared.activateFileViewerSelecting([lastRecording.url])
                }
                Text(packStatusLine)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                if case .failed(let reason) = controller.packState {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 8)
                }
            }

            if let transcribingStatus = controller.transcribingStatus {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(transcribingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }

            if controller.isBuildingPacks {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(buildingStatusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }

            // Раньше весь блок висел на «была ли запись в этой сессии», и
            // после перезапуска приложения разобрать вчерашнюю встречу было
            // нечем: транскрипты на диске лежат, а управления нет.
            if showsPackSection {
                // Заголовок секции — не украшение: тумблеры и переключатель
                // висели сразу под кнопкой записи, и к чему относятся
                // «Заметка / HTML / ТЗ», приходилось догадываться.
                SectionHeader(title: "Разбор встречи")

                // Тумблеры прямо в панели, а не в настройках: что нужно от
                // конкретной встречи, понятно ровно в момент, когда смотришь
                // на неё. Ходить за этим в отдельное окно — значит собрать
                // лишнее и потом удалять.
                //
                // Отступ 8 — тот же, что у строк меню ниже: у секции одна
                // левая граница на все элементы, иначе глаз спотыкается о три
                // разные вертикали.
                HStack(spacing: 10) {
                    PackToggle(title: "Заметка", isOn: Binding(
                        get: { controller.settings.packNote },
                        set: { controller.settings.packNote = $0 }
                    ))
                    PackToggle(title: "HTML", isOn: Binding(
                        get: { controller.settings.packHtml },
                        set: { controller.settings.packHtml = $0 }
                    ))
                    PackToggle(title: "ТЗ", isOn: Binding(
                        get: { controller.settings.packSpec },
                        set: { controller.settings.packSpec = $0 }
                    ))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)

                // Снятые все три тумблера — состояние, из которого кнопки
                // сборки ничего не сделают. Раньше это выяснялось только после
                // нажатия, ошибкой внизу панели; теперь причина видна там же,
                // где её создают.
                if nothingSelected {
                    Text("Выбери, что собрать")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)
                }

                // Где считать — рядом с тем, что считать: выбор между облаком
                // и локальной моделью делается не раз навсегда, а по встрече.
                // Нужен результат сейчас и с деталями — облако; можно подождать
                // минуту и не тратить лимит — локально.
                BackendPicker(backend: Binding(
                    get: { controller.settings.packBackend },
                    set: { controller.settings.packBackend = $0 }
                ))
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 4)

                if controller.lastTranscriptURL != nil {
                    MenuRow(title: "Собрать пакет", systemImage: "sparkles") {
                        guard controller.lastTranscriptURL != nil, !controller.isBuildingPacks else { return }
                        Log.file("ui", "build pack button tapped")
                        controller.buildPack()
                    }
                    .opacity(packButtonDisabled ? 0.4 : 1.0)
                }

                if controller.pendingTranscriptCount > 0 {
                    MenuRow(
                        title: "Разобрать накопившееся локально · \(controller.pendingTranscriptCount)",
                        systemImage: "square.stack.3d.up"
                    ) {
                        guard !controller.isBuildingPacks else { return }
                        Log.file("ui", "batch pack button tapped")
                        controller.buildPendingPacks()
                    }
                    .opacity(batchButtonDisabled ? 0.4 : 1.0)
                }

                // Разбор и навигация по приложению — разные вещи: без этой
                // черты «Разобрать накопившееся» читалось как соседка «Папки
                // записей».
                Divider()
                    .padding(.vertical, 4)
            }

            // Снять откладывание было нечем: кнопка в уведомлении есть, а
            // обратной — нигде. С шагом «до завтра» это стало ловушкой на
            // целый день, поэтому строка появляется ровно на время молчания.
            if controller.settings.isDetectSnoozed {
                MenuRow(title: "Вернуть автодетект", systemImage: "bell") {
                    Log.file("ui", "snooze cancelled from panel")
                    controller.settings.detectSnoozeUntil = nil
                }
            }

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

            DetectStatusRow(text: detectStatusLine, isActive: isDetectActive, action: openSettingsAction)
        }
    }

    /// «Последняя запись» — «sync_2026-08-14_1430 · 25 с · 2,1 МБ».
    private func lastRecordingLabel(_ recording: (url: URL, duration: TimeInterval, sizeBytes: Int64)) -> String {
        let name = recording.url.deletingPathExtension().lastPathComponent
        return "\(name) · \(formatDuration(recording.duration)) · \(formatSize(recording.sizeBytes))"
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let total = Int(duration)
        if total < 60 {
            return "\(total) с"
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func formatSize(_ bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_048_576.0
        return String(format: "%.1f МБ", megabytes).replacingOccurrences(of: ".", with: ",")
    }

    /// «Записано ✓ · Транскрипт ✓ · Пакет …» — caption под строкой последней
    /// записи (виден только пока `lastRecording` не nil, т.е. «Записано»
    /// всегда истинно в контексте, где эта строка рисуется).
    private var packStatusLine: String {
        let transcriptMark: String
        if controller.lastTranscriptURL != nil {
            transcriptMark = "✓"
        } else if controller.transcribingStatus != nil {
            transcriptMark = "…"
        } else {
            transcriptMark = "—"
        }

        let packMark: String
        switch controller.packState {
        case .none: packMark = "—"
        case .building: packMark = "…"
        // Состав, а не голая галочка: «Пакет ✓» одинаково ставился и за
        // полный пакет, и за один HTML без заметки — отличить собранное от
        // недособранного было нельзя.
        case .done:
            let parts = controller.settings.packArtifactsValue
                .split(separator: ",")
                .map { part -> String in
                    switch part {
                    case "note": return "заметка"
                    case "html": return "HTML"
                    case "spec": return "ТЗ"
                    default: return String(part)
                    }
                }
            packMark = parts.isEmpty ? "✓" : "✓ (\(parts.joined(separator: " · ")))"
        case .failed: packMark = "✗"
        }

        return "Записано ✓ · Транскрипт \(transcriptMark) · Пакет \(packMark)"
    }

    /// Ни одной части пакета не выбрано — собирать нечего.
    private var nothingSelected: Bool {
        controller.settings.packArtifactsValue.isEmpty
    }

    private var packButtonDisabled: Bool {
        controller.lastTranscriptURL == nil || controller.isBuildingPacks || nothingSelected
    }

    private var batchButtonDisabled: Bool {
        controller.isBuildingPacks || nothingSelected
    }

    /// «Claude собирает пакет…» / «Локальная модель разбирает…» /
    /// «Разбираю пачку · 3 из 7».
    private var buildingStatusLine: String {
        if let progress = controller.batchProgress {
            return "Разбираю пачку · \(progress.done) из \(progress.total)"
        }
        return controller.settings.packBackend == .local
            ? "Локальная модель разбирает…"
            : "Claude собирает пакет…"
    }

    private var isDetectActive: Bool {
        let settings = controller.settings
        return settings.callDetectMode != .off && settings.isWithinDetectionWindow()
    }

    /// «Автодетект: выключен» / «…спрашивать · буд 9–18» / «…записывать ·
    /// ежедневно 8–20», плюс « (вне окна)», если режим включён, но текущее
    /// время вне расписания. Отложенный детект показывает срок молчания:
    /// иначе человек, нажавший «До завтра», весь день гадает, почему тихо.
    private var detectStatusLine: String {
        let settings = controller.settings
        guard settings.callDetectMode != .off else { return "Автодетект: выключен" }

        if settings.isDetectSnoozed, let until = settings.detectSnoozeUntil {
            return "Автодетект: молчит до \(snoozeUntilLabel(until))"
        }

        let schedule = settings.detectWeekdaysOnly ? "буд" : "ежедневно"
        // Круглые часы пишем без «:00»: полный формат разрывал строку надвое,
        // и второй строкой висело обрезанное «18:00».
        let range = "\(shortTime(settings.detectFromMinutes))–\(shortTime(settings.detectToMinutes))"
        let verb = settings.callDetectMode == .ask ? "спрашивать" : "записывать"
        var line = "Автодетект: \(verb) · \(schedule) \(range)"
        if !settings.isWithinDetectionWindow() {
            line += " (вне окна)"
        }
        return line
    }

    /// «9» для 09:00, «9:30» для 09:30.
    private func shortTime(_ minutesOfDay: Int) -> String {
        let hours = minutesOfDay / 60
        let minutes = minutesOfDay % 60
        return minutes == 0 ? "\(hours)" : String(format: "%d:%02d", hours, minutes)
    }

    /// «16:45» для сегодняшнего срока, «завтра» — для полуночи и дальше:
    /// «молчит до 00:00» человек прочитает как «до сегодняшней полуночи»
    /// и будет прав только формально.
    private func snoozeUntilLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            let components = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
        }
        return "завтра"
    }

    private var recordingContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                PulsingDot()
                Text(formattedElapsed)
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            LevelMeterView(label: "Микрофон", level: controller.micLevel)
            if let name = controller.currentMicName {
                Text(name).font(.caption2).foregroundStyle(.tertiary)
            }
            LevelMeterView(label: systemMeterLabel, level: controller.systemLevel)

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

    private var systemMeterLabel: String {
        guard let appName = controller.currentCallAppName else { return "Собеседники" }
        return "Собеседники · \(appName)"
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

    private var formattedElapsed: String { controller.elapsed.asElapsedClock }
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

/// Same hover treatment as `MenuRow`, but caption-sized text with a leading
/// status dot instead of an SF Symbol — used for the autodetect status line.
private struct DetectStatusRow: View {
    let text: String
    let isActive: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isActive ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                Text(text)
                    .font(.caption2)
                    .foregroundStyle(isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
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
        .padding(.top, 4)
    }
}

/// Recording indicator next to the elapsed timer: opacity breathes 1.0↔0.4
/// on a ~1s loop, started once on appear.
private struct PulsingDot: View {
    @State private var isDim = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 8, height: 8)
            .opacity(isDim ? 0.4 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    isDim = true
                }
            }
    }
}

/// Заголовок смысловой группы в панели — тем же отступом, что и строки меню,
/// чтобы у секции была одна левая граница.
private struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .kerning(0.7)
            .textCase(.uppercase)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }
}

/// Где считать разбор. Сегменты, а не третий чекбокс в ряду тумблеров:
/// «облако/локально» — это выбор одного из двух, а не ещё одна включаемая
/// часть пакета, и путать эти два вида выбора одинаковым видом нельзя.
///
/// Два решения по виду, оба из первой версии, которая смотрелась чужеродно:
/// сегменты делят ширину поровну (иначе дорожка заканчивалась пустым серым
/// хвостом), а выбранный подсвечен мягкой заливкой акцента, а не сплошной —
/// сплошная спорила по весу с «Начать запись» и перетягивала взгляд на себя.
private struct BackendPicker: View {
    @Binding var backend: PackBackend

    var body: some View {
        HStack(spacing: 3) {
            ForEach(PackBackend.allCases, id: \.self) { option in
                segment(option)
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.14))
        )
    }

    private func segment(_ option: PackBackend) -> some View {
        let isSelected = backend == option
        return Text(option.title)
            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.clear)
            )
            .contentShape(Rectangle())
            .onTapGesture { backend = option }
            .animation(.easeOut(duration: 0.12), value: isSelected)
    }
}

/// Компактный переключатель части пакета — размером с текст, чтобы три
/// штуки помещались в одну строку меню и не превращали панель в форму.
private struct PackToggle: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 8) {
                // Ширина и отступ — те же 16 и 8, что у иконок строк меню:
                // подписи тумблеров встают в одну левую колонку с «Папкой
                // записей» и «Настройками». Фиксированная ширина заодно
                // держит подпись на месте: заполненный квадрат чуть шире
                // пустого, и без неё текст ездил на каждое нажатие.
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .frame(width: 16)
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                Text(title)
                    .foregroundStyle(isOn ? Color.primary : Color.secondary)
            }
            .font(.system(size: 12))
        }
        .buttonStyle(.plain)
    }
}
