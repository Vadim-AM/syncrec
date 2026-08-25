import AVFoundation

enum OutputMode: String, CaseIterable, Codable {
    case stereo
    case monoMix
    case split
}

struct FinalizeInput {
    let micURL: URL
    let micFirstBufferAt: Date
    let systemURL: URL
    let systemFirstBufferAt: Date
    let mode: OutputMode
    let destinationFolder: URL
    let baseName: String
}

struct FinalizeResult {
    let outputURLs: [URL]
    let duration: TimeInterval
    let fileSizeBytes: Int64
}

enum FinalizerError: Error, LocalizedError {
    case bufferAllocationFailed
    case formatCreationFailed

    var errorDescription: String? {
        switch self {
        case .bufferAllocationFailed: return "Не удалось выделить буфер для финализации"
        case .formatCreationFailed: return "Не удалось создать формат вывода"
        }
    }
}

/// Combines the two temporary `.caf` tracks (mic, system) into the final
/// `.m4a` per the selected output mode. Streams in fixed-size chunks — never
/// loads either source file whole — so session length doesn't matter.
enum Finalizer {
    private static let logger = Log.logger("Finalizer")
    private static let sampleRate: Double = 48000
    private static let chunkFrames: AVAudioFrameCount = 480_000 // 10s @ 48kHz
    private static let maxOffsetSeconds: Double = 3.0

    static func finalize(_ input: FinalizeInput) async throws -> FinalizeResult {
        do {
            let result = try await performFinalize(input)
            cleanupSessionFiles(input)
            return result
        } catch {
            // Any failure here must leave the .caf sources untouched — they're
            // the user's only copy of the recording at this point.
            throw RecordingError.finalizeFailed(micURL: input.micURL, systemURL: input.systemURL, underlying: error)
        }
    }

    private static func performFinalize(_ input: FinalizeInput) async throws -> FinalizeResult {
        let micFile = try AVAudioFile(forReading: input.micURL)
        let systemFile = try AVAudioFile(forReading: input.systemURL)

        let rawOffset = input.micFirstBufferAt.timeIntervalSince(input.systemFirstBufferAt)
        let clampedOffset = max(-maxOffsetSeconds, min(maxOffsetSeconds, rawOffset))
        if abs(rawOffset - clampedOffset) > 0.0005 {
            logger.warning("Track offset \(rawOffset)s exceeds ±\(maxOffsetSeconds)s, clamped to \(clampedOffset)s")
        }

        // Positive offset: mic's first real buffer landed later than
        // system's -> mic needs leading silence to line back up. Negative:
        // system needs it instead.
        var micLeadFrames: AVAudioFramePosition = 0
        var systemLeadFrames: AVAudioFramePosition = 0
        if clampedOffset > 0 {
            micLeadFrames = AVAudioFramePosition(clampedOffset * sampleRate)
        } else if clampedOffset < 0 {
            systemLeadFrames = AVAudioFramePosition(-clampedOffset * sampleRate)
        }

        let micReader = OffsetPaddedReader(file: micFile, leadingSilenceFrames: micLeadFrames)
        let systemReader = OffsetPaddedReader(file: systemFile, leadingSilenceFrames: systemLeadFrames)

        // The shorter (post-offset) stream is padded with silence up to the
        // longer one's length so its tail never gets cut.
        let micTotalFrames = micLeadFrames + micFile.length
        let systemTotalFrames = systemLeadFrames + systemFile.length
        let totalFrames = max(micTotalFrames, systemTotalFrames)

        switch input.mode {
        case .stereo:
            return try await writeStereo(mic: micReader, system: systemReader, totalFrames: totalFrames, input: input)
        case .monoMix:
            return try await writeMonoMix(mic: micReader, system: systemReader, totalFrames: totalFrames, input: input)
        case .split:
            return try await writeSplit(mic: micReader, system: systemReader, totalFrames: totalFrames, input: input)
        }
    }

    // MARK: - Output modes

    private static func writeStereo(mic: OffsetPaddedReader, system: OffsetPaddedReader, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
        guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw FinalizerError.formatCreationFailed
        }
        let outputURL = input.destinationFolder.appendingPathComponent("\(input.baseName).m4a")
        let outFile = try makeOutputFile(url: outputURL, channels: 2)

        var framesWritten: AVAudioFramePosition = 0
        while framesWritten < totalFrames {
            await Task.yield()
            let thisChunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), totalFrames - framesWritten))
            let micBuf = try mic.readChunk(count: thisChunk)
            let sysBuf = try system.readChunk(count: thisChunk)

            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: thisChunk) else {
                throw FinalizerError.bufferAllocationFailed
            }
            outBuf.frameLength = thisChunk
            // Раньше это был `if let`: не получив хоть один из указателей, код
            // всё равно писал буфер в файл — с выставленной длиной и
            // неинициализированной памятью, то есть шумом вместо звука.
            guard let outData = outBuf.floatChannelData,
                  let micData = micBuf.floatChannelData,
                  let sysData = sysBuf.floatChannelData else {
                throw FinalizerError.bufferAllocationFailed
            }
            outData[0].update(from: micData[0], count: Int(thisChunk))
            outData[1].update(from: sysData[0], count: Int(thisChunk))
            try outFile.write(from: outBuf)
            framesWritten += AVAudioFramePosition(thisChunk)
        }

        return FinalizeResult(outputURLs: [outputURL], duration: Double(totalFrames) / sampleRate, fileSizeBytes: fileSize(outputURL))
    }

    private static func writeMonoMix(mic: OffsetPaddedReader, system: OffsetPaddedReader, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
        guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw FinalizerError.formatCreationFailed
        }
        let outputURL = input.destinationFolder.appendingPathComponent("\(input.baseName).m4a")
        let outFile = try makeOutputFile(url: outputURL, channels: 1)

        var framesWritten: AVAudioFramePosition = 0
        while framesWritten < totalFrames {
            await Task.yield()
            let thisChunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), totalFrames - framesWritten))
            let micBuf = try mic.readChunk(count: thisChunk)
            let sysBuf = try system.readChunk(count: thisChunk)

            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: thisChunk) else {
                throw FinalizerError.bufferAllocationFailed
            }
            outBuf.frameLength = thisChunk
            if let outData = outBuf.floatChannelData?[0], let micData = micBuf.floatChannelData?[0], let sysData = sysBuf.floatChannelData?[0] {
                for i in 0..<Int(thisChunk) {
                    outData[i] = (micData[i] + sysData[i]) * 0.5
                }
            }
            try outFile.write(from: outBuf)
            framesWritten += AVAudioFramePosition(thisChunk)
        }

        return FinalizeResult(outputURLs: [outputURL], duration: Double(totalFrames) / sampleRate, fileSizeBytes: fileSize(outputURL))
    }

    private static func writeSplit(mic: OffsetPaddedReader, system: OffsetPaddedReader, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
        let micURL = input.destinationFolder.appendingPathComponent("\(input.baseName)_mic.m4a")
        let systemURL = input.destinationFolder.appendingPathComponent("\(input.baseName)_system.m4a")
        // Re-encoded deliberately (source .caf is decoded to float32 on read)
        // rather than a byte-level passthrough copy.
        let micFile = try makeOutputFile(url: micURL, channels: 1)
        let systemFile = try makeOutputFile(url: systemURL, channels: 1)

        var framesWritten: AVAudioFramePosition = 0
        while framesWritten < totalFrames {
            await Task.yield()
            let thisChunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), totalFrames - framesWritten))
            let micBuf = try mic.readChunk(count: thisChunk)
            let sysBuf = try system.readChunk(count: thisChunk)
            try micFile.write(from: micBuf)
            try systemFile.write(from: sysBuf)
            framesWritten += AVAudioFramePosition(thisChunk)
        }

        return FinalizeResult(
            outputURLs: [micURL, systemURL],
            duration: Double(totalFrames) / sampleRate,
            fileSizeBytes: fileSize(micURL) + fileSize(systemURL)
        )
    }

    // MARK: - Helpers

    private static func makeOutputFile(url: URL, channels: AVAudioChannelCount) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels
        ]
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? Int64) ?? 0
    }

    private static func cleanupSessionFiles(_ input: FinalizeInput) {
        let fm = FileManager.default
        try? fm.removeItem(at: input.micURL)
        try? fm.removeItem(at: input.systemURL)
        // Both temp .caf files share a session folder (<tmp>/<UUID>/) — remove it too.
        let sessionFolder = input.micURL.deletingLastPathComponent()
        try? fm.removeItem(at: sessionFolder)
    }
}

/// Wraps an AVAudioFile for chunked reading, transparently prepending
/// `leadingSilenceFrames` of silence (to align tracks whose first real
/// buffer arrived at different wall-clock times) and padding with silence
/// once the underlying file runs out, so a shorter track never truncates the
/// combined output — the caller drives the exact total length instead.
private final class OffsetPaddedReader {
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private var remainingLeadSilence: AVAudioFramePosition
    private var isExhausted = false

    init(file: AVAudioFile, leadingSilenceFrames: AVAudioFramePosition) {
        self.file = file
        self.format = file.processingFormat
        self.remainingLeadSilence = leadingSilenceFrames
        // An empty track (e.g. the system tap never came up — TCC denied) is
        // legitimate: reading from a zero-length AAC CAF throws instead of
        // returning 0 frames, so never even try.
        self.isExhausted = file.length == 0
    }

    /// Returns exactly `count` mono frames: silence, then real audio, then
    /// silence again once the file is exhausted.
    func readChunk(count: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw FinalizerError.bufferAllocationFailed
        }
        out.frameLength = count
        if let data = out.floatChannelData {
            for ch in 0..<Int(format.channelCount) {
                memset(data[ch], 0, Int(count) * MemoryLayout<Float>.size)
            }
        }

        var written: AVAudioFrameCount = 0

        if remainingLeadSilence > 0 {
            let silenceNow = min(AVAudioFrameCount(remainingLeadSilence), count)
            remainingLeadSilence -= AVAudioFramePosition(silenceNow)
            written += silenceNow
        }

        if written < count && !isExhausted {
            let remaining = file.length - file.framePosition
            let toRead = min(count - written, AVAudioFrameCount(max(0, remaining)))
            if toRead == 0 {
                isExhausted = true
            } else {
                guard let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else {
                    throw FinalizerError.bufferAllocationFailed
                }
                do {
                    try file.read(into: readBuffer, frameCount: toRead)
                } catch {
                    // Compressed sources can throw at/near EOF instead of
                    // returning short — degrade this track to silence rather
                    // than failing the whole finalize pass (the other track
                    // may be the user's only copy of the meeting).
                    isExhausted = true
                }
                let gotFrames = readBuffer.frameLength
                if !isExhausted, gotFrames > 0, let srcData = readBuffer.floatChannelData, let dstData = out.floatChannelData {
                    for ch in 0..<Int(format.channelCount) {
                        (dstData[ch] + Int(written)).update(from: srcData[ch], count: Int(gotFrames))
                    }
                    written += gotFrames
                }
                if gotFrames < toRead {
                    isExhausted = true
                }
            }
        }
        // [written, count) stays zeroed — EOF padding or nothing more needed.

        return out
    }
}
