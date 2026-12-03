import Foundation

/// Runs the Python worker on one meeting at a time, in order. Completion comes from the process's
/// termination handler, so a long transcription is never mistaken for a stall.
final class WorkerQueue {
    enum Outcome {
        case done
        case failed(String)
    }

    static let shared = WorkerQueue()

    private(set) var pending: [URL] = []
    private(set) var current: URL?
    private(set) var currentStartedAt: Date?
    private var process: Process?

    /// Main thread.
    var onChange: (() -> Void)?
    var onFinished: ((URL, Outcome) -> Void)?
    /// Builds the (not yet started) worker process for a workspace. Replaced in tests.
    var makeProcess: (URL) throws -> Process = WorkerQueue.workerProcess
    /// Exit code the worker uses when another worker already holds the meeting's lock.
    static let busyExitCode: Int32 = 3
    var busyRetryDelay: TimeInterval = 60
    /// A worker left running by a previous app launch; two at once would double memory use.
    var isOtherWorkerRunning: () -> Bool = WorkerQueue.foreignWorkerRunning
    private var waitingForOther = false

    var isBusy: Bool { current != nil }

    func enqueue(_ ws: URL) {
        let ws = ws.standardizedFileURL
        guard ws != current, !pending.contains(ws) else { return }
        pending.append(ws)
        startNext()
        onChange?()
    }

    private func startNext() {
        guard process == nil, !pending.isEmpty, !waitingForOther else { return }
        if isOtherWorkerRunning() {
            Log.info("another worker is still running; waiting before starting the next meeting")
            waitingForOther = true
            DispatchQueue.main.asyncAfter(deadline: .now() + busyRetryDelay) { [weak self] in
                self?.waitingForOther = false
                self?.startNext()
            }
            return
        }
        let ws = pending.removeFirst()
        do {
            let p = try makeProcess(ws)
            p.terminationHandler = { [weak self] proc in
                let code = proc.terminationStatus
                let reason = proc.terminationReason
                DispatchQueue.main.async { self?.finished(ws, code: code, reason: reason) }
            }
            try p.run()
            process = p
            current = ws
            currentStartedAt = Date()
            Log.info("worker pid=\(p.processIdentifier) started for \(ws.lastPathComponent)")
        } catch {
            Log.error("worker could not start for \(ws.lastPathComponent): \(error)")
            MeetingStore.markError(ws, message: "worker could not start: \(error)")
            onFinished?(ws, .failed("The worker could not start: \(error)"))
            startNext()
        }
        onChange?()
    }

    private func finished(_ ws: URL, code: Int32, reason: Process.TerminationReason) {
        process = nil
        current = nil
        currentStartedAt = nil
        if reason == .exit && code == 0 {
            Log.info("worker finished \(ws.lastPathComponent)")
            onFinished?(ws, .done)
        } else if reason == .exit && code == Self.busyExitCode {
            // Another worker (e.g. one left running by a previous app launch) owns it; check back later.
            Log.info("worker busy elsewhere for \(ws.lastPathComponent); retrying in \(Int(busyRetryDelay))s")
            DispatchQueue.main.asyncAfter(deadline: .now() + busyRetryDelay) { [weak self] in self?.enqueue(ws) }
        } else {
            let status = MeetingStore.readStatus(ws)
            let message: String
            if let err = status?["error"] as? String, (status?["stage"] as? String) == "error" {
                message = err
            } else {
                message = reason == .uncaughtSignal ? "worker stopped unexpectedly (signal \(code))" : "worker exited with code \(code)"
                MeetingStore.markError(ws, message: message)
            }
            Log.error("worker failed for \(ws.lastPathComponent): \(message)")
            onFinished?(ws, .failed(message))
        }
        startNext()
        onChange?()
    }

    /// Called only while this queue runs no worker, so any match belongs to someone else.
    static func foreignWorkerRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "ghostnotes-worker process"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    static func uvPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/uv", "\(home)/.local/bin/uv", "/usr/local/bin/uv", "\(home)/.cargo/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// GUI apps get a minimal PATH; the worker needs Homebrew's (ffmpeg).
    static func workerEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        return env
    }

    static func workerProcess(_ ws: URL) throws -> Process {
        let config = try AppConfig.load()
        guard let uv = uvPath() else { throw WorkerQueueError.uvMissing }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--project", config.workerDir.path, "ghostnotes-worker", "process", ws.path]
        p.environment = workerEnvironment()
        // The worker logs to worker.log itself; stdout/stderr (tracebacks, library warnings) go here.
        let stdio = Paths.logsDir.appendingPathComponent("worker-stdio.log")
        Log.rotate(stdio)
        if !FileManager.default.fileExists(atPath: stdio.path) {
            FileManager.default.createFile(atPath: stdio.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: stdio)
        handle.seekToEndOfFile()
        p.standardOutput = handle
        p.standardError = handle
        p.standardInput = FileHandle.nullDevice
        return p
    }
}

enum WorkerQueueError: Error, CustomStringConvertible {
    case uvMissing
    var description: String { "uv not found (looked in /opt/homebrew/bin, ~/.local/bin, /usr/local/bin)" }
}
