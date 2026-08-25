import AppKit
import SwiftUI
import UserNotifications

/// Nonactivating panels default `canBecomeKey` to false — override so the
/// menu content can still receive hover/click/Esc without the owning app
/// becoming active (that's the whole point of moving off NSPopover, whose
/// activation dance opens with a visible frame jump on Tahoe).
final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    /// Ленивое, чтобы проверочный режим (--transcribe) не поднимал его вовсе:
    /// контроллер в конструкторе запускает детектор звонков, а прогону
    /// транскрипции ни детектор, ни запись не нужны.
    lazy var controller = RecordingController()
    private let hotKeyManager = HotKeyManager()

    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    // MARK: - Menu bar

    private var statusItem: NSStatusItem?
    private var panel: MenuPanel?
    private var panelClickMonitor: Any?
    private var panelKeyMonitor: Any?
    private var iconTimer: Timer?
    private var didCenterSettingsWindow = false

    /// Settings-scene replacement: no SwiftUI `Settings {}` scene exists
    /// outside a SwiftUI `App`, so this is a plain window shown on demand.
    /// `isReleasedWhenClosed = false` keeps it (and its NSHostingController)
    /// alive across close/reopen instead of tearing it down every time.
    private lazy var settingsWindow: NSWindow = {
        let hostingController = NSHostingController(rootView: SettingsView(settings: controller.settings))
        // Without this the window can collapse to a bare title bar: replacing
        // styleMask after creation re-runs layout before SwiftUI has reported
        // its ideal size (seen live 15.08).
        hostingController.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable]
        window.title = "Настройки SyncRec"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 440, height: 580))
        return window
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        Log.file("app", "launched, build \(build), args: \(CommandLine.arguments.dropFirst().joined(separator: " "))")
        // Defensive: LSUIElement already makes us an accessory app, but set
        // it explicitly in case the bundle's Info.plist gets stripped or
        // rebuilt without it during development.
        NSApp.setActivationPolicy(.accessory)

        registerNotificationCategories()
        UNUserNotificationCenter.current().delegate = self

        // Проверочные режимы не поднимают ничего пользовательского: ни иконки
        // в меню-баре, ни горячей клавиши, ни детектора звонков. Иначе на
        // время прогона в меню висит второй значок того же приложения, и
        // владелец видит два экземпляра — что и случилось 17.08, пока шли
        // проверки транскрипции во время созвона.
        if CommandLine.arguments.contains("--transcribe") {
            runTranscribeProbeIfRequested()
            return
        }

        installSignalHandlers()
        setupStatusItem()
        setupHotKey()
        sweepOrphanedSessions()
        runSmokeTestIfRequested()
    }

    /// Времянки от сессий, которые не дошли до финализации.
    ///
    /// `.caf` пишется так, чтобы пережить падение процесса (каждый буфер
    /// durable сразу), но подобрать эти файлы было некому: `SyncRec/tmp` не
    /// читался нигде, и папки копились бессрочно — на момент ревью их лежало
    /// четыре, ровно по числу крашей и оборванных стартов.
    ///
    /// Свежие не трогаем и говорим о них: там может быть единственная копия
    /// разговора, а собрать её руками недолго —
    /// `afconvert -f m4af -d aac mic.caf out.m4a`.
    private func sweepOrphanedSessions() {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let tmp = support.appendingPathComponent("SyncRec/tmp", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        var recent: [URL] = []
        var swept = 0
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            // Пустые папки удаляем независимо от возраста: в них нечего терять.
            let payload = (try? fm.contentsOfDirectory(atPath: entry.path))?.isEmpty == false
            if let modified, modified > cutoff, payload {
                recent.append(entry)
            } else {
                try? fm.removeItem(at: entry)
                swept += 1
            }
        }
        if swept > 0 || !recent.isEmpty {
            Log.file("app", "времянки: удалено \(swept), осталось незавершённых \(recent.count)")
        }
        if !recent.isEmpty {
            controller.reportOrphanedSessions(count: recent.count, folder: tmp)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit never waits on transcription — cancel before either return path.
        controller.cancelPendingTranscription()
        guard controller.phase != .idle else { return .terminateNow }
        Task { @MainActor in
            await controller.stopRecording()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Menu bar

    /// AppKit replacement for SwiftUI's `MenuBarExtra(.window)`, which never
    /// delivered right-clicks — `sendAction(on:)` below is what makes both
    /// mouse buttons open the same panel.
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "SyncRec")
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        // NSPopover on Tahoe opens with a visible offset from the menu bar
        // button — a plain nonactivating NSPanel, positioned by hand below,
        // doesn't have that problem.
        let panel = MenuPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.contentViewController = NSHostingController(
            rootView: MenuBarView(controller: controller, openSettingsAction: { [weak self] in self?.showSettingsWindow() })
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        self.panel = panel

        startIconTimer()
    }

    @objc private func togglePanel() {
        guard let panel else { return }
        if panel.isVisible {
            closePanel()
        } else {
            showPanel()
        }
    }

    /// Centers the panel under the status item button and clamps it to the
    /// button's screen (8pt margin) — same math either edge of a display.
    private func showPanel() {
        guard let panel, let button = statusItem?.button, let buttonWindow = button.window else { return }
        // Панель создаётся один раз за запуск, поэтому всё, что должно быть
        // актуальным на момент открытия, обновляется здесь, а не в onAppear
        // самой view — та срабатывает единственный раз за жизнь приложения.
        controller.refreshPendingCount()
        // Content is SwiftUI-sized (NSHostingController auto-syncs the
        // window's frame to the view's ideal size); force that pass to
        // finish before reading panel.frame so the width below is current.
        panel.contentView?.layoutSubtreeIfNeeded()

        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let panelWidth = panel.frame.width

        var x = buttonFrame.midX - panelWidth / 2
        if let screenFrame = buttonWindow.screen?.visibleFrame {
            let minX = screenFrame.minX + 8
            let maxX = screenFrame.maxX - panelWidth - 8
            x = min(max(x, minX), maxX)
        }
        let topY = buttonFrame.minY - 4

        panel.setFrameTopLeftPoint(NSPoint(x: x, y: topY))
        panel.makeKeyAndOrderFront(nil)
        installPanelMonitors()
    }

    private func closePanel() {
        panel?.orderOut(nil)
        removePanelMonitors()
    }

    /// Outside click or Esc closes the panel; `resignKey` deliberately does
    /// not — nonactivating panels lose key status very easily (e.g. Spotlight
    /// grabbing it), and that must not be read as "user dismissed the menu".
    private func installPanelMonitors() {
        panelClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }
        panelKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            guard event.keyCode == 53 else { return event }
            self.closePanel()
            return nil
        }
    }

    private func removePanelMonitors() {
        if let panelClickMonitor { NSEvent.removeMonitor(panelClickMonitor) }
        panelClickMonitor = nil
        if let panelKeyMonitor { NSEvent.removeMonitor(panelKeyMonitor) }
        panelKeyMonitor = nil
    }

    /// Polls phase/elapsed at 1 Hz instead of observing `controller` directly:
    /// `@Observable` change tracking is a SwiftUI View-body mechanism, AppKit
    /// has no equivalent, so this is the simplest reliable way to keep the
    /// status item icon/title in sync outside of one.
    private func startIconTimer() {
        updateStatusItem()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStatusItem() }
        }
        RunLoop.main.add(timer, forMode: .common)
        iconTimer = timer
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        switch controller.phase {
        case .recording:
            // Colored (non-template) red glyph — the only phase where the
            // icon should stand out instead of adapting to the menu bar tint.
            let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Идёт запись")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
            image?.isTemplate = false
            button.image = image
            button.attributedTitle = NSAttributedString(
                string: " \(formattedElapsed)",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
            )
        case .finalizing:
            let image = NSImage(systemSymbolName: "hourglass.circle", accessibilityDescription: "Сохранение записи")
            image?.isTemplate = true
            button.image = image
            button.attributedTitle = NSAttributedString(string: "")
        default:
            let image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "SyncRec")
            image?.isTemplate = true
            button.image = image
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    private var formattedElapsed: String { controller.elapsed.asElapsedClock }

    private func showSettingsWindow() {
        if !didCenterSettingsWindow {
            settingsWindow.center()
            didCenterSettingsWindow = true
        }
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Global hotkey (⌥⌘R)

    private func setupHotKey() {
        hotKeyManager.handler = { [weak self] in
            Task { @MainActor in await self?.controller.toggleRecording() }
        }
        // SettingsStore has no AppKit/Carbon dependency of its own — it just
        // calls this closure back whenever the toggle changes, from
        // SettingsView or anywhere else `hotkeyEnabled` gets set.
        controller.settings.onHotkeyEnabledChanged = { [weak self] enabled in
            Task { @MainActor in self?.applyHotKeyEnabled(enabled) }
        }
        applyHotKeyEnabled(controller.settings.hotkeyEnabled)
    }

    private func applyHotKeyEnabled(_ enabled: Bool) {
        if enabled {
            hotKeyManager.register()
            // Комбинацию мог занять кто-то другой. Молчать об этом нельзя:
            // тумблер стоит в «включено», а хоткей не работает — выглядит
            // как поломка приложения.
            controller.settings.hotkeyError = hotKeyManager.lastRegistrationError
        } else {
            hotKeyManager.unregister()
            controller.settings.hotkeyError = nil
        }
    }

    // MARK: - Notifications

    private func registerNotificationCategories() {
        let showInFinder = UNNotificationAction(
            identifier: RecordingNotifier.showInFinderActionIdentifier,
            title: "Показать в Finder",
            options: [.foreground]
        )
        let savedCategory = UNNotificationCategory(
            identifier: RecordingNotifier.savedCategoryIdentifier,
            actions: [showInFinder],
            intentIdentifiers: [],
            options: []
        )

        // No .foreground here — starting a background recording doesn't need
        // to bring anything forward, SyncRec is already running as an
        // accessory app.
        let startRecording = UNNotificationAction(
            identifier: RecordingNotifier.startRecordingActionIdentifier,
            title: "Записать",
            options: []
        )
        // «Записать» первым — на баннере оно и останется кнопкой, остальные
        // система соберёт под раскрывающимся меню. Шаги вместо одного жёсткого
        // «2 часа»: сколько нужно тишины, зависит от того, это один неудачный
        // звонок или весь день такой.
        let snoozeActions = SnoozeStep.allCases.map { step in
            UNNotificationAction(identifier: step.rawValue, title: step.title, options: [])
        }
        let callCategory = UNNotificationCategory(
            identifier: RecordingNotifier.callCategoryIdentifier,
            actions: [startRecording] + snoozeActions,
            intentIdentifiers: [],
            options: []
        )

        let openNote = UNNotificationAction(
            identifier: RecordingNotifier.openNoteActionIdentifier,
            title: "Заметка",
            options: [.foreground]
        )
        let openHtml = UNNotificationAction(
            identifier: RecordingNotifier.openHtmlActionIdentifier,
            title: "ТЗ",
            options: [.foreground]
        )
        let packReadyCategory = UNNotificationCategory(
            identifier: RecordingNotifier.packReadyCategoryIdentifier,
            actions: [openNote, openHtml],
            intentIdentifiers: [],
            options: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([savedCategory, callCategory, packReadyCategory])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let isShowAction = response.actionIdentifier == RecordingNotifier.showInFinderActionIdentifier
        let isStartRecordingAction = response.actionIdentifier == RecordingNotifier.startRecordingActionIdentifier
        let isDefaultTap = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let isCallCategory = response.notification.request.content.categoryIdentifier == RecordingNotifier.callCategoryIdentifier
        let isPackReadyCategory = response.notification.request.content.categoryIdentifier == RecordingNotifier.packReadyCategoryIdentifier
        let isOpenNoteAction = response.actionIdentifier == RecordingNotifier.openNoteActionIdentifier
        let isOpenHtmlAction = response.actionIdentifier == RecordingNotifier.openHtmlActionIdentifier

        if let step = SnoozeStep(rawValue: response.actionIdentifier) {
            Task { @MainActor in
                let until = step.until()
                controller.settings.detectSnoozeUntil = until
                Log.file("calldetect", "детект отложен (\(step.title)) до \(until)")
            }
        } else if isStartRecordingAction || (isCallCategory && isDefaultTap) {
            Task { @MainActor in
                await controller.startRecording(startedByDetector: true)
            }
        } else if isPackReadyCategory {
            let userInfo = response.notification.request.content.userInfo
            if isOpenHtmlAction, let htmlPath = userInfo["htmlPath"] as? String {
                NSWorkspace.shared.open(URL(fileURLWithPath: htmlPath))
            } else if isOpenNoteAction || isDefaultTap,
                      let notePath = userInfo["notePath"] as? String {
                openInObsidian(notePath: notePath)
            }
        } else if isShowAction || isDefaultTap,
           let path = response.notification.request.content.userInfo["fileURL"] as? String {
            let url = URL(fileURLWithPath: path)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        completionHandler()
    }

    /// Opens a decision note in Obsidian via its custom URI scheme, resolving
    /// `notePath` (absolute) to a vault-relative, percent-encoded `file=`
    /// param. Anything outside the vault — e.g. a sandboxed test run with
    /// `SYNCPACK_VAULT` pointed elsewhere — has no meaningful Obsidian URI,
    /// so it falls back to just revealing the file.
    private func openInObsidian(notePath: String) {
        let vaultRoot = controller.settings.vaultRoot.path
        guard notePath.hasPrefix(vaultRoot + "/") else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: notePath)])
            return
        }
        var relative = String(notePath.dropFirst(vaultRoot.count + 1))
        if relative.hasSuffix(".md") {
            relative.removeLast(3)
        }
        guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: Self.uriUnreservedCharacters),
              let url = URL(string: "obsidian://open?vault=Vault&file=\(encoded)") else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: notePath)])
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// RFC 3986 "unreserved" set (ASCII letters/digits + `-_.~`) — everything
    /// else, including `/`, spaces and Cyrillic, gets percent-encoded. Using
    /// `.urlQueryAllowed` here would leave `&`/`=`/`+` raw and corrupt the
    /// query string for any note title that happens to contain them.
    private static let uriUnreservedCharacters: CharacterSet =
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")

    // MARK: - Signals

    /// Ignore the default disposition first so DispatchSource is the only
    /// thing that reacts — otherwise the process could die before our
    /// handler gets a chance to stop the recording gracefully.
    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            Task { @MainActor in
                await self?.controller.stopRecording()
                exit(0)
            }
        }
        termSource.resume()
        sigtermSource = termSource

        signal(SIGINT, SIG_IGN)
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            Task { @MainActor in
                await self?.controller.stopRecording()
                exit(0)
            }
        }
        intSource.resume()
        sigintSource = intSource
    }

    /// `--transcribe <file>`: runs one recording through the real
    /// `NativeWhisper` and prints the text and how long it took, then quits.
    /// Sibling of `--smoke-test` above — the same idea applied to the other
    /// half of the app, and the only way to compare transcription settings
    /// on identical audio without recording something new each time (this is
    /// how the VAD parameters were chosen; the next thing it's needed for is
    /// checking behaviour on an hour-long recording, which has never been
    /// tried). Inert unless the flag is present.
    private func runTranscribeProbeIfRequested() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--transcribe"), args.indices.contains(index + 1) else { return }
        let url = URL(fileURLWithPath: args[index + 1])
        Task {
            let whisper = NativeWhisper()
            let started = Date()
            do {
                let text = try await whisper.transcribe(url: url, language: "ru")
                print("TIME: \(String(format: "%.2f", Date().timeIntervalSince(started)))")
                print("TEXT: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            } catch {
                print("ERROR: \(error.localizedDescription)")
            }
            exit(0)
        }
    }

    // MARK: - QA smoke test mode

    /// `--smoke-test --duration N [--output-dir DIR]`: after a 1.5s settle
    /// delay, starts recording, stops it after N seconds and quits once the
    /// finalize pass completes. Inert unless the flag is present — never
    /// runs during a normal launch. Scheduled here (rather than immediately)
    /// so it always fires after AppKit has finished bringing the app up.
    private func runSmokeTestIfRequested() {
        let args = CommandLine.arguments
        guard args.contains("--smoke-test") else { return }

        var duration: TimeInterval = 10
        if let durationIndex = args.firstIndex(of: "--duration"), args.indices.contains(durationIndex + 1),
           let parsed = TimeInterval(args[durationIndex + 1]) {
            duration = parsed
        }

        if let outputDirIndex = args.firstIndex(of: "--output-dir"), args.indices.contains(outputDirIndex + 1) {
            let path = args[outputDirIndex + 1]
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            controller.settings.destinationOverride = url
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.controller.startRecording()
                try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                await self.controller.stopRecording()
                NSApp.terminate(nil)
            }
        }
    }
}
