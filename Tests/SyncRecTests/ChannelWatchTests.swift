import Foundation
import Testing
@testable import SyncRec

struct ChannelWatchTests {
    /// Моменты, в которые сторож потребовал пересборку.
    private func rebuilds(_ watch: inout ChannelWatch, _ ticks: [(now: Double, silentFor: Double?)]) -> [Double] {
        ticks.filter { watch.shouldRebuild(silentFor: $0.silentFor, now: $0.now) }.map(\.now)
    }

    @Test func liveOrNotYetStartedChannelIsLeftAlone() {
        var watch = ChannelWatch()
        #expect(rebuilds(&watch, [(0, nil), (1, 0.1), (2, 5)]).isEmpty)
    }

    @Test func deadChannelGetsThreeSpacedAttempts() {
        var watch = ChannelWatch()
        #expect(rebuilds(&watch, (0..<200).map { (Double($0), Double($0)) }) == [6, 21, 36])
        #expect(watch.attempts == 3)
    }

    @Test func alertsOncePerOutage() {
        var watch = ChannelWatch()
        _ = rebuilds(&watch, [(100, 6)])
        var alerts = [6.0, 15, 16, 40].map { watch.shouldAlert(silentFor: $0) }
        #expect(alerts == [false, false, true, false], "первая пересборка ещё может помочь")

        _ = rebuilds(&watch, [(200, 0.1), (300, 6)])
        alerts = [6.0, 16].map { watch.shouldAlert(silentFor: $0) }
        #expect(alerts == [false, true], "новый обрыв после выздоровления — новое уведомление")
    }

    @Test func attemptsResetOnlyAfterLastingRecovery() {
        var watch = ChannelWatch()
        #expect(rebuilds(&watch, [(100, 6), (110, 0.1)]) == [100])
        #expect(watch.attempts == 1, "короткий проблеск звука ещё не выздоровление")
        #expect(rebuilds(&watch, [(131, 0.1)]).isEmpty)
        #expect(watch.attempts == 0)
        #expect(rebuilds(&watch, [(200, 6)]) == [200])
    }
}
