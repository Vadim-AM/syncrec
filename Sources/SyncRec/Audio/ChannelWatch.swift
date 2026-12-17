import Foundation
import os

/// Когда захват последний раз отдал буфер. Пишет аудио-поток, читает главный.
///
/// Время — без учёта сна машины: проснувшийся мак не должен выглядеть обрывом.
final class BufferClock: Sendable {
    private let last = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

    func tick() { last.withLock { $0 = ProcessInfo.processInfo.systemUptime } }
    func reset() { last.withLock { $0 = nil } }

    /// nil — буферов ещё не было.
    var secondsSinceLast: TimeInterval? {
        last.withLock { $0.map { ProcessInfo.processInfo.systemUptime - $0 } }
    }
}

/// Решает, когда пересобрать канал, который перестал отдавать буферы.
///
/// Живой захват шлёт их непрерывно, даже в полной тишине, а об отключении или
/// смене частоты устройства система сообщает не всегда.
struct ChannelWatch {
    /// Неудачные пересборки подряд.
    private(set) var attempts = 0
    private var lastRebuildAt: TimeInterval?
    private var alerted = false

    private static let deadAfter: TimeInterval = 5
    private static let maxAttempts = 3
    /// Захват поднимается не мгновенно: попытки подряд проверяли бы таймер, а не канал.
    private static let pause: TimeInterval = 15

    mutating func shouldRebuild(silentFor: TimeInterval?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let sinceRebuild = lastRebuildAt.map { now - $0 } ?? .infinity
        guard let silentFor, silentFor > Self.deadAfter else {
            if sinceRebuild > 2 * Self.pause { self = ChannelWatch() }
            return false
        }
        guard attempts < Self.maxAttempts, sinceRebuild >= Self.pause else { return false }
        attempts += 1
        lastRebuildAt = now
        return true
    }

    /// Канал молчит дольше, чем длится попытка: пересборка не помогла.
    mutating func shouldAlert(silentFor: TimeInterval) -> Bool {
        silentFor > Self.pause && alertOnce()
    }

    /// true один раз на обрыв: повторять человеку то же самое незачем.
    mutating func alertOnce() -> Bool {
        defer { alerted = true }
        return !alerted
    }
}
