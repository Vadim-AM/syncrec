import AppKit

/// AppKit lifecycle instead of a SwiftUI `App` — `MenuBarExtra(.window)` never
/// delivered right-clicks at all, so the whole menu bar layer moved to
/// `NSStatusItem`/`NSPopover` inside `AppDelegate`. `NSApplication.delegate`
/// is weak, so the delegate is pinned in a static var here to keep it alive
/// for the process lifetime.
@main
enum AppMain {
    private static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        self.delegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
