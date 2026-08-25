import AVFoundation
import Testing
@testable import SyncRec

/// Резамплер приводит что угодно к 48 кГц моно. Смена входного формата на
/// лету — не экзотика, а обычное дело: AirPods переключаются между A2DP и
/// HFP посреди звонка, и агрегат уезжает с 48 кГц на 24. Именно поэтому
/// микрофонный тап ставится с `format: nil` — движок отдаёт свой текущий
/// формат, а разгребает разницу этот класс.
struct StreamResamplerTests {
    private func buffer(sampleRate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<Int(channels) {
            let data = buffer.floatChannelData![channel]
            for i in 0..<Int(frames) {
                data[i] = sinf(Float(i) * 0.01)
            }
        }
        return buffer
    }

    @Test func convertsToTargetFormat() throws {
        let resampler = StreamResampler()
        let out = try #require(resampler.resample(buffer(sampleRate: 48000, channels: 1, frames: 4800)))
        #expect(out.format.sampleRate == 48000)
        #expect(out.format.channelCount == 1)
        #expect(out.frameLength > 0)
    }

    @Test func upsamplesFrom24k() throws {
        let resampler = StreamResampler()
        let out = try #require(resampler.resample(buffer(sampleRate: 24000, channels: 2, frames: 2400)))
        #expect(out.format.sampleRate == 48000)
        // Вдвое больше кадров, с точностью до хвоста конвертера.
        #expect(out.frameLength >= 4700 && out.frameLength <= 4900)
    }

    /// Тот самый случай, ради которого класс и писался: формат сменился
    /// посреди сессии, конвертер обязан пересобраться, а не отдать nil.
    @Test func survivesFormatChangeMidStream() throws {
        let resampler = StreamResampler()
        _ = try #require(resampler.resample(buffer(sampleRate: 48000, channels: 2, frames: 4800)))
        let afterSwitch = try #require(resampler.resample(buffer(sampleRate: 24000, channels: 1, frames: 2400)))
        #expect(afterSwitch.format.sampleRate == 48000)
        let backAgain = try #require(resampler.resample(buffer(sampleRate: 48000, channels: 2, frames: 4800)))
        #expect(backAgain.format.sampleRate == 48000)
    }

    @Test func downmixesStereoToMono() throws {
        let resampler = StreamResampler()
        let out = try #require(resampler.resample(buffer(sampleRate: 48000, channels: 2, frames: 1024)))
        #expect(out.format.channelCount == 1)
    }
}
