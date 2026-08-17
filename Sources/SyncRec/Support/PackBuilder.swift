import Foundation

/// Runs `Scripts/syncpack.sh` (bundled into `Contents/Resources`) on a
/// finished transcript — one job at a time, no queue: `build()` while a run
/// is already in flight is a no-op. The script shells out to headless
/// `claude -p`, which can take minutes; an external timer forcibly kills it
/// if it overruns. All callbacks fire off `queue` — callers hop to
/// MainActor themselves (same contract as `Transcriber`).
final class PackBuilder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.packbuilder")
    private var currentProcess: Process?
    private var timeoutTimer: DispatchSourceTimer?
    private let logger = Log.logger("PackBuilder")

    /// headless `claude -p` has no hard limit of its own — this is the
    /// backstop that guarantees Quit/retry never wait forever on it.
    private static let timeoutSeconds: TimeInterval = 10 * 60

    /// true = сборка идёт.
    var onStateChange: ((Bool) -> Void)?
    /// (заметка, html) — пакет собран успешно.
    /// Любой из путей может быть nil: части пакета выбираются тумблерами,
    /// и собрано ровно то, что просили.
    var onFinished: ((_ note: URL?, _ html: URL?) -> Void)?
    /// Причина неуспеха (текст для уведомления/лога).
    var onFailed: ((_ reason: String) -> Void)?

    /// Одно задание за раз — вызов при уже идущей сборке молча игнорируется.
    func build(transcriptURL: URL, artifacts: String) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.currentProcess == nil else { return }
            self.runJob(for: transcriptURL, artifacts: artifacts)
        }
    }

    /// Terminates whatever's in flight — called on Quit, which must never
    /// wait minutes on a headless claude run.
    func cancel() {
        queue.async { [weak self] in
            self?.currentProcess?.terminate()
        }
    }

    // MARK: - Job (runs on `queue`)

    private func runJob(for transcriptURL: URL, artifacts: String) {
        onStateChange?(true)

        guard let scriptPath = Self.resolveScriptPath() else {
            logger.error("syncpack.sh not found in Resources or $SYNCPACK_SCRIPT")
            Log.file("syncpack", "skip: скрипт не найден в ресурсах")
            onFailed?("скрипт не найден в ресурсах")
            onStateChange?(false)
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [scriptPath, transcriptURL.path]
        process.currentDirectoryURL = transcriptURL.deletingLastPathComponent()

        // syncpack.sh shells out to `claude` — make sure it's reachable even
        // when this process's PATH doesn't already include Homebrew's bin.
        var environment = ProcessInfo.processInfo.environment
        let existingPath = environment["PATH"] ?? ""
        environment["PATH"] = existingPath.isEmpty ? "/opt/homebrew/bin" : "\(existingPath):/opt/homebrew/bin"
        environment["SYNCPACK_ARTIFACTS"] = artifacts
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Contract paths are parsed from stdout, so it's kept whole; stderr
        // is only for the failure reason, so a tail is enough.
        var stdoutData = Data()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            stdoutData.append(data)
        }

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
        Log.file("syncpack", "start: /bin/bash \(scriptPath) \(transcriptURL.path)")

        process.terminationHandler = { [weak self] proc in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async {
                self.timeoutTimer?.cancel()
                self.timeoutTimer = nil
                self.currentProcess = nil

                let elapsed = Date().timeIntervalSince(startedAt)
                Log.file("syncpack", "finish: exit=\(proc.terminationStatus) elapsed=\(String(format: "%.1f", elapsed))s")

                guard proc.terminationStatus == 0 else {
                    let tail = String(data: stderrTail, encoding: .utf8) ?? ""
                    let reason = String(tail.suffix(200))
                    Log.file("syncpack", "FAILED: exit=\(proc.terminationStatus)")
                    self.onFailed?(reason.isEmpty ? "exit \(proc.terminationStatus)" : reason)
                    self.onStateChange?(false)
                    return
                }

                let output = String(data: stdoutData, encoding: .utf8) ?? ""
                // Собрано может быть и что-то одно — части пакета выбираются
                // тумблерами. Провал теперь означает «не собрано ничего», а
                // не «собрано не всё».
                let notePath = Self.extractPath(prefix: "NOTE: ", from: output)
                let htmlPath = Self.extractPath(prefix: "HTML: ", from: output)
                guard notePath != nil || htmlPath != nil else {
                    Log.file("syncpack", "FAILED: не удалось разобрать пути из вывода скрипта")
                    self.onFailed?("не удалось разобрать пути из вывода скрипта")
                    self.onStateChange?(false)
                    return
                }

                self.onFinished?(notePath.map(URL.init(fileURLWithPath:)), htmlPath.map(URL.init(fileURLWithPath:)))
                self.onStateChange?(false)
            }
        }

        do {
            currentProcess = process
            try process.run()
        } catch {
            currentProcess = nil
            logger.error("Failed to launch syncpack.sh: \(error, privacy: .public)")
            Log.file("syncpack", "launch FAILED: \(error.localizedDescription)")
            onFailed?("не удалось запустить скрипт: \(error.localizedDescription)")
            onStateChange?(false)
            return
        }

        // Armed only once the process is actually running — a launch
        // failure above never needs cleanup here.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.timeoutSeconds)
        timer.setEventHandler { [weak self] in
            Log.file("syncpack", "timeout after \(Int(Self.timeoutSeconds))s, terminating")
            self?.currentProcess?.terminate()
        }
        timer.resume()
        timeoutTimer = timer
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

    /// Построчно ищет ПОСЛЕДНЮЮ строку с данным префиксом (`NOTE: ` /
    /// `HTML: `) — не доверяем модели, что в выводе будет только контрактная
    /// пара строк и ничего похожего на них раньше. Pure/static: exercised
    /// directly against sample output, no process involved.
    static func extractPath(prefix: String, from output: String) -> String? {
        var result: String?
        output.enumerateLines { line, _ in
            if line.hasPrefix(prefix) {
                result = String(line.dropFirst(prefix.count))
            }
        }
        return result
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
