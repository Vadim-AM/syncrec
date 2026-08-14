import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    let controller = RecordingController()

    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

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
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.phase != .idle else { return .terminateNow }
        Task { @MainActor in
            await controller.stopRecording()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Notifications

    private func registerNotificationCategories() {
        let showInFinder = UNNotificationAction(
            identifier: RecordingNotifier.showInFinderActionIdentifier,
            title: "Показать в Finder",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: RecordingNotifier.savedCategoryIdentifier,
            actions: [showInFinder],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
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
        let isDefaultTap = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        if isShowAction || isDefaultTap,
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
}
