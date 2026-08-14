import Foundation

/// Recording state machine. UI (AppDelegate's status item, MenuBarView)
/// switches on this directly instead of tracking booleans.
enum RecordingPhase: Equatable {
    case idle
    case starting
    case recording
    case stopping
    case finalizing
}

enum RecordingError: Error, LocalizedError {
    case permissionDenied(String)
    case tapSetupFailed(OSStatus)
    case micSetupFailed(String)
    case finalizeFailed(micURL: URL, systemURL: URL, underlying: Error)
    case sessionSetupFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let hint):
            return "Доступ запрещён: \(hint)"
        case .tapSetupFailed(let status):
            return "Не удалось создать захват системного звука (OSStatus \(status))"
        case .micSetupFailed(let reason):
            return "Не удалось настроить микрофон: \(reason)"
        case .finalizeFailed(let micURL, let systemURL, let underlying):
            return "Финализация записи не удалась: \(underlying.localizedDescription). Исходники сохранены: \(micURL.path), \(systemURL.path)"
        case .sessionSetupFailed(let reason):
            return "Не удалось подготовить сессию записи: \(reason)"
        }
    }
}
