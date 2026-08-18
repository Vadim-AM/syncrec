import AppKit
import Foundation
import Observation

/// Owns the whole recording session: starts/stops mic + system capture in
/// parallel, tracks first-buffer timestamps for alignment, drives the
/// finalize pass, and exposes UI-facing state (phase/elapsed/levels).
@MainActor
@Observable
final class RecordingController {
    private let logger = Log.logger("RecordingController")

    // MARK: - UI-facing state

    private(set) var phase: RecordingPhase = .idle {
        didSet { Log.file("phase", "\(String(describing: oldValue)) -> \(String(describing: phase))") }
    }
    private(set) var elapsed: TimeInterval = 0
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    private(set) var systemAlive: Bool = true
    private(set) var isSuspectedSilent: Bool = false
    private(set) var currentMicName: String?
    /// Имя приложения звонка, если текущая сессия начата детектором и оно
    /// известно (`nil` для ручного старта или когда детектор его не узнал).
    private(set) var currentCallAppName: String?
    /// Последняя успешно сохранённая запись этой сессии приложения — только
    /// в памяти, не персистится и не восстанавливается между запусками.
    private(set) var lastRecording: (url: URL, duration: TimeInterval, sizeBytes: Int64)?
    /// Статус текущей транскрипции ("<имя>", "<имя> · 42%", "<имя> — скачиваю
    /// модель распознавания… 12%"), или nil, если очередь пуста.
    private(set) var transcribingStatus: String?
    /// Путь готового транскрипта последней записи — предпосылка для «Собрать
    /// пакет». Сбрасывается на каждый новый старт записи.
    private(set) var lastTranscriptURL: URL?
    /// Статус последней попытки сборки пакета через SyncPack.
    private(set) var packState: PackState = .none
    /// (сделано, всего) во время пачки; nil — идёт одиночная сборка.
    private(set) var batchProgress: (done: Int, total: Int)?
    private var batchSucceeded = 0
    private var batchFailed = 0

    /// Идёт ли сборка вообще. Одного `packState` мало: внутри пачки он
    /// переходит в `.done` после каждой встречи, и интерфейс, смотрящий
    /// только на него, гасил бы индикатор на середине очереди.
    var isBuildingPacks: Bool { packState == .building || batchProgress != nil }

    /// Сколько транскриптов ждёт разбора. Живёт здесь, а не в `@State`
    /// панели: панель создаётся один раз за запуск приложения и дальше только
    /// показывается и прячется, так что её `onAppear` срабатывает
    /// единственный раз — счётчик, посчитанный там, к следующему открытию
    /// уже врал бы.
    private(set) var pendingTranscriptCount = 0

    /// Пересчитывает счётчик — вызывается при каждом открытии панели и после
    /// каждой сборки.
    func refreshPendingCount() {
        pendingTranscriptCount = settings.pendingTranscripts().count
    }
    var lastError: String?

    // MARK: - Collaborators

    let settings: SettingsStore
    private let micCapture = MicCapture()
    private let systemCapture = SystemAudioCapture()
    private let deviceMonitor = DeviceMonitor()
    private let notifier = RecordingNotifier()
    private let callDetector = CallDetector()
    private let transcriber = Transcriber()
    private let packBuilder = PackBuilder()

    // MARK: - Session state

    private var sessionStartedAt: Date?
    private var micFirstBufferAt: Date?
    private var systemFirstBufferAt: Date?
    private var sessionFolder: URL?
    private var sessionBaseName: String?
    private var elapsedTimer: Timer?
    private var levelTimer: Timer?
    private var rebuildAttempt = 0
    /// Сколько раз пересобирали канал из-за тишины в этой сессии — чтобы не
    /// уйти в бесконечный цикл, если звука действительно нет.
    private var systemSilenceRebuilds = 0
    private let rebuildBackoff: [TimeInterval] = [0, 0.5, 1, 2, 4]

    /// Whether the *current* recording session was started by `CallDetector`
    /// (as opposed to a manual button press) — gates the auto-stop-on-call-end
    /// behavior in `handleCallEnded()`.
    private var sessionStartedByDetector = false
    /// Latches once per detected call so `.ask`/`.auto` fire exactly once per
    /// call, reset back to false the moment `CallDetector` reports the call over.
    private var handledCurrentCall = false
    /// Set in `handleCallStarted` for both `.ask`/`.auto`; consumed in
    /// `startRecording(startedByDetector:)` to populate `currentCallAppName`
    /// — covers `.auto` (consumed immediately, same call chain) and `.ask`
    /// (consumed later, when the notification's "Записать" action fires).
    private var pendingDetectedCallAppName: String?

    private let micLevelBox = LevelMeter()
    /// Когда микрофон последний раз слышал что-то громче фона — единственный
    /// доступный признак, отличающий «все молчат» от «системный канал умер».
    private var lastMicSoundAt: Date?
    /// С какого момента системный канал отдаёт цифровой ноль. Нужен второму
    /// порогу: первый (человек говорит, а с той стороны ноль) ловит обрыв
    /// быстро, но молчит, когда человек слушает — а слушает он половину
    /// разговора.
    private var systemSilentSince: Date?
    /// Уведомление о неподнимающемся канале — один раз за сессию записи.
    private var notifiedAboutSilence = false
    /// Когда последний раз пересобирали системный захват. Проверка тишины
    /// висит на таймере уровней, а он тикает десять раз в секунду: без этой
    /// отметки лимит из трёх попыток выбирался за треть секунды, то есть три
    /// пересборки подряд, ни одна из которых не успевала подняться.
    private var lastSystemRebuildAt: Date?
    private let systemLevelBox = LevelMeter()

    init(settings: SettingsStore = SettingsStore()) {
        self.settings = settings
        wireCallbacks()
        wireCallDetector()
        wireTranscriber()
        wirePackBuilder()
        callDetector.start()
    }

    // MARK: - Public actions

    func startRecording(startedByDetector: Bool = false) async {
        Log.file("controller", "startRecording requested (phase=\(String(describing: phase)), startedByDetector=\(startedByDetector))")
        guard phase == .idle else { return }
        sessionStartedByDetector = startedByDetector
        if startedByDetector {
            currentCallAppName = pendingDetectedCallAppName
        }
        phase = .starting
        lastError = nil
        isSuspectedSilent = false
        systemSilentSince = nil
        systemSilenceRebuilds = 0
        notifiedAboutSilence = false
        lastSystemRebuildAt = nil
        lastTranscriptURL = nil
        packState = .none
        disableSuddenTermination()
        armStartingWatchdog()

        let micPermission = await ensureMicPermission()
        Log.file("controller", "mic permission: \(micPermission)")
        guard micPermission else {
            phase = .idle
            enableSuddenTermination()
            return
        }

        notifier.requestAuthorizationIfNeeded()

        guard let folder = createSessionFolder() else {
            phase = .idle
            enableSuddenTermination()
            return
        }
        sessionFolder = folder
        sessionBaseName = FileNaming.uniqueBaseName(in: settings.effectiveDestinationFolder)

        micFirstBufferAt = nil
        systemFirstBufferAt = nil
        rebuildAttempt = 0

        let micURL = folder.appendingPathComponent("mic.caf")
        let systemURL = folder.appendingPathComponent("system.caf")

        async let micStarted: Void = startMic(url: micURL)
        async let systemStarted: Void = startSystem(url: systemURL)
        _ = await (micStarted, systemStarted)

        // startMic() already bailed the whole session back to .idle on failure.
        guard phase == .starting else { return }

        // engine.start() returns before the first tap callback fires (one
        // 4096-frame buffer ≈ 85 ms at 48 kHz), so the first buffer can't
        // have been reported yet — wait instead of failing on it.
        //
        // Ten seconds, not three: three is plenty for the built-in mic, and
        // nowhere near enough for a Bluetooth headset. AirPods have to
        // renegotiate into call mode before they deliver anything, and when
        // the call app already holds them that takes seconds. Measured live
        // 17.08 — three attempts to record a Discord call in a row died here,
        // each with "mic start ok" followed by silence, while the person was
        // already talking. Waiting longer costs nothing when the mic is fast;
        // giving up early costs the recording.
        let timeout: TimeInterval = 10.0
        let deadline = Date().addingTimeInterval(timeout)
        while micFirstBufferAt == nil && phase == .starting && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard phase == .starting else { return }
        guard micFirstBufferAt != nil else {
            Log.file("controller", "mic first buffer NOT confirmed within \(Int(timeout))s")
            lastError = "Микрофон не отдал звук за \(Int(timeout)) секунд — проверь, не занят ли он другим приложением"
            await teardownFailedStart()
            return
        }

        Log.file("controller", "mic first buffer confirmed, entering recording")
        sessionStartedAt = Date()
        phase = .recording
        deviceMonitor.onDefaultOutputDeviceChanged = { [weak self] in
            Task { @MainActor in self?.handleDefaultOutputDeviceChanged() }
        }
        deviceMonitor.start()
        startTimers()
    }

    func stopRecording() async {
        Log.file("controller", "stopRecording requested (phase=\(String(describing: phase)))")
        guard phase == .starting || phase == .recording else { return }
        phase = .stopping
        stopTimers()
        deviceMonitor.stop()

        await stopCaptures()

        phase = .finalizing

        guard let sessionFolder, let sessionBaseName, let micFirstBufferAt else {
            // Nothing meaningful was captured (stopped within the first
            // buffer's latency) — drop the session quietly.
            if let sessionFolder {
                try? FileManager.default.removeItem(at: sessionFolder)
            }
            resetSessionState()
            enableSuddenTermination()
            phase = .idle
            return
        }

        // The system track may never have come up (TCC denied, retries
        // exhausted). Anchoring its offset to the mic's timestamp makes the
        // empty/short system.caf read as plain silence — the mic take still
        // gets saved instead of erroring out.
        let systemAnchor = systemFirstBufferAt ?? micFirstBufferAt

        let input = FinalizeInput(
            micURL: sessionFolder.appendingPathComponent("mic.caf"),
            micFirstBufferAt: micFirstBufferAt,
            systemURL: sessionFolder.appendingPathComponent("system.caf"),
            systemFirstBufferAt: systemAnchor,
            mode: settings.outputMode,
            destinationFolder: settings.effectiveDestinationFolder,
            baseName: sessionBaseName
        )

        do {
            let result = try await Finalizer.finalize(input)
            Log.file("controller", "finalize ok: \(result.outputURLs.map(\.lastPathComponent).joined(separator: ", "))")
            notifier.notifySaved(url: result.outputURLs[0], duration: result.duration, sizeBytes: result.fileSizeBytes)
            lastRecording = (url: result.outputURLs[0], duration: result.duration, sizeBytes: result.fileSizeBytes)
            if settings.autoTranscribe {
                result.outputURLs.forEach { transcriber.enqueue(url: $0) }
            }
        } catch {
            Log.file("controller", "finalize FAILED: \(error.localizedDescription)")
            lastError = error.localizedDescription
            notifier.notifyFinalizeFailed(micURL: input.micURL, systemURL: input.systemURL)
        }

        resetSessionState()
        enableSuddenTermination()
        phase = .idle
    }

    /// Backing action for the ⌥⌘R global hotkey — idle starts, recording
    /// stops, any other (transient) phase is left alone.
    func toggleRecording() async {
        Log.file("ui", "hotkey toggle")
        switch phase {
        case .idle:
            await startRecording()
        case .recording:
            await stopRecording()
        case .starting, .stopping, .finalizing:
            break
        }
    }

    /// Called from `applicationShouldTerminate` — Quit must not wait on a
    /// transcription (or a headless claude run) that can run for minutes.
    func cancelPendingTranscription() {
        transcriber.cancelAll()
        packBuilder.cancel()
    }

    /// Kicks off SyncPack for the last recording's transcript. No-op if
    /// there's no transcript yet or a build is already in flight —
    /// `packBuilder` runs one job at a time.
    func buildPack() {
        guard let transcriptURL = lastTranscriptURL, packState != .building else { return }
        // Ничего не выбрано — собирать нечего, и молча делать всё было бы
        // худшим ответом на пустой выбор.
        guard !settings.packArtifactsValue.isEmpty else {
            lastError = "Нечего собирать — включи хотя бы заметку или HTML"
            return
        }
        packState = .building
        packBuilder.build(
            transcriptURL: transcriptURL,
            artifacts: settings.packArtifactsValue,
            backend: settings.packBackend
        )
    }

    /// Разбирает все транскрипты, по которым пакет ещё не собирали.
    ///
    /// Всегда локально, независимо от переключателя: пачка из десятка встреч —
    /// это фоновая работа на вечер, и пускать её через облако значит потратить
    /// лимит на то, что здесь считается бесплатно за минуту на встречу.
    func buildPendingPacks() {
        guard packState != .building else { return }
        guard !settings.packArtifactsValue.isEmpty else {
            lastError = "Нечего собирать — включи хотя бы заметку или HTML"
            return
        }

        let pending = settings.pendingTranscripts()
        guard !pending.isEmpty else {
            lastError = "Нет неразобранных транскриптов"
            return
        }

        Log.file("syncpack", "batch: \(pending.count) транскриптов, локально")
        packState = .building
        batchProgress = (0, pending.count)
        packBuilder.enqueue(pending.map {
            PackBuilder.Job(transcriptURL: $0, artifacts: settings.packArtifactsValue, backend: .local)
        })
    }

    // MARK: - Start helpers

    private func ensureMicPermission() async -> Bool {
        let status = PermissionsManager.microphoneStatus
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await PermissionsManager.requestMicrophoneAccess()
            if !granted { lastError = PermissionsManager.microphoneDeniedHint }
            return granted
        case .denied, .restricted:
            lastError = PermissionsManager.microphoneDeniedHint
            return false
        @unknown default:
            lastError = PermissionsManager.microphoneDeniedHint
            return false
        }
    }

    private func createSessionFolder() -> URL? {
        let sessionID = UUID()
        let folder = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SyncRec/tmp/\(sessionID.uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        } catch {
            lastError = "Не удалось создать рабочую папку: \(error.localizedDescription)"
            return nil
        }
    }

    private func startMic(url: URL) async {
        let result = await withCompletionTimeout(seconds: 8, onTimeout: { [micCapture] in
            micCapture.forceDetachWriter()
        }) { complete in
            micCapture.startAsync(writingTo: url, preferredDeviceUID: settings.micDeviceUID, completion: complete)
        }
        if case .failure(let error) = result {
            Log.file("controller", "mic start FAILED: \(error.localizedDescription)")
            lastError = error.localizedDescription
            await teardownFailedStart()
        } else {
            Log.file("controller", "mic start ok")
        }
    }

    /// System audio is non-essential: a setup failure here doesn't fail the
    /// whole session, it just goes straight into the same retry/backoff cycle
    /// DeviceMonitor drives — recording continues mic-only in the meantime.
    private func startSystem(url: URL) async {
        let result = await withCompletionTimeout(seconds: 8, onTimeout: { [systemCapture] in
            systemCapture.forceDetachWriter()
        }) { complete in
            systemCapture.startAsync(writingTo: url, completion: complete)
        }
        switch result {
        case .success:
            Log.file("controller", "system start ok")
            systemAlive = true
        case .failure(let error):
            Log.file("controller", "system start FAILED, retry cycle: \(error.localizedDescription)")
            systemAlive = false
            scheduleSystemRebuild()
        }
    }

    /// Stops both captures with a hard timeout each: a capture queue wedged
    /// inside a HAL call must never hang the stop path — the writer is
    /// force-closed instead so finalize gets whatever was recorded.
    private func stopCaptures() async {
        let micResult = await withCompletionTimeout(seconds: 5, onTimeout: { [micCapture] in
            micCapture.forceDetachWriter()
        }) { complete in
            micCapture.stopAsync { complete(.success(())) }
        }
        if case .failure = micResult {
            logger.error("Mic stop timed out, writer force-detached")
        }
        let systemResult = await withCompletionTimeout(seconds: 5, onTimeout: { [systemCapture] in
            systemCapture.forceDetachWriter()
        }) { complete in
            systemCapture.stopAsync { complete(.success(())) }
        }
        if case .failure = systemResult {
            logger.error("System stop timed out, writer force-detached")
        }
    }

    private var startAttemptID = UUID()

    /// Self-heal: if .starting somehow outlives every internal timeout,
    /// force-tear the session down instead of showing "Подготовка…" forever.
    /// Should never fire; when it does, the trace file holds the path taken.
    private func armStartingWatchdog() {
        let attempt = UUID()
        startAttemptID = attempt
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard let self, self.startAttemptID == attempt, self.phase == .starting else { return }
            Log.file("controller", "STARTING watchdog fired — forcing teardown")
            self.lastError = "Старт записи завис и был сброшен автоматически"
            await self.teardownFailedStart()
        }
    }

    private func teardownFailedStart() async {
        Log.file("controller", "teardownFailedStart")
        await stopCaptures()
        if let sessionFolder {
            try? FileManager.default.removeItem(at: sessionFolder)
        }
        resetSessionState()
        enableSuddenTermination()
        phase = .idle
    }

    private func resetSessionState() {
        sessionStartedAt = nil
        micFirstBufferAt = nil
        systemFirstBufferAt = nil
        sessionFolder = nil
        sessionBaseName = nil
        elapsed = 0
        micLevel = 0
        systemLevel = 0
        isSuspectedSilent = false
        currentMicName = nil
        currentCallAppName = nil
        rebuildAttempt = 0
        sessionStartedByDetector = false
    }

    // MARK: - Callback wiring

    private func wireCallbacks() {
        micCapture.onFirstBuffer = { [weak self] date in
            Task { @MainActor in self?.micFirstBufferAt = date }
        }
        micCapture.onLevel = { [weak self] level in
            self?.micLevelBox.setLevel(level)
            // -45 dBFS: заметно выше шума комнаты, ниже обычной речи.
            if level > 0.006 {
                Task { @MainActor in self?.lastMicSoundAt = Date() }
            }
        }
        micCapture.onFailure = { [weak self] error in
            Task { @MainActor in self?.handleMicFailure(error) }
        }
        micCapture.onDeviceResolved = { [weak self] name in
            Task { @MainActor in self?.currentMicName = name }
        }

        systemCapture.onFirstBuffer = { [weak self] date in
            Task { @MainActor in
                self?.systemFirstBufferAt = date
                self?.systemAlive = true
            }
        }
        systemCapture.onLevel = { [weak self] level in
            self?.systemLevelBox.setLevel(level)
        }
        systemCapture.onFailure = { [weak self] error in
            Task { @MainActor in self?.handleSystemFailure(error) }
        }
        systemCapture.onSilenceStarted = { [weak self] in
            Task { @MainActor in self?.handleSystemSilence() }
        }
        systemCapture.onSilenceEnded = { [weak self] in
            Task { @MainActor in
                self?.systemSilentSince = nil
                self?.systemSilenceRebuilds = 0
                // `notifiedAboutSilence` НЕ сбрасывается: он живёт до конца
                // сессии записи. Сброс здесь означал бы новое уведомление на
                // каждый эпизод тишины, а сказать «собеседников не слышно»
                // осмысленно один раз за созвон — дальше человек уже знает.
            }
        }
    }

    /// The system channel went quiet for longer than the detector's threshold.
    ///
    /// Only notifies while actually recording — silence between calls is the
    /// normal state and warning about it would train the person to dismiss
    /// this notification, which is the one that matters. No automatic rebuild
    /// here on purpose: from the samples alone a muted call and a dead tap are
    /// Молчащий системный канал чинится, а не просто показывается.
    ///
    /// Записывать оба источника — то, ради чего это приложение и сделано,
    /// поэтому потеря одного из них не «предупреждение», а отказ основной
    /// функции. Живой случай 17.08: тап отдал цифровой ноль на восьмой минуте
    /// шестнадцатиминутного созвона, запись продолжалась, файл рос, и половина
    /// разговора превратилась в монолог — обнаружено уже по транскрипту.
    ///
    /// Различить мьют и обрыв по сэмплам нельзя, поэтому решают два признака:
    ///
    /// 1. Человек говорит, а с той стороны ноль — собеседники не молчат
    ///    столько, сколько говоришь ты. Чиним сразу.
    /// 2. Ноль держится дольше минуты в любом случае — столько тишины в живом
    ///    разговоре не бывает, даже когда все слушают: работающий тап отдаёт
    ///    хоть какой-то фон.
    ///
    /// Пересборка ограничена тремя попытками за сессию: если звука правда нет
    /// (созвон на паузе, все замьютились), бесконечно дёргать захват незачем.
    private func handleSystemSilence(notify: Bool = true) {
        guard phase == .recording else { return }
        let now = Date()
        systemSilentSince = systemSilentSince ?? now

        let speakingRecently = lastMicSoundAt.map { now.timeIntervalSince($0) < 30 } ?? false
        let silentFor = now.timeIntervalSince(systemSilentSince ?? now)
        // Пороги в секундах, а не «сразу»: пока говоришь ты, собеседники
        // молчат — это самая обычная половина разговора, и живьём 18.08 она
        // давала ложную тревогу каждые пару минут. Тридцати секунд монолога
        // хватает с запасом, а мёртвый тап 17.08 молчал восемь минут и в
        // любой из этих порогов попадает.
        let looksBroken = (speakingRecently && silentFor > 30) || silentFor > 90

        guard looksBroken else { return }

        // Пересборки не чаще раза в 15 секунд: тап поднимается не мгновенно,
        // и три попытки, выпущенные подряд за треть секунды, проверяют не
        // канал, а скорость таймера. Каждая из них к тому же рвёт запись.
        if let last = lastSystemRebuildAt, now.timeIntervalSince(last) < 15 { return }

        guard systemSilenceRebuilds < 3 else { return }
        systemSilenceRebuilds += 1
        lastSystemRebuildAt = now
        let reason = speakingRecently ? "микрофон слышит, канал молчит \(Int(silentFor)) с" : "тишина \(Int(silentFor)) с"
        Log.file("system", "тишина в системном канале (\(reason)) — пересобираю захват, попытка \(systemSilenceRebuilds)")
        scheduleSystemRebuild()

        // Говорим человеку только когда сами не справились: две пересборки
        // подряд означают, что канал не поднимается и запись идёт без
        // собеседников — вот это стоит его внимания посреди разговора.
        // `notify: false` приходит с таймера уровней и означает «проверь, но
        // не дёргай»: раньше этот параметр объявляли и не читали, поэтому
        // каждый эпизод тишины кончался пушем.
        if notify, systemSilenceRebuilds >= 2, !notifiedAboutSilence {
            notifiedAboutSilence = true
            notifier.notifySystemAudioSilent()
        }
    }

    private func wireTranscriber() {
        transcriber.onStateChange = { [weak self] status in
            Task { @MainActor in self?.transcribingStatus = status }
        }
        transcriber.onFinished = { [weak self] audioURL, txtURL in
            Task { @MainActor in
                guard let self else { return }
                // Multi-file output modes queue several transcriptions per
                // session; only the one for the tracked `lastRecording`
                // unlocks "Собрать пакет".
                if audioURL == self.lastRecording?.url {
                    self.lastTranscriptURL = txtURL
                }
                self.notifier.notifyTranscriptReady(txtURL: txtURL)
            }
        }
        transcriber.onFailed = { [weak self] audioURL, reason in
            Task { @MainActor in self?.notifier.notifyTranscriptFailed(audioURL: audioURL, reason: reason) }
        }
        transcriber.onModelDownloaded = { [weak self] in
            Task { @MainActor in self?.notifier.notifyModelReady() }
        }
    }

    private func wirePackBuilder() {
        packBuilder.onFinished = { [weak self] transcript, note, html in
            Task { @MainActor in
                guard let self else { return }
                self.settings.markProcessed(transcript)
                self.refreshPendingCount()
                self.packState = .done(note: note, html: html)
                // Во время пачки молчим: десять встреч — это десять
                // уведомлений подряд, и каждое из них человек не просил.
                // Итог придёт одним сообщением, когда очередь опустеет.
                if self.batchProgress == nil {
                    self.notifier.notifyPackReady(noteURL: note, htmlURL: html)
                } else {
                    self.batchSucceeded += 1
                }
            }
        }
        packBuilder.onFailed = { [weak self] transcript, reason in
            Task { @MainActor in
                guard let self else { return }
                self.packState = .failed(reason)
                if self.batchProgress == nil {
                    self.notifier.notifyPackFailed(reason: reason)
                } else {
                    self.batchFailed += 1
                    Log.file("syncpack", "batch: \(transcript.lastPathComponent) — не собрано (\(reason))")
                }
            }
        }
        packBuilder.onBatchProgress = { [weak self] done, total in
            Task { @MainActor in self?.batchProgress = (done, total) }
        }
        // Очередь опустела: и одиночная сборка, и пачка заканчиваются здесь.
        packBuilder.onStateChange = { [weak self] isBuilding in
            Task { @MainActor in
                guard let self, !isBuilding else { return }
                if self.batchProgress != nil {
                    self.notifier.notifyBatchDone(succeeded: self.batchSucceeded, failed: self.batchFailed)
                    self.batchProgress = nil
                    self.batchSucceeded = 0
                    self.batchFailed = 0
                }
            }
        }
    }

    private func handleMicFailure(_ error: Error) {
        // Mic is the essential track — surface the error but leave the
        // decision to stop up to the user rather than forcing a hard stop.
        logger.error("Mic failure mid-session: \(error, privacy: .public)")
        lastError = error.localizedDescription
    }

    private func handleSystemFailure(_ error: Error) {
        guard phase == .recording || phase == .starting else { return }
        logger.warning("System audio failure: \(error, privacy: .public)")
        systemAlive = false
        scheduleSystemRebuild()
    }

    private func handleDefaultOutputDeviceChanged() {
        guard phase == .recording else { return }
        logger.notice("Default output device changed, rebuilding system tap")
        rebuildAttempt = 0
        scheduleSystemRebuild()
    }

    /// Retries `SystemAudioCapture.rebuild()` with backoff [0, 0.5, 1, 2, 4]s.
    /// Exhausting all attempts is not a terminal error — recording continues
    /// mic-only and `systemAlive` stays false until the next device change.
    private func scheduleSystemRebuild() {
        guard phase == .starting || phase == .recording else { return }
        guard rebuildAttempt < rebuildBackoff.count else {
            logger.error("System audio rebuild exhausted retries, continuing mic-only")
            systemAlive = false
            return
        }
        let delay = rebuildBackoff[rebuildAttempt]
        rebuildAttempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.phase == .starting || self.phase == .recording else { return }
            self.systemCapture.rebuildAsync { [weak self] result in
                Task { @MainActor in
                    guard let self else { return }
                    switch result {
                    case .success:
                        // Setup succeeded — report the channel live again (the
                        // 2s watchdog flips it back via onFailure if no
                        // buffers actually arrive) and restart the backoff
                        // ladder from the top for any future incident.
                        self.systemAlive = true
                        self.rebuildAttempt = 0
                    case .failure(let error):
                        self.logger.warning("System rebuild attempt \(self.rebuildAttempt) failed: \(error, privacy: .public)")
                        self.scheduleSystemRebuild()
                    }
                }
            }
        }
    }

    // MARK: - Call detection

    private func wireCallDetector() {
        callDetector.onCallStarted = { [weak self] appName in
            Task { @MainActor in await self?.handleCallStarted(appName: appName) }
        }
        callDetector.onCallEnded = { [weak self] in
            Task { @MainActor in await self?.handleCallEnded() }
        }
    }

    private func handleCallStarted(appName: String?) async {
        guard settings.callDetectMode != .off else { return }
        // Отложено кнопкой на самом уведомлении — молчим, но детект живёт:
        // счётчик звонка ниже всё равно взводится, чтобы после окончания
        // паузы не посыпались вопросы про звонки, которые уже идут.
        guard !settings.isDetectSnoozed else {
            Log.file("controller", "звонок замечен, но детект отложен до \(settings.detectSnoozeUntil.map(String.init(describing:)) ?? "?")")
            handledCurrentCall = true
            return
        }
        guard settings.isWithinDetectionWindow() else { return }
        guard phase == .idle else { return }
        guard !handledCurrentCall else { return }
        handledCurrentCall = true
        pendingDetectedCallAppName = appName
        Log.file("controller", "call detected, mode=\(settings.callDetectMode.rawValue) app=\(appName ?? "?")")
        switch settings.callDetectMode {
        case .off:
            break
        case .ask:
            notifier.notifyCallDetected(appName: appName)
        case .auto:
            await startRecording(startedByDetector: true)
            // Start can fail (permission denied, session folder unwritable,
            // mic first-buffer timeout, ...) and fall back to .idle — don't
            // claim a recording started when it didn't; the failure is
            // already surfaced via lastError / the trace log.
            if phase == .recording {
                notifier.notifyAutoRecordStarted(appName: appName)
            }
        }
    }

    private func handleCallEnded() async {
        handledCurrentCall = false
        guard phase == .recording, sessionStartedByDetector else { return }
        Log.file("controller", "call ended, auto-stopping detector-started session")
        await stopRecording()
    }

    // MARK: - Timers

    private func startTimers() {
        let elapsedTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickElapsed() }
        }
        RunLoop.main.add(elapsedTimer, forMode: .common)
        self.elapsedTimer = elapsedTimer

        let levelTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickLevels() }
        }
        RunLoop.main.add(levelTimer, forMode: .common)
        self.levelTimer = levelTimer
    }

    private func stopTimers() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
    }

    /// Recomputed from sessionStartedAt on every tick rather than
    /// accumulated — a stalled/late timer never drifts the displayed time.
    private func tickElapsed() {
        guard let sessionStartedAt else { return }
        elapsed = Date().timeIntervalSince(sessionStartedAt)
    }

    private func tickLevels() {
        micLevel = micLevelBox.currentLevel
        systemLevel = systemLevelBox.currentLevel
        isSuspectedSilent = systemCapture.isSuspectedSilent

        // Сигнал о тишине приходит один раз — в момент, когда она началась.
        // Одного раза мало: признаки обрыва появляются позже (человек начал
        // говорить в ответ на пустоту; тишина перевалила за минуту), и без
        // повторной проверки второй порог не сработал бы никогда.
        if isSuspectedSilent, phase == .recording {
            handleSystemSilence(notify: false)
        }
    }

    // MARK: - Sudden termination

    private func disableSuddenTermination() {
        ProcessInfo.processInfo.disableSuddenTermination()
    }

    private func enableSuddenTermination() {
        ProcessInfo.processInfo.enableSuddenTermination()
    }
}
