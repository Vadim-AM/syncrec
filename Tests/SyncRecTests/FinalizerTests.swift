import AVFoundation
import Foundation
import Testing
@testable import SyncRec

/// Сведение двух временных дорожек в итоговый файл, на синтетическом звуке.
struct FinalizerTests {
    private let folder: URL
    /// Отдельно от результата: после сведения `Finalizer` удаляет папку сессии целиком.
    private let session: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        session = folder.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
    }

    private func track(_ name: String, from start: Double, seconds: Double) throws -> URL {
        let url = session.appendingPathComponent(name)
        let writer = try CAFWriter(url: url, origin: 0)
        defer { writer.close() }
        guard seconds > 0 else { return url }
        let buffer = AVAudioPCMBuffer(pcmFormat: StreamResampler.targetFormat, frameCapacity: AVAudioFrameCount(seconds * 48000))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = 0.5 * sinf(Float(i) * 0.06)
        }
        writer.write(buffer, hostTime: AVAudioTime.hostTime(forSeconds: start))
        return url
    }

    /// Отрезок в секундах, на котором в канале есть звук.
    private func sound(in url: URL, channel: Int) throws -> ClosedRange<Double>? {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: Int(buffer.frameLength))
        guard let first = samples.firstIndex(where: { abs($0) > 0.1 }), let last = samples.lastIndex(where: { abs($0) > 0.1 }) else { return nil }
        return Double(first) / 48000...Double(last) / 48000
    }

    private func finalize(mic: URL, system: URL, mode: OutputMode) async throws -> FinalizeResult {
        try await Finalizer.finalize(FinalizeInput(micURL: mic, systemURL: system, mode: mode, destinationFolder: folder, baseName: "out"))
    }

    /// Дорожки разной длины: короткая дополняется тишиной, ничего не съезжает.
    @Test func stereoKeepsBothTracksInPlace() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await finalize(
            mic: try track("mic.caf", from: 6.25, seconds: 2),
            system: try track("system.caf", from: 0, seconds: 12),
            mode: .stereo
        )
        #expect(abs(result.duration - 12) < 0.01)
        let mic = try #require(try sound(in: result.outputURLs[0], channel: 0))
        let system = try #require(try sound(in: result.outputURLs[0], channel: 1))
        #expect(abs(mic.lowerBound - 6.25) < 0.02 && abs(mic.upperBound - 8.25) < 0.02)
        #expect(system.lowerBound < 0.02 && abs(system.upperBound - 12) < 0.02)
    }

    /// Системный канал мог не подняться совсем: файл есть, звука в нём нет.
    @Test(arguments: OutputMode.allCases)
    func emptySystemTrackDoesNotLoseTheMic(mode: OutputMode) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await finalize(
            mic: try track("mic.caf", from: 0, seconds: 2),
            system: try track("system.caf", from: 0, seconds: 0),
            mode: mode
        )
        #expect(abs(result.duration - 2) < 0.01)
        #expect(try sound(in: result.outputURLs[0], channel: 0) != nil)
        #expect(!FileManager.default.fileExists(atPath: session.path), "исходники убраны после удачного сведения")
    }
}
