import AVFoundation
import Foundation
import Testing
@testable import SyncRec

struct CAFWriterTests {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
    private let origin: TimeInterval = 100

    private func sound(seconds: Double) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(seconds * 48000)
        let buffer = AVAudioPCMBuffer(pcmFormat: StreamResampler.targetFormat, frameCapacity: frames)!
        buffer.frameLength = frames
        buffer.floatChannelData![0].update(repeating: 0.5, count: Int(frames))
        return buffer
    }

    /// Пишет секундные куски звука с заданных моментов от начала записи.
    private func track(_ starts: [Double], chunk: Double = 1) throws -> [Float] {
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, origin: origin)
        for start in starts {
            writer.write(sound(seconds: chunk), hostTime: AVAudioTime.hostTime(forSeconds: origin + start))
        }
        writer.close()
        return try samples()
    }

    private func samples() throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    /// Bluetooth-микрофон отдаёт первый буфер через секунды после старта.
    @Test func lateStartKeepsItsPlace() throws {
        let track = try track([6.25])
        #expect(track.count == Int(7.25 * 48000))
        #expect(track.firstIndex { $0 != 0 } == Int(6.25 * 48000))
    }

    /// Захват простаивал пять секунд между буферами.
    @Test func downtimeBecomesSilence() throws {
        let track = try track([0, 6])
        #expect(track.count == 7 * 48000)
        #expect(track[0..<48000].allSatisfy { $0 != 0 })
        #expect(track[48000..<(6 * 48000)].allSatisfy { $0 == 0 })
        #expect(track[(6 * 48000)...].allSatisfy { $0 != 0 })
    }

    @Test func timestampJitterAddsNothing() throws {
        #expect(try track([0, 1.05, 1.98, 3]).count == 4 * 48000)
    }

    @Test func timestampFromTheFutureIsNotTrusted() throws {
        defer { try? FileManager.default.removeItem(at: url) }
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let writer = try CAFWriter(url: url, origin: now)
        writer.write(sound(seconds: 1), hostTime: .max)
        writer.close()
        #expect(try samples().count < 3 * 48000)
    }

    /// Каждая потеря меньше порога, но вместе они уводят дорожку на секунды.
    @Test func smallLossesDoNotAccumulate() throws {
        let starts = (0..<100).map { Double($0) * 0.15 }
        let length = Double(try track(starts, chunk: 0.1).count) / 48000
        #expect(abs(length - (starts.last! + 0.1)) < 0.1)
    }

    /// На диске после падения процесса лежит ровно то же, что и до close().
    @Test func trackIsReadableWithoutClosing() throws {
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, origin: origin)
        writer.write(sound(seconds: 1), hostTime: AVAudioTime.hostTime(forSeconds: origin))
        #expect(try samples().count == 48000)
        writer.close()
    }
}
