import AVFoundation
import Foundation
import os
import whisper

/// In-process replacement for the old `mlx_whisper` (via `uvx`) subprocess:
/// wraps whisper.cpp's C API directly (Metal-accelerated on Apple Silicon via
/// `use_gpu`) instead of shelling out to a Python process. No uv/python/ffmpeg
/// on the user's machine at all — the only external assets are the model
/// weights and a VAD model, fetched once by `Transcriber` straight from
/// Hugging Face.
///
/// Ported from Speakeasy's `NativeWhisper` (same whisper.cpp release, same
/// lifecycle shape), adapted for SyncRec's use case: sessions here are whole
/// call recordings (tens of minutes), not five-second utterances, so this
/// adds a `progress_callback` hookup, searches TWO model directories instead
/// of one (see `modelURL`), and always runs with VAD enabled — see
/// `vadModelURL`'s doc for why.
///
/// whisper.cpp's own constraint — never drive one `whisper_context` from two
/// threads at once (see the upstream `examples/whisper.swiftui/whisper.cpp.swift/LibWhisper.swift`
/// reference, which enforces the same rule via a Swift `actor`) — is what
/// `queue` serializes here.
final class NativeWhisper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.nativewhisper")

    // Guarded by `queue` — every read/write happens inside a block dispatched
    // onto it, never directly from `ensureLoaded()`/`transcribe()`'s caller.
    private var context: OpaquePointer?

    /// Set immediately before `whisper_full` and cleared right after (both on
    /// `queue`, so there's no race with the C trampoline below, which only
    /// ever fires synchronously *during* that same call). Not `@MainActor` —
    /// whisper.cpp invokes it from whatever thread `whisper_full` is running
    /// on (i.e. `queue`'s), so callers must hop to MainActor themselves
    /// before touching UI, same as `Transcriber` already does for its other
    /// callbacks.
    private var currentProgressHandler: ((Int) -> Void)?

    /// Флаг отмены для `abort_callback`. Читается из C-колбэка в потоке
    /// `whisper_full`, ставится с любого потока в `cancel()` — отсюда лок,
    /// а не просто Bool.
    private let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    var isCancelled: Bool { cancelFlag.withLock { $0 } }

    /// Просит текущий разбор остановиться. Реально прерывает `whisper_full`
    /// (через `abort_callback`), а не просто помечает намерение.
    func cancel() {
        cancelFlag.withLock { $0 = true }
    }

    /// q5_0 quantization — see the handoff report for the on-device
    /// comparison against the full-precision `ggml-large-v3-turbo.bin` that
    /// picked it (identical choice Speakeasy made on this same Mac, on
    /// different sample recordings): the two produced the same transcript
    /// bar punctuation, with warm-run latency within noise of each other.
    /// Переопределяется `SYNCREC_WHISPER_MODEL` — сравнивать распознаватели
    /// иначе нельзя: имя веса зашито в константу, а пересобирать приложение
    /// ради каждого прогона на одной и той же записи бессмысленно.
    static var modelFileName: String {
        ProcessInfo.processInfo.environment["SYNCREC_WHISPER_MODEL"]
            ?? "ggml-large-v3-turbo-q5_0.bin"
    }

    /// Silero VAD, ~800 KB. Whisper-large-v3-turbo hallucinates fluent,
    /// plausible-looking Russian on silence/near-silence input — confirmed
    /// live on this app's own short smoke-test recordings, both with this
    /// model (q5_0 AND full precision — not a quantization artifact) and,
    /// independently, with the old mlx-whisper path despite its
    /// `hallucination_silence_threshold` already being set. Enabling VAD
    /// made the hallucination disappear entirely (empty output instead of
    /// invented text) at the cost of a small, deterministic transcript
    /// change on a real speech sample (one dropped trailing word, one
    /// homophone-ish substitution) — see the handoff report's measurement
    /// table for both sides of that trade-off. Worth it: an invented
    /// sentence in a meeting transcript is a much worse failure than a
    /// dropped word at a segment boundary.
    static let vadModelFileName = "ggml-silero-v5.1.2.bin"

    /// Candidate paths for a model file, in priority order: SyncRec's own
    /// models directory first, then Speakeasy's — the two apps share the
    /// same weights, and there's no reason to make a user who already set up
    /// Speakeasy download another ~550 MB copy.
    private static func candidatePaths(for fileName: String) -> [URL] {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return [
            appSupport.appendingPathComponent("SyncRec/models/\(fileName)", isDirectory: false),
            appSupport.appendingPathComponent("Speakeasy/models/\(fileName)", isDirectory: false)
        ]
    }

    /// First candidate that actually exists on disk, or nil if neither app
    /// has this file yet.
    private static func resolvedURL(for fileName: String) -> URL? {
        let fm = FileManager.default
        return candidatePaths(for: fileName).first { fm.fileExists(atPath: $0.path) }
    }

    static var modelURL: URL? { resolvedURL(for: modelFileName) }
    static var vadModelURL: URL? { resolvedURL(for: vadModelFileName) }

    /// Where a freshly downloaded model lands — always SyncRec's own
    /// directory (candidate (a)), never Speakeasy's.
    static var modelDownloadDestination: URL { candidatePaths(for: modelFileName)[0] }
    static var vadModelDownloadDestination: URL { candidatePaths(for: vadModelFileName)[0] }

    static var isModelInstalled: Bool { modelURL != nil }
    static var isVadModelInstalled: Bool { vadModelURL != nil }

    enum TranscriptionError: Error, LocalizedError {
        case modelNotInstalled
        case vadModelNotInstalled
        case modelLoadFailed
        case audioConversionFailed(status: Int32)
        case bufferAllocationFailed
        case noAudioChannels
        case whisperFullFailed(status: Int32)

        var errorDescription: String? {
            switch self {
            case .modelNotInstalled: return "модель распознавания не установлена"
            case .vadModelNotInstalled: return "VAD-модель не установлена"
            case .modelLoadFailed: return "не удалось загрузить модель распознавания"
            case .audioConversionFailed(let status): return "afconvert не смог подготовить аудио (код \(status))"
            case .bufferAllocationFailed: return "не удалось выделить буфер для аудио"
            case .noAudioChannels: return "аудио без каналов"
            case .whisperFullFailed(let status): return "whisper_full завершился с ошибкой (код \(status))"
            }
        }
    }

    deinit {
        // Deliberately NOT `queue.sync` here, even though every other access
        // goes through the queue: `transcribe`'s block holds a strong `self`
        // for its whole duration, so reaching deinit already proves no block
        // is in flight — and if the last reference happens to be released by
        // that block itself, deinit runs *on* `queue` and a sync onto it
        // would deadlock instantly.
        if let context {
            whisper_free(context)
        }
    }

    // MARK: - Lifecycle

    /// Loads the model into memory if it isn't already — safe to call more
    /// than once; a live context is a no-op. Blocking (mmaps and validates
    /// the weights file), so like every other call it runs on `queue`, not
    /// the caller's thread directly.
    func ensureLoaded() throws {
        try queue.sync { try loadLocked() }
    }

    /// Upstream ggml-metal bug (ggml-org/whisper.cpp#3870, ggml-org/llama.cpp#22593/#26857):
    /// a buffer's residency set never gets removed from its device's registry
    /// when the buffer is freed, so the global Metal device teardown at
    /// process exit SIGABRTs a few seconds after quit once any model has
    /// been loaded. `GGML_METAL_NO_RESIDENCY=1` sidesteps it with no measured
    /// cost to transcription latency (confirmed on Speakeasy, same Mac, same
    /// whisper.cpp release). Has to land before the *first* `whisper_init_...`
    /// call, and a packaged .app never inherits a shell's exported env, hence
    /// `setenv` here rather than an environment variable someone would have
    /// to export by hand. `static let` gives the once-ever, thread-safe
    /// execution this needs for free.
    private static let disableBuggyMetalResidencySets: Void = {
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
    }()

    /// Must run on `queue`.
    private func loadLocked() throws {
        guard context == nil else { return }
        guard let modelPath = Self.modelURL else {
            throw TranscriptionError.modelNotInstalled
        }
        _ = Self.disableBuggyMetalResidencySets
        var params = whisper_context_default_params()
        params.use_gpu = true
        guard let ctx = whisper_init_from_file_with_params(modelPath.path, params) else {
            throw TranscriptionError.modelLoadFailed
        }
        context = ctx
        Log.file("whisper", "model loaded (\(modelPath.lastPathComponent))")
    }

    // MARK: - Transcription

    /// Transcribes one recording in the given Whisper language code (e.g.
    /// "ru"). `onProgress` (0...100, roughly — whisper.cpp reports whatever
    /// granularity it computes internally) fires zero or more times on
    /// `queue` while `whisper_full` runs; `Transcriber` is responsible for
    /// hopping to MainActor before touching any UI-facing state from it.
    /// Loads the model first if `ensureLoaded()` hasn't been called yet.
    /// Requires the VAD model to already be on disk (`Transcriber` downloads
    /// it alongside the main weights before ever calling this) — see
    /// `vadModelURL`'s doc for why VAD always runs, never conditionally.
    func transcribe(url: URL, language: String, onProgress: ((Int) -> Void)? = nil) async throws -> String {
        guard let vadModelPath = Self.vadModelURL?.path else {
            throw TranscriptionError.vadModelNotInstalled
        }

        // Convert to 16k/mono/16-bit WAV via the system's afconvert first —
        // a clean, deterministic input format `whisper_full` never has to
        // guess at, prepared once here rather than duplicated at every call
        // site. Cheap relative to the transcription itself even for an
        // hour-long recording.
        let wavURL = url.deletingPathExtension().appendingPathExtension("wav")
        try Self.convertToWav16k(input: url, output: wavURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let samples = try Self.readSamples(wavURL)

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: TranscriptionError.modelLoadFailed)
                    return
                }
                do {
                    try self.loadLocked() // no-op if ensureLoaded() already ran
                    let text = try self.transcribeLocked(samples: samples, language: language, vadModelPath: vadModelPath, onProgress: onProgress)
                    continuation.resume(returning: text)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// VAD tuned for meeting audio rather than left at its defaults, which
    /// are built for clipping speech tightly: `speech_pad_ms` of 30 ms cuts
    /// so close to the detected boundary that a quiet final word gets sliced
    /// off entirely (measured — a trailing "Попробуем." disappeared, and a
    /// word right after a pause came back distorted).
    ///
    /// A work call is the opposite trade-off from a voice command: dropping
    /// a word someone actually said is a silent, invisible failure, while a
    /// little extra silence around a segment costs nothing but a few frames
    /// of decoding. Hence generous padding, a lower speech threshold (quiet
    /// or distant speakers on a call still count as speech) and a longer
    /// silence requirement before a segment is declared over, so a natural
    /// mid-sentence pause doesn't split the phrase.
    ///
    /// Each value can be overridden by an environment variable for
    /// measurement runs; the defaults here are the ones that shipped.
    private static func vadParams() -> whisper_vad_params {
        var params = whisper_vad_default_params()
        params.threshold = env("SYNCREC_VAD_THRESHOLD").map(Float.init) ?? 0.35
        params.speech_pad_ms = env("SYNCREC_VAD_PAD_MS").map(Int32.init) ?? 400
        params.min_silence_duration_ms = env("SYNCREC_VAD_MIN_SILENCE_MS").map(Int32.init) ?? 300
        return params
    }

    private static func env(_ name: String) -> Double? {
        guard let raw = ProcessInfo.processInfo.environment[name] else { return nil }
        return Double(raw)
    }

    /// Must run on `queue`. `params.language`/`params.vad_model_path` are raw
    /// `UnsafePointer<CChar>?`s into strings handed to nested `withCString`
    /// calls — the whole `whisper_full` call has to happen inside both
    /// closures so the pointers stay valid for its duration (mirrors the
    /// upstream `LibWhisper.swift` reference).
    private func transcribeLocked(samples: [Float], language: String, vadModelPath: String, onProgress: ((Int) -> Void)?) throws -> String {
        // Флаг отмены живёт до следующего разбора: без сброса первая же
        // отмена глушила бы все последующие транскрипции молча.
        cancelFlag.withLock { $0 = false }
        guard let context else {
            throw TranscriptionError.modelLoadFailed
        }
        currentProgressHandler = onProgress
        defer { currentProgressHandler = nil }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        var outcome: Result<String, Error> = .failure(TranscriptionError.whisperFullFailed(status: -1))

        language.withCString { languagePtr in
            vadModelPath.withCString { vadPathPtr in
                params.language = languagePtr
                params.translate = false
                params.no_timestamps = true
                // Each recording stands alone: no decoder priming from a
                // previous call (the old python worker's
                // `condition_on_previous_text=False`). Matters far more here
                // than for Speakeasy's five-second utterances — an hour-long
                // session runs through many internal decode windows, and
                // without this the tail of one window can prime a
                // hallucinated echo into the next.
                params.no_context = true
                params.print_progress = false
                params.print_realtime = false
                params.print_timestamps = false
                params.print_special = false
                params.n_threads = Int32(min(8, ProcessInfo.processInfo.activeProcessorCount))
                params.progress_callback = Self.progressTrampoline
                params.progress_callback_user_data = Unmanaged.passUnretained(self).toOpaque()
                // Без abort_callback `whisper_full` не прерывается ничем:
                // `cancelAll()` мог только пометить намерение, а разбор
                // часовой записи продолжался до конца.
                params.abort_callback = Self.abortTrampoline
                params.abort_callback_user_data = Unmanaged.passUnretained(self).toOpaque()
                // See `vadModelURL`'s doc — always on, not conditional on
                // anything about this particular recording.
                params.vad = ProcessInfo.processInfo.environment["SYNCREC_VAD"] != "off"
                params.vad_model_path = vadPathPtr
                params.vad_params = Self.vadParams()

                // `samples` can be ~230 MB (an hour at Float32/16kHz) —
                // handed to whisper_full by reference via this pointer,
                // never copied again.
                let status = samples.withUnsafeBufferPointer { buffer in
                    whisper_full(context, params, buffer.baseAddress, Int32(buffer.count))
                }
                guard status == 0 else {
                    outcome = .failure(TranscriptionError.whisperFullFailed(status: status))
                    return
                }
                let segmentCount = whisper_full_n_segments(context)
                Log.file("whisper", "samples=\(samples.count) (\(samples.count / 16000) с), segments=\(segmentCount), vad=\(params.vad)")
                var text = ""
                for i in 0..<segmentCount {
                    text += String(cString: whisper_full_get_segment_text(context, i))
                }
                outcome = .success(text)
            }
        }
        return try outcome.get()
    }

    /// C function pointer — no captures allowed, so `user_data` is the only
    /// way back to `self`. Runs synchronously on whatever thread called
    /// `whisper_full` (i.e. `queue`'s), for as long as that call is in
    /// flight — `currentProgressHandler` is only ever set/read on `queue`
    /// during that window (see `transcribeLocked`), so this is race-free
    /// without extra locking.
    private static let progressTrampoline: whisper_progress_callback = { _, _, progress, userData in
        guard let userData else { return }
        let whisper = Unmanaged<NativeWhisper>.fromOpaque(userData).takeUnretainedValue()
        // Observed >100 in practice (whisper.cpp's internal processed/total
        // ratio can overshoot once VAD has chunked the audio into
        // discontiguous speech segments) — clamp before it ever reaches a caller.
        whisper.currentProgressHandler?(min(100, max(0, Int(progress))))
    }

    /// C-указатель, как и `progressTrampoline`. Возвращает true — «брось всё».
    private static let abortTrampoline: ggml_abort_callback = { userData in
        guard let userData else { return false }
        let whisper = Unmanaged<NativeWhisper>.fromOpaque(userData).takeUnretainedValue()
        return whisper.isCancelled
    }

    // MARK: - Audio prep

    /// caf/m4a -> 16 kHz mono 16-bit WAV via the system's afconvert (present
    /// on every macOS install, no ffmpeg needed). Streams internally, so this
    /// scales to a call recording of any length, not just short utterances.
    private static func convertToWav16k(input: URL, output: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", input.path, output.path]

        // stderr в /dev/null, а не в Pipe. Раньше здесь висел `Pipe()`,
        // который никто не читал, а следом шёл блокирующий `waitUntilExit()`:
        // стоило afconvert написать больше буфера пайпа (64 КиБ), и он вставал
        // на write, а приложение — на wait, навсегда. Диагностику даёт код
        // возврата, ради него держать пайп незачем.
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        try process.run()

        // Таймаут: конвертация часовой записи занимает секунды, всё что
        // дольше пары минут — застрявший процесс, а не медленный диск.
        let deadline = Date().addingTimeInterval(convertTimeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            Log.file("whisper", "afconvert не уложился в \(Int(convertTimeout)) с — прерван")
            throw TranscriptionError.audioConversionFailed(status: -1)
        }

        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: output.path) else {
            throw TranscriptionError.audioConversionFailed(status: process.terminationStatus)
        }
    }

    /// Две минуты с запасом: 46-минутная запись конвертируется за единицы
    /// секунд (замер на живых файлах).
    private static let convertTimeout: TimeInterval = 120

    /// Reads a 16 kHz mono WAV into Float32 samples in [-1, 1] via
    /// `AVAudioFile` — its `processingFormat` is always Float32
    /// non-interleaved regardless of the file's on-disk sample format, so
    /// this needs no manual Int16 -> Float scaling, just a straight read.
    /// One unavoidable copy out of the AVFoundation buffer into the `Array`
    /// whisper_full needs — everything downstream of this (`transcribeLocked`)
    /// passes it by pointer, never copies it again.
    private static func readSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TranscriptionError.bufferAllocationFailed
        }
        try file.read(into: buffer)
        guard let channelData = buffer.floatChannelData else {
            throw TranscriptionError.noAudioChannels
        }
        return Array(UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength)))
    }
}
