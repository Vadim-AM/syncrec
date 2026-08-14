import AppKit
import SwiftUI

@main
struct SyncRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Self.runSmokeTestIfRequested(controller: appDelegate.controller)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(controller: appDelegate.controller)
        } label: {
            StatusBarLabel(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(settings: appDelegate.controller.settings)
        }
    }

    // MARK: - QA smoke test mode

    /// `--smoke-test --duration N [--output-dir DIR]`: after a 1.5s settle
    /// delay, starts recording, stops it after N seconds and quits once the
    /// finalize pass completes. Inert unless the flag is present — never
    /// runs during a normal launch. Scheduled here (rather than immediately)
    /// so it always fires after AppKit has finished bringing the app up.
    private static func runSmokeTestIfRequested(controller: RecordingController) {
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

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            Task { @MainActor in
                await controller.startRecording()
                try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                await controller.stopRecording()
                NSApp.terminate(nil)
            }
        }
    }
}
