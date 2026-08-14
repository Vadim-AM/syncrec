import Foundation
import Observation

/// UserDefaults-backed settings, observable so SettingsView and
/// RecordingController pick up changes live.
@Observable
final class SettingsStore {
    private enum Keys {
        static let outputMode = "outputMode"
        static let destinationFolderPath = "destinationFolderPath"
        static let micDeviceUID = "micDeviceUID"
    }

    private let defaults: UserDefaults

    var outputMode: OutputMode {
        didSet { defaults.set(outputMode.rawValue, forKey: Keys.outputMode) }
    }

    /// Real filesystem URL resolved via FileManager, never a hardcoded
    /// `"~/Desktop"` string — the account's actual home directory may differ.
    var destinationFolder: URL {
        didSet { defaults.set(destinationFolder.path, forKey: Keys.destinationFolderPath) }
    }

    /// Set only by the --smoke-test QA mode: overrides the destination for
    /// this process without touching the persisted user setting (a smoke run
    /// must never permanently redirect real recordings to /tmp — that
    /// happened live on 14.08).
    var destinationOverride: URL?

    var effectiveDestinationFolder: URL { destinationOverride ?? destinationFolder }

    /// nil = "Авто": pick the mic of the active call at recording time
    /// (`CoreAudioUtils.autoSelectInputDevice()`), falling back to the
    /// built-in mic when nothing is running yet.
    var micDeviceUID: String? {
        didSet { defaults.set(micDeviceUID, forKey: Keys.micDeviceUID) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let raw = defaults.string(forKey: Keys.outputMode), let mode = OutputMode(rawValue: raw) {
            outputMode = mode
        } else {
            outputMode = .stereo
        }

        if let path = defaults.string(forKey: Keys.destinationFolderPath) {
            destinationFolder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            destinationFolder = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        }

        micDeviceUID = defaults.string(forKey: Keys.micDeviceUID)
    }

    /// Tries writing (and immediately removing) a marker file in `folder` —
    /// used by SettingsView to fail fast when the user picks a
    /// read-only/unavailable destination instead of discovering it mid-recording.
    func verifyWritable(_ folder: URL) -> Bool {
        let probe = folder.appendingPathComponent(".syncrec-write-test-\(UUID().uuidString)")
        let fm = FileManager.default
        guard fm.createFile(atPath: probe.path, contents: Data()) else { return false }
        try? fm.removeItem(at: probe)
        return true
    }
}
