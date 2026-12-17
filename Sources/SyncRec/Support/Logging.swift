import Foundation
import OSLog

/// Factory for subsystem-scoped loggers. One subsystem for the whole app so
/// `log show --predicate 'subsystem == "com.syncrec.app"'` catches everything.
///
/// Additionally mirrors key events into a plain text file — on this machine
/// `log show` returns nothing for this process (cause unknown), which made
/// live incidents undebuggable. The file is tiny, append-only and survives
/// crashes: ~/Library/Application Support/SyncRec/syncrec.log
enum Log {
    static let subsystem = "com.syncrec.app"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    private static let fileLock = NSLock()

    /// nil вне самого приложения: прогон тестов не должен засорять его журнал.
    private static let fileURL: URL? = {
        guard ProcessInfo.processInfo.processName == "SyncRec" else { return nil }
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SyncRec", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("syncrec.log")
    }()

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Максимальный размер журнала. Держать его вечнорастущим незачем: это
    /// трассировка последних сессий, а не архив.
    private static let maxLogBytes: UInt64 = 4 * 1024 * 1024

    /// Один предыдущий файл сохраняется (`syncrec.log.1`) — расследовать
    /// вчерашний сбой по обрезанному журналу невозможно.
    private static func rotateIfNeeded(_ fileURL: URL) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? UInt64,
              size > maxLogBytes else { return }
        let previous = fileURL.deletingLastPathComponent().appendingPathComponent("syncrec.log.1")
        try? fm.removeItem(at: previous)
        try? fm.moveItem(at: fileURL, to: previous)
        fm.createFile(atPath: fileURL.path, contents: nil)
    }

    /// Appends one line to the trace file (and echoes to os_log). Never
    /// throws, never blocks meaningfully — safe from any thread.
    static func file(_ category: String, _ message: String) {
        logger(category).notice("\(message, privacy: .public)")
        let line = "\(timestampFormatter.string(from: Date())) [\(category)] \(message)\n"
        guard let fileURL, let data = line.data(using: .utf8) else { return }
        fileLock.lock()
        defer { fileLock.unlock() }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        rotateIfNeeded(fileURL)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
