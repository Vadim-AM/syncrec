import AVFoundation

enum OutputMode: String, CaseIterable, Codable {
    case stereo
    case monoMix
    case split
}

struct FinalizeInput {
    let micURL: URL
    let systemURL: URL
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
    private static let sampleRate: Double = 48000
    private static let chunkFrames: AVAudioFrameCount = 480_000 // 10s @ 48kHz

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

        // Выравнивать нечего: обе дорожки начинаются с одного момента, это
        // обеспечивает `CAFWriter`. Короткая дополняется тишиной до длинной.
        let totalFrames = max(micFile.length, systemFile.length)

        switch input.mode {
        case .stereo:
            return try await writeStereo(mic: micFile, system: systemFile, totalFrames: totalFrames, input: input)
        case .monoMix:
            return try await writeMonoMix(mic: micFile, system: systemFile, totalFrames: totalFrames, input: input)
        case .split:
            return try await writeSplit(mic: micFile, system: systemFile, totalFrames: totalFrames, input: input)
        }
    }

    // MARK: - Output modes

    private static func writeStereo(mic: AVAudioFile, system: AVAudioFile, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
        guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw FinalizerError.formatCreationFailed
        }
        let outputURL = input.destinationFolder.appendingPathComponent("\(input.baseName).m4a")
        let outFile = try makeOutputFile(url: outputURL, channels: 2)

        var framesWritten: AVAudioFramePosition = 0
        while framesWritten < totalFrames {
            await Task.yield()
            let thisChunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), totalFrames - framesWritten))
            let micBuf = try readPadded(mic, count: thisChunk)
            let sysBuf = try readPadded(system, count: thisChunk)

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

    private static func writeMonoMix(mic: AVAudioFile, system: AVAudioFile, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
        guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw FinalizerError.formatCreationFailed
        }
        let outputURL = input.destinationFolder.appendingPathComponent("\(input.baseName).m4a")
        let outFile = try makeOutputFile(url: outputURL, channels: 1)

        var framesWritten: AVAudioFramePosition = 0
        while framesWritten < totalFrames {
            await Task.yield()
            let thisChunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), totalFrames - framesWritten))
            let micBuf = try readPadded(mic, count: thisChunk)
            let sysBuf = try readPadded(system, count: thisChunk)

            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: thisChunk) else {
                throw FinalizerError.bufferAllocationFailed
            }
            outBuf.frameLength = thisChunk
            guard let outData = outBuf.floatChannelData?[0],
                  let micData = micBuf.floatChannelData?[0],
                  let sysData = sysBuf.floatChannelData?[0] else {
                throw FinalizerError.bufferAllocationFailed
            }
            for i in 0..<Int(thisChunk) {
                outData[i] = (micData[i] + sysData[i]) * 0.5
            }
            try outFile.write(from: outBuf)
            framesWritten += AVAudioFramePosition(thisChunk)
        }

        return FinalizeResult(outputURLs: [outputURL], duration: Double(totalFrames) / sampleRate, fileSizeBytes: fileSize(outputURL))
    }

    private static func writeSplit(mic: AVAudioFile, system: AVAudioFile, totalFrames: AVAudioFramePosition, input: FinalizeInput) async throws -> FinalizeResult {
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
            let micBuf = try readPadded(mic, count: thisChunk)
            let sysBuf = try readPadded(system, count: thisChunk)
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

    /// Ровно `count` кадров дорожки; чего в файле нет, то тишина.
    private static func readPadded(_ file: AVAudioFile, count: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
              let data = buffer.floatChannelData else {
            throw FinalizerError.bufferAllocationFailed
        }
        do {
            try file.read(into: buffer, frameCount: count)
        } catch {
            // Дорожка кончилась или не читается. Вторая может быть единственной
            // копией разговора, поэтому сведение не прерываем.
            buffer.frameLength = 0
        }
        let read = Int(buffer.frameLength)
        buffer.frameLength = count
        data[0].advanced(by: read).update(repeating: 0, count: Int(count) - read)
        return buffer
    }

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
