import Foundation

/// Polls Core Audio process objects every 3s to spot a live call: some
/// OTHER process (Zoom/Discord/Teams/a browser tab — not SyncRec itself)
/// actively capturing microphone input. Device-level
/// `kAudioDevicePropertyDeviceIsRunningSomewhere` can't do this once
/// SyncRec's own recording already holds the input device open — see
/// `CoreAudioUtils.activeInputProcesses()`.
///
/// Debounced both ways: 2 consecutive positive ticks (~6s) fire
/// `onCallStarted` once; 3 consecutive negative ticks (~9s) after an active
/// call fire `onCallEnded` once. Both callbacks land on the detector's own
/// serial queue — callers are responsible for hopping to MainActor.
final class CallDetector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.syncrec.calldetector")
    private var timer: DispatchSourceTimer?

    private var consecutivePositive = 0
    private var consecutiveNegative = 0
    private var isCallActive = false

    var onCallStarted: ((_ appName: String?) -> Void)?
    var onCallEnded: (() -> Void)?

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 3, repeating: 3)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
            self?.consecutivePositive = 0
            self?.consecutiveNegative = 0
            self?.isCallActive = false
        }
    }

    // MARK: - Tick (runs on `queue`)

    private func tick() {
        let processes = CoreAudioUtils.activeInputProcesses()
        if processes.isEmpty {
            consecutivePositive = 0
            guard isCallActive else { return }
            consecutiveNegative += 1
            guard consecutiveNegative >= 3 else { return }
            consecutiveNegative = 0
            isCallActive = false
            Log.file("calldetect", "call ended")
            onCallEnded?()
        } else {
            consecutiveNegative = 0
            guard !isCallActive else { return }
            consecutivePositive += 1
            guard consecutivePositive >= 2 else { return }
            consecutivePositive = 0
            isCallActive = true
            let first = processes[0]
            let name = CoreAudioUtils.appName(forPID: first.pid, bundleID: first.bundleID)
            Log.file("calldetect", "call started, pid=\(first.pid) bundle=\(first.bundleID ?? "?") name=\(name ?? "?")")
            onCallStarted?(name)
        }
    }

    deinit {
        timer?.cancel()
    }
}
