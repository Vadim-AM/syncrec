#!/usr/bin/env swift
import AVFoundation
import Foundation

// Standalone QA helper (run as `swift Scripts/levelcheck.swift <file> [--threshold X] [--channel N]`):
// reads an audio file in 4096-frame chunks and reports per-channel peak/RMS.
// Exits 1 if any checked channel's peak is below --threshold. Without
// --channel every channel is checked; with it, only that one.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else {
    fail("usage: swift levelcheck.swift <file> [--threshold X] [--channel N]")
}

let filePath = arguments.removeFirst()
var threshold: Float = 0.0001
var onlyChannel: Int?

var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--threshold":
        index += 1
        guard index < arguments.count, let value = Float(arguments[index]) else {
            fail("--threshold requires a numeric value")
        }
        threshold = value
    case "--channel":
        index += 1
        guard index < arguments.count, let value = Int(arguments[index]) else {
            fail("--channel requires an integer value")
        }
        onlyChannel = value
    default:
        fail("unknown argument: \(arguments[index])")
    }
    index += 1
}

let fileURL = URL(fileURLWithPath: filePath)
let audioFile: AVAudioFile
do {
    audioFile = try AVAudioFile(forReading: fileURL)
} catch {
    fail("cannot open \(filePath): \(error)")
}

let format = audioFile.processingFormat
let channelCount = Int(format.channelCount)
let channelsToCheck = onlyChannel.map { [$0] } ?? Array(0..<channelCount)

for channel in channelsToCheck {
    guard channel >= 0 && channel < channelCount else {
        fail("channel \(channel) out of range (file has \(channelCount))")
    }
}

var peaks = [Float](repeating: 0, count: channelCount)
var sumSquares = [Double](repeating: 0, count: channelCount)
var totalFrames = 0

let chunkSize: AVAudioFrameCount = 4096
guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize) else {
    fail("failed to allocate read buffer")
}

while true {
    if audioFile.framePosition >= audioFile.length { break }
    do {
        try audioFile.read(into: buffer, frameCount: chunkSize)
    } catch {
        // Compressed files can throw at EOF instead of returning 0 frames —
        // treat any read error past the first frame as end-of-file.
        if totalFrames > 0 { break }
        fail("read error: \(error)")
    }
    let frames = Int(buffer.frameLength)
    if frames == 0 { break }
    guard let channelData = buffer.floatChannelData else { break }

    for ch in 0..<channelCount {
        let data = channelData[ch]
        for i in 0..<frames {
            let sample = data[i]
            peaks[ch] = max(peaks[ch], abs(sample))
            sumSquares[ch] += Double(sample * sample)
        }
    }
    totalFrames += frames
}

print("file: \(filePath)")
print("channels: \(channelCount), frames: \(totalFrames), duration: \(String(format: "%.2f", Double(totalFrames) / format.sampleRate))s")

var hardFail = false
for ch in 0..<channelCount {
    let rms = totalFrames > 0 ? sqrt(sumSquares[ch] / Double(totalFrames)) : 0
    let checked = channelsToCheck.contains(ch)
    let status = peaks[ch] < threshold ? "SILENT" : "ok"
    print("  channel \(ch): peak=\(String(format: "%.6f", peaks[ch])) rms=\(String(format: "%.6f", rms)) \(checked ? "[checked] " : "")\(status)")
    if checked && peaks[ch] < threshold {
        hardFail = true
    }
}

exit(hardFail ? 1 : 0)
