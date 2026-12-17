import Foundation

/// Запускает `Scripts/syncpack.sh` (лежит в `Contents/Resources`) на готовом
/// транскрипте, по одной сборке за раз. Колбэки приходят с внутренней очереди:
/// на MainActor переходит вызывающий, как и у `Transcriber`.
final class PackBuilder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.packbuilder")
    private var process: Process?
    private var timeoutTimer: DispatchSourceTimer?

    /// Своего предела по времени у headless `claude -p` нет.
    private static let timeoutSeconds: TimeInterval = 10 * 60

    /// Любой из путей может быть nil: собирается то, что выбрано тумблерами.
    var onFinished: ((_ transcript: URL, _ note: URL?, _ html: URL?) -> Void)?
    var onFailed: ((_ transcript: URL, _ reason: String) -> Void)?

    func build(transcriptURL: URL, artifacts: String) {
        queue.async { [weak self] in self?.run(transcriptURL, artifacts: artifacts) }
    }

    /// Called on Quit, which must never wait minutes on a running job.
    func cancel() {
        queue.async { [weak self] in self?.process?.terminate() }
    }

    // MARK: - Job (runs on `queue`)

    private func run(_ transcriptURL: URL, artifacts: String) {
        guard process == nil else { return }
        guard let scriptPath = Self.resolveScriptPath() else {
            fail(transcriptURL, "скрипт не найден в ресурсах")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [scriptPath, transcriptURL.path]
        process.currentDirectoryURL = transcriptURL.deletingLastPathComponent()

        // syncpack.sh shells out to `claude` — make sure it's reachable even
        // when this process's PATH doesn't already include Homebrew's bin.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (environment["PATH"].map { "\($0):" } ?? "") + "/opt/homebrew/bin"
        environment["SYNCPACK_ARTIFACTS"] = artifacts
        process.environment = environment

        // Вывод — в файлы: у пайпа теряется хвост, если процесс завершился
        // раньше чтения, а чтение до конца ждёт последнего потомка скрипта.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("syncpack-\(UUID().uuidString)", isDirectory: true)
        let stdout = output.appendingPathComponent("stdout")
        let stderr = output.appendingPathComponent("stderr")

        let startedAt = Date()
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            let out = (try? String(contentsOf: stdout, encoding: .utf8)) ?? ""
            let err = (try? String(contentsOf: stderr, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(at: output)
            self?.queue.async {
                Log.file("syncpack", "finish: exit=\(status) elapsed=\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
                self?.finish(transcriptURL, status: status, stdout: out, stderr: err)
            }
        }

        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            process.standardOutput = try Self.emptyFile(at: stdout)
            process.standardError = try Self.emptyFile(at: stderr)
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: output)
            fail(transcriptURL, "не удалось запустить скрипт: \(error.localizedDescription)")
            return
        }
        self.process = process
        Log.file("syncpack", "start: \(transcriptURL.lastPathComponent) [\(artifacts)]")

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.timeoutSeconds)
        timer.setEventHandler { [weak self] in
            Log.file("syncpack", "timeout after \(Int(Self.timeoutSeconds))s, terminating")
            self?.process?.terminate()
        }
        timer.resume()
        timeoutTimer = timer
    }

    private static func emptyFile(at url: URL) throws -> FileHandle {
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }

    private func finish(_ transcriptURL: URL, status: Int32, stdout: String, stderr: String) {
        timeoutTimer?.cancel()
        timeoutTimer = nil
        process = nil

        guard status == 0 else {
            fail(transcriptURL, Self.failureReason(stderr) ?? "код выхода \(status)")
            return
        }
        let note = Self.extractPath(prefix: "NOTE: ", from: stdout)
        let html = Self.extractPath(prefix: "HTML: ", from: stdout)
        guard note != nil || html != nil else {
            fail(transcriptURL, "не удалось разобрать пути из вывода скрипта")
            return
        }
        onFinished?(transcriptURL, note.map(URL.init(fileURLWithPath:)), html.map(URL.init(fileURLWithPath:)))
    }

    private func fail(_ transcriptURL: URL, _ reason: String) {
        Log.file("syncpack", "FAILED: \(reason)")
        onFailed?(transcriptURL, reason)
    }

    // MARK: - Script resolution

    /// Bundled path first (`Contents/Resources/syncpack.sh` next to the
    /// running app); falls back to `$SYNCPACK_SCRIPT` for `swift build`
    /// runs outside an app bundle. No further guessing beyond that.
    private static func resolveScriptPath() -> String? {
        let fm = FileManager.default
        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL.appendingPathComponent("syncpack.sh").path
            if fm.fileExists(atPath: bundled) {
                return bundled
            }
        }
        if let override = ProcessInfo.processInfo.environment["SYNCPACK_SCRIPT"], fm.fileExists(atPath: override) {
            return override
        }
        return nil
    }

    // MARK: - Output parsing

    /// Путь из последней строки с префиксом `NOTE: ` или `HTML: `.
    static func extractPath(prefix: String, from output: String) -> String? {
        output.split(separator: "\n").last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// Последняя строка `error: …` — её скрипт пишет сам, иначе хвост вывода.
    static func failureReason(_ stderr: String) -> String? {
        let prefix = "error: "
        if let line = stderr.split(separator: "\n").last(where: { $0.hasPrefix(prefix) }) {
            return String(line.dropFirst(prefix.count))
        }
        let tail = stderr.suffix(200).trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.isEmpty ? nil : tail
    }
}

/// Итог последней попытки сборки пакета через SyncPack.
enum PackState: Equatable {
    case none
    case building
    /// Любой из путей может отсутствовать — собирается ровно то, что выбрано
    /// тумблерами над кнопкой.
    case done(note: URL?, html: URL?)
    case failed(String)
}
