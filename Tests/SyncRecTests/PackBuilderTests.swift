import Foundation
import Testing
@testable import SyncRec

struct PackBuilderTests {
    @Test func lastMatchingLineWins() {
        let output = "NOTE: /tmp/эхо модели.md\nболтовня\nNOTE: /tmp/итог.md\n"
        #expect(PackBuilder.extractPath(prefix: "NOTE: ", from: output) == "/tmp/итог.md")
        #expect(PackBuilder.extractPath(prefix: "HTML: ", from: output) == nil)
    }

    @Test func failureReasonPrefersTheScriptsOwnError() {
        let stderr = "error: это написала модель\nеё ответ\nerror: модель не создала: HTML\n"
        #expect(PackBuilder.failureReason(stderr) == "модель не создала: HTML")
        #expect(PackBuilder.failureReason("Traceback…\nKeyError\n") == "Traceback…\nKeyError")
        #expect(PackBuilder.failureReason("\n") == nil)
    }

    /// Скрипт печатает пути последним делом и сразу выходит. Потомок, который
    /// остался жить с открытым выводом, сборку держать не должен.
    @Test func readsOutputOfAScriptThatExitsImmediately() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("stub.sh")
        try "sleep 30 & echo \"NOTE: /tmp/$1.md\" | sed 's#/tmp//.*/#/tmp/#'".write(to: script, atomically: true, encoding: .utf8)
        setenv("SYNCPACK_SCRIPT", script.path, 1)
        defer { unsetenv("SYNCPACK_SCRIPT") }

        let builder = PackBuilder()
        let started = Date()
        for run in 0..<200 {
            let note: URL? = await withCheckedContinuation { continuation in
                builder.onFinished = { _, note, _ in continuation.resume(returning: note) }
                builder.onFailed = { _, _ in continuation.resume(returning: nil) }
                builder.build(transcriptURL: folder.appendingPathComponent("\(run)"), artifacts: "note")
            }
            try #require(note?.lastPathComponent == "\(run).md", "прогон \(run)")
        }
        #expect(Date().timeIntervalSince(started) < 25)
    }
}

struct TranscriberTests {
    @Test func tamperedWeightsAreRejected() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("не веса".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(throws: Transcriber.DownloadError.self) { try Transcriber.verify(file, as: NativeWhisper.vadModelFileName) }
        #expect(throws: Never.self) { try Transcriber.verify(file, as: "модель-для-сравнения.bin") }
    }

    @Test func splitTracksAreLabelled() {
        #expect(Transcriber.meetingText(["привет", "и тебе"]) == "Микрофон:\nпривет\n\nСобеседники:\nи тебе")
        #expect(Transcriber.meetingText(["привет", nil]) == "Микрофон:\nпривет\n\nСобеседники:\n(дорожка не распознана)")
        #expect(Transcriber.meetingText(["общий текст"]) == "общий текст")
    }
}
