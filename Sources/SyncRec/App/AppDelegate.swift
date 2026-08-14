import AppKit
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    let controller = RecordingController()

    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    // MARK: - Menu bar

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var iconTimer: Timer?
    private var didCenterSettingsWindow = false

    /// Settings-scene replacement: no SwiftUI `Settings {}` scene exists
    /// outside a SwiftUI `App`, so this is a plain window shown on demand.
    /// `isReleasedWhenClosed = false` keeps it (and its NSHostingController)
    /// alive across close/reopen instead of tearing it down every time.
    private lazy var settingsWindow: NSWindow = {
        let hostingController = NSHostingController(rootView: SettingsView(settings: controller.settings))
        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable]
        window.title = "Настройки SyncRec"
        window.isReleasedWhenClosed = false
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

        installSignalHandlers()
        setupStatusItem()
        runSmokeTestIfRequested()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
    /// mouse buttons open the same popover.
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "SyncRec")
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarView(controller: controller, openSettingsAction: { [weak self] in self?.showSettingsWindow() })
        )
        self.popover = popover

        startIconTimer()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if let popover, popover.isShown {
            popover.close()
        } else {
            popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Transient popovers only auto-close on outside clicks once we're
            // the active app — without this, the click that opens the
            // popover can end up also being read as the closing click.
            NSApp.activate(ignoringOtherApps: true)
        }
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
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Идёт запись")
            button.attributedTitle = NSAttributedString(
                string: " \(formattedElapsed)",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
            )
        case .finalizing:
            button.image = NSImage(systemSymbolName: "hourglass.circle", accessibilityDescription: "Сохранение записи")
            button.attributedTitle = NSAttributedString(string: "")
        default:
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "SyncRec")
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    private var formattedElapsed: String {
        let total = Int(controller.elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func showSettingsWindow() {
        if !didCenterSettingsWindow {
            settingsWindow.center()
            didCenterSettingsWindow = true
        }
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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
        let callCategory = UNNotificationCategory(
            identifier: RecordingNotifier.callCategoryIdentifier,
            actions: [startRecording],
            intentIdentifiers: [],
            options: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([savedCategory, callCategory])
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

        if isStartRecordingAction || (isCallCategory && isDefaultTap) {
            Task { @MainActor in
                await controller.startRecording(startedByDetector: true)
            }
        } else if isShowAction || isDefaultTap,
           let path = response.notification.request.content.userInfo["fileURL"] as? String {
            let url = URL(fileURLWithPath: path)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        completionHandler()
    }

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
