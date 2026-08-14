import OSLog

/// Factory for subsystem-scoped loggers. One subsystem for the whole app so
/// `log show --predicate 'subsystem == "com.syncrec.app"'` catches everything.
enum Log {
    static let subsystem = "com.syncrec.app"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
