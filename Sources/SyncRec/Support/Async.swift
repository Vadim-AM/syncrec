import Foundation

/// Thread-safe once-guard: several racing async paths, only the first wins.
final class OnceGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fireOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

enum AsyncTimeoutError: Error, LocalizedError {
    case timedOut(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "Операция не завершилась за \(Int(seconds)) с"
        }
    }
}

/// Bridges a callback-style operation into async/await with a hard timeout.
/// `operation` receives a completion to call exactly once; if the timeout
/// fires first, `onTimeout` runs (cleanup for the abandoned operation) and
/// the result is `.failure(AsyncTimeoutError)`. A late completion from the
/// abandoned operation is ignored. This exists because several Core Audio
/// calls can block forever (e.g. a HAL start without a TCC grant) — no
/// caller, least of all the main actor, may ever wait on them unboundedly.
func withCompletionTimeout(
    seconds: TimeInterval,
    onTimeout: @escaping @Sendable () -> Void,
    operation: (@escaping @Sendable (Result<Void, Error>) -> Void) -> Void
) async -> Result<Void, Error> {
    await withCheckedContinuation { continuation in
        let once = OnceGuard()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            if once.fireOnce() {
                onTimeout()
                continuation.resume(returning: .failure(AsyncTimeoutError.timedOut(seconds)))
            }
        }
        operation { result in
            if once.fireOnce() {
                continuation.resume(returning: result)
            }
        }
    }
}
