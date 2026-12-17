import Foundation

/// Папки сессий, не дошедших до сведения: падение процесса или ошибка финализации.
///
/// Папка со звуком — единственная копия разговора, поэтому она не удаляется
/// никогда, сколько бы ни пролежала. Пустые убираются через сутки.
enum SessionLeftovers {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SyncRec/tmp", isDirectory: true)
    }

    static func sweep(_ folder: URL = folder, now: Date = Date()) -> (removed: Int, unfinished: [URL]) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        )) ?? []

        var removed = 0
        var unfinished: [URL] = []
        for entry in entries {
            if hasAudio(entry) {
                unfinished.append(entry)
                continue
            }
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, now.timeIntervalSince(modified) > 24 * 60 * 60 else { continue }
            if (try? fm.removeItem(at: entry)) != nil { removed += 1 }
        }
        return (removed, unfinished)
    }

    /// Дорожка короче секунды — след сорванного старта, а не запись.
    private static func hasAudio(_ session: URL) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.contains { ((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) >= CAFWriter.bytesPerSecond }
    }
}
