import AVFoundation

/// Resamples arbitrary-format PCM buffers to a fixed 48 kHz mono Float32
/// target. Both capture pipelines (mic, system tap) funnel through their own
/// instance before hitting `CAFWriter`, so downstream code never has to
/// think about device sample rate or channel count.
final class StreamResampler: @unchecked Sendable {
    static let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    /// Converts `buffer` to the fixed 48 kHz mono format. Rebuilds the
    /// converter whenever the input format changed since the last call — a
    /// Bluetooth device renegotiating mid-session is a real case, and
    /// AVAudioConverter can't be fed a format different from the one it was
    /// created with. Downmix (e.g. stereo -> mono) is handled by the
    /// converter itself.
    func resample(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let formatChanged: Bool
        if let inputFormat {
            formatChanged = inputFormat != buffer.format
        } else {
            formatChanged = true
        }

        if converter == nil || formatChanged {
            guard let newConverter = AVAudioConverter(from: buffer.format, to: Self.targetFormat) else {
                return nil
            }
            converter = newConverter
            inputFormat = buffer.format
        }
        guard let converter else { return nil }

        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 8
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: outputCapacity) else {
            return nil
        }

        // Single-shot input block: hand the converter our one buffer, then
        // report .noDataNow so it stops asking instead of looping forever.
        var fed = false
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, status != .error, outputBuffer.frameLength > 0 else { return nil }
        return outputBuffer
    }
}
