import Foundation
import Testing
@testable import SyncRec

struct SessionLeftoversTests {
    private let fm = FileManager.default
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func session(trackBytes: Int?, ageHours: Double) throws -> URL {
        let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        if let trackBytes {
            try Data(count: trackBytes).write(to: url.appendingPathComponent("mic.caf"))
        }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -ageHours * 3600)], ofItemAtPath: url.path)
        return url
    }

    @Test func recordingSurvivesAnyAge() throws {
        defer { try? fm.removeItem(at: folder) }
        let old = try session(trackBytes: 5_000_000, ageHours: 24 * 90)
        let fresh = try session(trackBytes: 5_000_000, ageHours: 1)

        let result = SessionLeftovers.sweep(folder)
        #expect(result.removed == 0)
        #expect(Set(result.unfinished.map(\.lastPathComponent)) == [old.lastPathComponent, fresh.lastPathComponent])
        #expect(fm.fileExists(atPath: old.appendingPathComponent("mic.caf").path))
    }

    @Test func sessionsWithoutSoundGoAfterADay() throws {
        defer { try? fm.removeItem(at: folder) }
        let empty = try session(trackBytes: nil, ageHours: 25)
        let headerOnly = try session(trackBytes: 4096, ageHours: 25)
        let justStarted = try session(trackBytes: 4096, ageHours: 0)

        let result = SessionLeftovers.sweep(folder)
        #expect(result.removed == 2)
        #expect(result.unfinished.isEmpty)
        #expect(!fm.fileExists(atPath: empty.path) && !fm.fileExists(atPath: headerOnly.path))
        #expect(fm.fileExists(atPath: justStarted.path), "эту папку мог только что создать другой экземпляр")
    }

    @Test func missingFolderIsNotAnError() {
        let result = SessionLeftovers.sweep(folder)
        #expect(result.removed == 0 && result.unfinished.isEmpty)
    }
}
