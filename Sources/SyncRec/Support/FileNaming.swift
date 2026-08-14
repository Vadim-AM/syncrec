import Foundation

/// Builds the `sync_yyyy-MM-dd_HHmm` base name used for recordings, resolving
/// same-minute collisions with `_2`, `_3`, ... suffixes.
enum FileNaming {
    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter
    }

    /// Returns a base name (no extension) guaranteed not to collide with an
    /// existing `<name>.m4a` in `folder`. Split mode adds its own `_mic`/
    /// `_system` suffixes on top of this, which is safe: two sessions
    /// starting in the same minute are already vanishingly rare.
    static func uniqueBaseName(startingAt date: Date = Date(), in folder: URL, fileManager: FileManager = .default) -> String {
        let stem = "sync_\(formatter().string(from: date))"
        var candidate = stem
        var suffix = 2
        while fileManager.fileExists(atPath: folder.appendingPathComponent("\(candidate).m4a").path) {
            candidate = "\(stem)_\(suffix)"
            suffix += 1
        }
        return candidate
    }
}
