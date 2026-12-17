import CryptoKit
import Foundation

/// Runs native whisper.cpp transcription (`NativeWhisper`) on finished
/// recordings, one job at a time. `enqueue` is fire-and-forget from
/// `RecordingController`; progress/results flow back out through the four
/// callbacks below. All callbacks fire off the transcriber's own serial
/// queue — callers hop to MainActor themselves.
final class Transcriber: @unchecked Sendable {
    /// Одна встреча — один текст, сколько бы файлов ни дал режим записи.
    private struct Job {
        let audio: [URL]
        let textURL: URL
        var name: String { textURL.deletingPathExtension().lastPathComponent }
    }

    private let queue = DispatchQueue(label: "com.syncrec.transcriber")
    private var pending: [Job] = []
    private var isBusy = false
    private var lastReportedStatus: String?
    private let nativeWhisper = NativeWhisper()
    private let logger = Log.logger("Transcriber")

    private static let language = "ru"

    /// Строка статуса текущего задания, готовая к показу как есть ("Транскрибирую
    /// <имя>… 42%", "<имя>: скачиваю модель распознавания… 12%"), или nil,
    /// если очередь пуста.
    var onStateChange: ((String?) -> Void)?
    /// (первый аудиофайл, txt) — задание завершилось успехом.
    var onFinished: ((URL, URL) -> Void)?
    /// (аудио, краткая причина) — задание не удалось.
    var onFailed: ((URL, String) -> Void)?
    /// Веса распознавания только что скачались (раньше их не было ни у
    /// SyncRec, ни у Speakeasy) — RecordingController решает, слать ли
    /// уведомление. Не вызывается на "уже установлена" быстром пути.
    var onModelDownloaded: (() -> Void)?

    enum DownloadError: Error, LocalizedError {
        case httpStatus(Int)
        case checksumMismatch(String)
        case moveFailed(underlying: Error)

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code): return "сервер ответил кодом \(code)"
            case .checksumMismatch(let name): return "контрольная сумма \(name) не совпала, файл не установлен"
            case .moveFailed(let error): return "не удалось сохранить файл: \(error.localizedDescription)"
            }
        }
    }

    func enqueue(_ audio: [URL], textURL: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.append(Job(audio: audio, textURL: textURL))
            self.startNextIfIdle()
        }
    }

    /// Drops everything still queued — called on Quit, which must never wait
    /// minutes on a transcription. Теперь прерывает и то, что уже считается:
    /// `abort_callback` у whisper.cpp подключён, и `whisper_full` выходит на
    /// ближайшем окне вместо того, чтобы досчитывать часовую запись в
    /// умирающем процессе.
    func cancelAll() {
        nativeWhisper.cancel()
        queue.async { [weak self] in
            self?.pending.removeAll()
        }
    }

    // MARK: - Queue (state mutated only on `queue`)

    private func startNextIfIdle() {
        guard !isBusy, !pending.isEmpty else { return }
        let job = pending.removeFirst()
        isBusy = true
        reportStatus("Транскрибирую \(job.name)…")
        Task { [weak self] in
            await self?.run(job)
        }
    }

    private func finishJob() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.reportStatus(nil)
            self.startNextIfIdle()
        }
    }

    /// Every `onStateChange` call funnels through here so repeated identical
    /// values (e.g. the same whole percent reported twice by whisper.cpp's
    /// progress callback) don't churn the UI — matters more here than it did
    /// for the old subprocess (whose stderr-scraped progress was already
    /// coarse) now that a hour-long recording can drive dozens of callback
    /// invocations. Must run on `queue`.
    private func reportStatus(_ status: String?) {
        guard status != lastReportedStatus else { return }
        lastReportedStatus = status
        onStateChange?(status)
    }

    // MARK: - One job

    private func run(_ job: Job) async {
        let url = job.audio[0]
        let name = job.name
        let startedAt = Date()
        Log.file("transcribe", "start: \(url.lastPathComponent)")

        do {
            try await ensureModelInstalled(reportingAs: name)
        } catch {
            logger.error("Model download failed for \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            Log.file("transcribe", "model download FAILED: \(error.localizedDescription)")
            onFailed?(url, "модель распознавания: \(error.localizedDescription)")
            finishJob()
            return
        }

        do {
            var parts: [String?] = []
            for file in job.audio {
                do {
                    parts.append(try await nativeWhisper.transcribe(url: file, language: Self.language) { [weak self] percent in
                        self?.queue.async { self?.reportStatus("Транскрибирую \(name)… \(percent)%") }
                    })
                } catch {
                    // Сбой одной дорожки не должен стоить встрече всего текста.
                    let isLastHope = file == job.audio.last && parts.allSatisfy { $0 == nil }
                    guard !isLastHope, !nativeWhisper.isCancelled else { throw error }
                    Log.file("transcribe", "\(file.lastPathComponent): \(error.localizedDescription)")
                    onFailed?(file, error.localizedDescription)
                    parts.append(nil)
                }
            }
            try Self.meetingText(parts).write(to: job.textURL, atomically: true, encoding: .utf8)
            let elapsed = Date().timeIntervalSince(startedAt)
            Log.file("transcribe", "finish: exit=ok elapsed=\(String(format: "%.1f", elapsed))s")
            onFinished?(url, job.textURL)
        } catch {
            let elapsed = Date().timeIntervalSince(startedAt)
            logger.error("Transcription failed for \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            Log.file("transcribe", "finish: exit=FAILED elapsed=\(String(format: "%.1f", elapsed))s reason=\(error.localizedDescription)")
            onFailed?(url, error.localizedDescription)
        }
        finishJob()
    }

    /// В раздельном режиме дорожек две, и порядок у них всегда такой:
    /// микрофон, затем собеседники.
    static func meetingText(_ parts: [String?]) -> String {
        let texts = parts.map { $0 ?? "(дорожка не распознана)" }
        guard texts.count == 2 else { return texts.joined(separator: "\n\n") }
        return zip(["Микрофон", "Собеседники"], texts).map { "\($0):\n\($1)" }.joined(separator: "\n\n")
    }

    // MARK: - Model download

    /// Downloads whatever's missing — the recognition weights and/or the VAD
    /// model (`NativeWhisper` always transcribes with VAD on, see its doc) —
    /// straight from their respective Hugging Face repos; no-op for a file
    /// whose candidate path (see `NativeWhisper.modelURL`/`vadModelURL`)
    /// already resolves. Progress goes through the same `onStateChange` path
    /// as transcription progress; `onModelDownloaded` fires once if anything
    /// was actually downloaded (never on the "everything already installed"
    /// fast path).
    private func ensureModelInstalled(reportingAs name: String) async throws {
        var downloadedSomething = false
        if !NativeWhisper.isModelInstalled {
            try await downloadModelFile(
                sourceURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(NativeWhisper.modelFileName)")!,
                destination: NativeWhisper.modelDownloadDestination,
                reportingAs: name
            )
            downloadedSomething = true
        }
        if !NativeWhisper.isVadModelInstalled {
            try await downloadModelFile(
                sourceURL: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/\(NativeWhisper.vadModelFileName)")!,
                destination: NativeWhisper.vadModelDownloadDestination,
                reportingAs: name
            )
            downloadedSomething = true
        }
        if downloadedSomething {
            onModelDownloaded?()
        }
    }

    /// SHA-256 весов на закреплённых ревизиях: их разбирает нативный код, и
    /// подменённый файл не должен до него дойти.
    private static let checksums = [
        "ggml-large-v3-turbo-q5_0.bin": "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        "ggml-silero-v5.1.2.bin": "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf"
    ]

    /// Модель из `SYNCREC_WHISPER_MODEL` суммы не имеет и проходит без сверки.
    static func verify(_ file: URL, as name: String) throws {
        guard let expected = checksums[name] else { return }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw DownloadError.checksumMismatch(name)
        }
    }

    /// Keeps the download's KVO token alive for its duration — an unretained
    /// `NSKeyValueObservation` invalidates itself immediately. Single-flight
    /// by construction (`isBusy` gates one job at a time), so no queue needed
    /// to guard this.
    private var modelDownloadObservation: NSKeyValueObservation?

    /// Generic `URLSession` download with real progress (KVO on the task's
    /// `Progress`) into `destination`, reported through `onStateChange` as
    /// "<name>: скачиваю модель распознавания… N%". Shared by the main
    /// weights and, if ever needed, a VAD model — same mechanism, different
    /// file/destination.
    private func downloadModelFile(sourceURL: URL, destination: URL, reportingAs name: String) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        queue.async { [weak self] in self?.reportStatus("\(name): скачиваю модель распознавания… 0%") }

        let session = URLSession(configuration: .default)
        let outcome: Result<Void, Error> = await withCheckedContinuation { continuation in
            let task = session.downloadTask(with: sourceURL) { location, response, error in
                if let error {
                    continuation.resume(returning: .failure(error))
                    return
                }
                guard let location, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    continuation.resume(returning: .failure(DownloadError.httpStatus(code)))
                    return
                }
                // `location` is a temp file URLSession deletes right after
                // this closure returns — the move has to happen in here, not
                // after the continuation resumes and control returns below.
                do {
                    try Self.verify(location, as: destination.lastPathComponent)
                    try? FileManager.default.removeItem(at: destination) // stale partial from a previous failed attempt
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume(returning: .success(()))
                } catch let error as DownloadError {
                    continuation.resume(returning: .failure(error))
                } catch {
                    continuation.resume(returning: .failure(DownloadError.moveFailed(underlying: error)))
                }
            }
            modelDownloadObservation = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
                let percent = Int(progress.fractionCompleted * 100)
                self?.queue.async { self?.reportStatus("\(name): скачиваю модель распознавания… \(percent)%") }
            }
            task.resume()
        }
        modelDownloadObservation = nil

        try outcome.get()
    }
}
