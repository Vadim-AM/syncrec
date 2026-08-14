import Foundation

/// Runs `mlx_whisper` (via `uvx`) on finished recordings, one job at a time.
/// `enqueue` is fire-and-forget from `RecordingController`; progress/results
/// flow back out through the three callbacks below. All callbacks fire off
/// the transcriber's own serial queue — callers hop to MainActor themselves.
final class Transcriber: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.transcriber")
    private var pending: [URL] = []
    private var currentProcess: Process?
    private let logger = Log.logger("Transcriber")

    /// Имя (без расширения) файла, который сейчас транскрибируется, или nil,
    /// если очередь пуста.
    var onStateChange: ((String?) -> Void)?
    /// (аудио, txt) — задание завершилось успехом.
    var onFinished: ((URL, URL) -> Void)?
    /// (аудио, краткая причина) — задание не удалось.
    var onFailed: ((URL, String) -> Void)?

    private static let uvxCandidates = [
        "\(NSHomeDirectory())/.local/bin/uvx",
        "/opt/homebrew/bin/uvx"
    ]

    /// Первый существующий путь из кандидатов, или nil если uvx нигде не найден.
    static func resolveUvxPath() -> String? {
        let fm = FileManager.default
        return uvxCandidates.first { fm.isExecutableFile(atPath: $0) }
    }

    func enqueue(url: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.append(url)
            self.startNextIfIdle()
        }
    }

    /// Terminates whatever's in flight and drops everything still queued —
    /// called on Quit, which must never wait minutes on a transcription.
    func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.removeAll()
            self.currentProcess?.terminate()
        }
    }

    // MARK: - Queue (runs on `queue`)

    private func startNextIfIdle() {
        guard currentProcess == nil, !pending.isEmpty else { return }
        let url = pending.removeFirst()
        runJob(for: url)
    }

    private func runJob(for url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        onStateChange?(name)

        guard let uvxPath = Self.resolveUvxPath() else {
            logger.error("uvx not found, skipping transcription for \(url.lastPathComponent, privacy: .public)")
            Log.file("transcribe", "skip: uvx не найден (\(url.lastPathComponent))")
            onFailed?(url, "uvx не найден")
            onStateChange?(nil)
            startNextIfIdle()
            return
        }

        let audioDir = url.deletingLastPathComponent()
        let arguments = [
            "--from", "mlx-whisper", "mlx_whisper",
            url.path,
            "--model", "mlx-community/whisper-large-v3-turbo",
            "--language", "ru",
            "--output-dir", audioDir.path,
            "--output-format", "txt",
            "--condition-on-previous-text", "False",
            "--hallucination-silence-threshold", "2.0"
        ]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: uvxPath)
        process.arguments = arguments

        // mlx_whisper shells out to ffmpeg — make sure it's reachable even
        // when this process's PATH doesn't already include Homebrew's bin.
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HOME"] = "/Users/me/Models/whisper-mlx"
        let existingPath = environment["PATH"] ?? ""
        environment["PATH"] = existingPath.isEmpty ? "/opt/homebrew/bin" : "\(existingPath):/opt/homebrew/bin"
        process.environment = environment

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        var stderrTail = Data()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            stderrTail.append(data)
            if stderrTail.count > 4096 {
                stderrTail = stderrTail.suffix(4096)
            }
        }

        let startedAt = Date()
        Log.file("transcribe", "start: \(uvxPath) \(arguments.joined(separator: " "))")

        process.terminationHandler = { [weak self] proc in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async {
                self.currentProcess = nil
                let elapsed = Date().timeIntervalSince(startedAt)
                let txtURL = audioDir.appendingPathComponent("\(name).txt")
                let succeeded = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: txtURL.path)
                Log.file("transcribe", "finish: exit=\(proc.terminationStatus) elapsed=\(String(format: "%.1f", elapsed))s ok=\(succeeded)")
                if succeeded {
                    self.onFinished?(url, txtURL)
                } else {
                    let tail = String(data: stderrTail, encoding: .utf8) ?? ""
                    let reason = String(tail.suffix(200))
                    self.onFailed?(url, reason.isEmpty ? "exit \(proc.terminationStatus)" : reason)
                }
                self.onStateChange?(nil)
                self.startNextIfIdle()
            }
        }

        do {
            currentProcess = process
            try process.run()
        } catch {
            currentProcess = nil
            logger.error("Failed to launch uvx: \(error, privacy: .public)")
            Log.file("transcribe", "launch FAILED: \(error.localizedDescription)")
            onFailed?(url, "не удалось запустить uvx: \(error.localizedDescription)")
            onStateChange?(nil)
            startNextIfIdle()
        }
    }
}
