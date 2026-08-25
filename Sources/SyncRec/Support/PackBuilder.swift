import Foundation

/// Runs `Scripts/syncpack.sh` (bundled into `Contents/Resources`) on finished
/// transcripts — strictly one process at a time, with a FIFO queue behind it
/// so a batch of accumulated meetings can be handed over in one go. The script
/// takes minutes per meeting (cloud) or about a minute (local model); an
/// external timer forcibly kills a run that overruns. All callbacks fire off
/// `queue` — callers hop to MainActor themselves (same contract as
/// `Transcriber`).
final class PackBuilder: @unchecked Sendable {
    /// Одно задание очереди: что разбирать и на чём.
    struct Job {
        let transcriptURL: URL
        let artifacts: String
        let backend: PackBackend
    }

    private let queue = DispatchQueue(label: "com.syncrec.packbuilder")
    private var currentProcess: Process?
    private var timeoutTimer: DispatchSourceTimer?
    private var pending: [Job] = []
    private var batchTotal = 0
    private var batchDone = 0
    private var lastBackend: PackBackend = .cloud
    private let logger = Log.logger("PackBuilder")

    /// Ни headless `claude -p`, ни локальный разбор своего предела не имеют —
    /// это тот самый backstop, из-за которого Quit/повтор никогда не ждут
    /// вечно. Локальному пути с запасом хватает и минуты.
    private static let timeoutSeconds: TimeInterval = 10 * 60

    /// true = сборка идёт.
    var onStateChange: ((Bool) -> Void)?
    /// (заметка, html) — пакет собран успешно.
    /// Любой из путей может быть nil: части пакета выбираются тумблерами,
    /// и собрано ровно то, что просили.
    var onFinished: ((_ transcript: URL, _ note: URL?, _ html: URL?) -> Void)?
    /// Причина неуспеха (текст для уведомления/лога).
    var onFailed: ((_ transcript: URL, _ reason: String) -> Void)?
    /// «3 из 7» во время пачки; nil — пачки нет (одиночная сборка).
    var onBatchProgress: ((_ done: Int, _ total: Int) -> Void)?

    /// Одиночная сборка. Идёт в ту же очередь: при занятом процессе задание
    /// не теряется, а ждёт своей очереди — прежнее поведение (молча ничего)
    /// стоило человеку нажатия впустую.
    func build(transcriptURL: URL, artifacts: String, backend: PackBackend) {
        enqueue([Job(transcriptURL: transcriptURL, artifacts: artifacts, backend: backend)])
    }

    /// Пачка накопившихся встреч — обрабатывается последовательно, по одной.
    /// Параллелить нечего: локальная модель на этой машине одна, а облачный
    /// путь параллельными запусками только жжёт лимит быстрее.
    func enqueue(_ jobs: [Job]) {
        queue.async { [weak self] in
            guard let self, !jobs.isEmpty else { return }
            self.pending.append(contentsOf: jobs)
            self.batchTotal += jobs.count
            self.startNextIfIdle()
        }
    }

    /// Terminates whatever's in flight and drops the rest of the queue —
    /// called on Quit, which must never wait minutes on a running job.
    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.removeAll()
            // Счётчики обнуляет `finishJob`, который всё равно отработает по
            // `terminationHandler` убитого процесса. Обнулять их здесь значило
            // получить `batchDone = 1` при `batchTotal = 0` и уведомление об
            // итогах пачки с несогласованными числами.
            self.isCancelled = true
            self.currentProcess?.terminate()
        }
    }

    /// Пачку отменили — итоговое уведомление не нужно.
    private var isCancelled = false

    // MARK: - Queue (runs on `queue`)

    private func startNextIfIdle() {
        guard currentProcess == nil, !pending.isEmpty else { return }
        let job = pending.removeFirst()
        runJob(job)
    }

    /// Задание закончилось (успехом или нет): двигаем счётчик пачки и берём
    /// следующее. Пока очередь не опустела, `onStateChange(false)` не шлём —
    /// для человека это одна операция, а не семь мигающих подряд.
    private func finishJob() {
        if isCancelled {
            pending.removeAll()
            batchTotal = 0
            batchDone = 0
            isCancelled = false
            onStateChange?(false)
            return
        }
        batchDone += 1
        if batchTotal > 1 {
            onBatchProgress?(batchDone, batchTotal)
        }

        if pending.isEmpty {
            batchTotal = 0
            batchDone = 0
            if lastBackend == .local {
                releaseLocalModel()
            }
            onStateChange?(false)
        } else {
            startNextIfIdle()
        }
    }

    // MARK: - Job (runs on `queue`)

    private func runJob(_ job: Job) {
        let transcriptURL = job.transcriptURL
        let artifacts = job.artifacts
        lastBackend = job.backend
        onStateChange?(true)

        guard let scriptPath = Self.resolveScriptPath() else {
            logger.error("syncpack.sh not found in Resources or $SYNCPACK_SCRIPT")
            Log.file("syncpack", "skip: скрипт не найден в ресурсах")
            onFailed?(transcriptURL, "скрипт не найден в ресурсах")
            finishJob()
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
        environment["SYNCPACK_BACKEND"] = job.backend.rawValue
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
        Log.file("syncpack", "start: \(job.backend.rawValue) \(transcriptURL.lastPathComponent) [\(artifacts)]")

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
                    self.onFailed?(transcriptURL, reason.isEmpty ? "exit \(proc.terminationStatus)" : reason)
                    self.finishJob()
                    return
                }

                // Локальный разбор считает, сколько пунктов подтверждено
                // дословной цитатой из транскрипта. Строка стоит того, чтобы
                // лежать в логе и на успешных прогонах: падение этой доли —
                // первый признак, что модель начала сочинять.
                let stderrText = String(data: stderrTail, encoding: .utf8) ?? ""
                if let line = stderrText
                    .split(separator: "\n")
                    .last(where: { $0.contains("цитатами подтверждено") }) {
                    Log.file("syncpack", String(line.drop(while: { $0 != "ц" })))
                }

                let output = String(data: stdoutData, encoding: .utf8) ?? ""
                // Собрано может быть и что-то одно — части пакета выбираются
                // тумблерами. Провал теперь означает «не собрано ничего», а
                // не «собрано не всё».
                let notePath = Self.extractPath(prefix: "NOTE: ", from: output)
                let htmlPath = Self.extractPath(prefix: "HTML: ", from: output)
                guard notePath != nil || htmlPath != nil else {
                    Log.file("syncpack", "FAILED: не удалось разобрать пути из вывода скрипта")
                    self.onFailed?(transcriptURL, "не удалось разобрать пути из вывода скрипта")
                    self.finishJob()
                    return
                }

                self.onFinished?(
                    transcriptURL,
                    notePath.map(URL.init(fileURLWithPath:)),
                    htmlPath.map(URL.init(fileURLWithPath:))
                )
                self.finishJob()
            }
        }

        do {
            currentProcess = process
            try process.run()
        } catch {
            currentProcess = nil
            logger.error("Failed to launch syncpack.sh: \(error, privacy: .public)")
            Log.file("syncpack", "launch FAILED: \(error.localizedDescription)")
            onFailed?(transcriptURL, "не удалось запустить скрипт: \(error.localizedDescription)")
            finishJob()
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

    /// Просит Ollama выгрузить модель из памяти.
    ///
    /// Модель разбора занимает тридцать гигабайтов и по умолчанию висит ещё
    /// пять минут после последнего запроса — на машине, где в это время
    /// работают, это заметно. Внутри очереди выгружать нельзя (каждая встреча
    /// платила бы холодный старт заново), поэтому только когда разбирать
    /// больше нечего. Ошибки глотаются: не выгрузилось — Ollama сама отпустит
    /// модель по своему таймауту.
    private func releaseLocalModel() {
        guard let url = URL(string: "http://localhost:11434/api/chat") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        let model = ProcessInfo.processInfo.environment["SYNCPACK_LOCAL_MODEL"] ?? "qwen3.8:27b-mtp-q8_0"
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [],
            "keep_alive": 0,
        ])

        URLSession.shared.dataTask(with: request) { _, _, error in
            if let error {
                Log.file("syncpack", "выгрузка модели не удалась: \(error.localizedDescription)")
            } else {
                Log.file("syncpack", "модель выгружена из памяти")
            }
        }.resume()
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
