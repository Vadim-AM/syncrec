import Foundation

/// Runs native whisper.cpp transcription (`NativeWhisper`) on finished
/// recordings, one job at a time. `enqueue` is fire-and-forget from
/// `RecordingController`; progress/results flow back out through the four
/// callbacks below. All callbacks fire off the transcriber's own serial
/// queue — callers hop to MainActor themselves.
final class Transcriber: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.transcriber")
    private var pending: [URL] = []
    private var isBusy = false
    private var lastReportedStatus: String?
    private let nativeWhisper = NativeWhisper()
    private let logger = Log.logger("Transcriber")

    private static let language = "ru"

    /// Строка статуса текущего задания, готовая к показу как есть ("Транскрибирую
    /// <имя>… 42%", "<имя>: скачиваю модель распознавания… 12%"), или nil,
    /// если очередь пуста.
    var onStateChange: ((String?) -> Void)?
    /// (аудио, txt) — задание завершилось успехом.
    var onFinished: ((URL, URL) -> Void)?
    /// (аудио, краткая причина) — задание не удалось.
    var onFailed: ((URL, String) -> Void)?
    /// Веса распознавания только что скачались (раньше их не было ни у
    /// SyncRec, ни у Speakeasy) — RecordingController решает, слать ли
    /// уведомление. Не вызывается на "уже установлена" быстром пути.
    var onModelDownloaded: (() -> Void)?

    enum DownloadError: Error, LocalizedError {
        case httpStatus(Int)
        case moveFailed(underlying: Error)

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code): return "сервер ответил кодом \(code)"
            case .moveFailed(let error): return "не удалось сохранить файл: \(error.localizedDescription)"
            }
        }
    }

    func enqueue(url: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.append(url)
            self.startNextIfIdle()
        }
    }

    /// Drops everything still queued — called on Quit, which must never wait
    /// minutes on a transcription. Unlike the old subprocess-based version,
    /// this can't reach into an in-flight `whisper_full` call and abort it:
    /// whisper.cpp has no cheap cancel short of a custom `abort_callback`,
    /// which isn't wired up here (out of scope — see the handoff report).
    /// That's a no-op in practice, not a regression: `AppDelegate.applicationShouldTerminate`
    /// never waited for this queue to drain either, old or new — it cancels
    /// then returns `.terminateNow`/`.terminateLater` immediately, so the
    /// process ends mid-call exactly as readily as it always could mid-SIGTERM.
    func cancelAll() {
        queue.async { [weak self] in
            self?.pending.removeAll()
        }
    }

    // MARK: - Queue (state mutated only on `queue`)

    private func startNextIfIdle() {
        guard !isBusy, !pending.isEmpty else { return }
        let url = pending.removeFirst()
        isBusy = true
        let name = url.deletingPathExtension().lastPathComponent
        reportStatus("Транскрибирую \(name)…")
        Task { [weak self] in
            await self?.runJob(url: url, name: name)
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

    private func runJob(url: URL, name: String) async {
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
            let text = try await nativeWhisper.transcribe(url: url, language: Self.language) { [weak self] percent in
                self?.queue.async { self?.reportStatus("Транскрибирую \(name)… \(percent)%") }
            }
            let txtURL = url.deletingLastPathComponent().appendingPathComponent("\(name).txt")
            try text.write(to: txtURL, atomically: true, encoding: .utf8)
            let elapsed = Date().timeIntervalSince(startedAt)
            Log.file("transcribe", "finish: exit=ok elapsed=\(String(format: "%.1f", elapsed))s")
            onFinished?(url, txtURL)
        } catch {
            let elapsed = Date().timeIntervalSince(startedAt)
            logger.error("Transcription failed for \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            Log.file("transcribe", "finish: exit=FAILED elapsed=\(String(format: "%.1f", elapsed))s reason=\(error.localizedDescription)")
            onFailed?(url, error.localizedDescription)
        }
        finishJob()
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
                sourceURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(NativeWhisper.modelFileName)")!,
                destination: NativeWhisper.modelDownloadDestination,
                reportingAs: name
            )
            downloadedSomething = true
        }
        if !NativeWhisper.isVadModelInstalled {
            try await downloadModelFile(
                sourceURL: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/\(NativeWhisper.vadModelFileName)")!,
                destination: NativeWhisper.vadModelDownloadDestination,
                reportingAs: name
            )
            downloadedSomething = true
        }
        if downloadedSomething {
            onModelDownloaded?()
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
                    try? FileManager.default.removeItem(at: destination) // stale partial from a previous failed attempt
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume(returning: .success(()))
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
