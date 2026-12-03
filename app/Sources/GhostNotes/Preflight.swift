import AVFoundation
import Foundation

/// Health checks run at launch and from "Re-run Preflight". Results are advice shown in the menu:
/// none of them blocks recording, which only needs free disk space (checked at start).
enum Preflight {
    private static let minFreeBytes: Int64 = 2 * 1024 * 1024 * 1024
    static let workerTimeout: TimeInterval = 60

    static func run(includeWorker: Bool = true) -> [String] {
        var failures: [String] = []

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            failures.append("microphone access denied: enable GhostNotes in System Settings → Privacy & Security → Microphone")
        default:
            break  // notDetermined: the prompt appears on the first recording
        }

        if let free = Paths.freeBytes(at: FileManager.default.homeDirectoryForCurrentUser), free < minFreeBytes {
            failures.append(String(format: "low disk space: %.1f GB free (recordings need about 0.7 GB per hour)", Double(free) / 1_073_741_824))
        }

        let config: AppConfig
        do {
            config = try AppConfig.load()
        } catch {
            failures.append("config.yaml: \(error)")
            return failures
        }
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: config.meetingsDir.path, isDirectory: &isDir) || !isDir.boolValue {
            failures.append("meetings folder does not exist: \(config.meetingsDir.path)")
        } else if !FileManager.default.isWritableFile(atPath: config.meetingsDir.path) {
            failures.append("meetings folder is not writable: \(config.meetingsDir.path)")
        }
        if includeWorker, let workerFailure = checkWorker(workerDir: config.workerDir) {
            failures.append(workerFailure)
        }
        return failures
    }

    /// Runs `ghostnotes-worker preflight`. The first run after a reboot can take a while (cold
    /// imports), hence the generous timeout.
    private static func checkWorker(workerDir: URL) -> String? {
        guard let uv = WorkerQueue.uvPath() else { return "\(WorkerQueueError.uvMissing)" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: uv)
        process.arguments = ["run", "--project", workerDir.path, "ghostnotes-worker", "preflight"]
        process.environment = WorkerQueue.workerEnvironment()
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        process.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return "worker check failed to launch: \(error)"
        }
        // Drain output while waiting so a chatty first run can't block on a full pipe.
        var output = Data()
        let reader = DispatchQueue(label: "io.github.ritvikdayal.ghostnotes.preflight")
        reader.async { output = out.fileHandleForReading.readDataToEndOfFile() }
        if done.wait(timeout: .now() + workerTimeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            return "worker check timed out after \(Int(workerTimeout)) s"
        }
        reader.sync {}
        if process.terminationStatus != 0 {
            let text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lastLine = text.split(separator: "\n").last.map(String.init) ?? ""
            return lastLine.isEmpty ? "worker check exited \(process.terminationStatus)" : "worker: \(lastLine)"
        }
        return nil
    }
}
