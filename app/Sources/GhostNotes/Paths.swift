import Foundation

/// Where GhostNotes keeps its own files. `GHOSTNOTES_HOME` moves everything (tests, self-test)
/// so they never touch real recordings or logs.
enum Paths {
    static let supportDir: URL = {
        if let override = ProcessInfo.processInfo.environment["GHOSTNOTES_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/GhostNotes", isDirectory: true)
    }()

    /// The worker reads the same file. GHOSTNOTES_CONFIG (passed on to the worker) points end-to-end
    /// tests at a throwaway vault.
    static let configFile: URL = {
        if let override = ProcessInfo.processInfo.environment["GHOSTNOTES_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/GhostNotes/config.yaml")
    }()

    /// One folder per recording while it is being captured and until it is handed off.
    static var sessionsDir: URL { supportDir.appendingPathComponent("sessions", isDirectory: true) }

    /// One folder per saved meeting: audio, status.json and worker outputs. Only the note goes to the vault.
    static var workspacesDir: URL { supportDir.appendingPathComponent("meetings", isDirectory: true) }

    static let logsDir: URL = {
        if ProcessInfo.processInfo.environment["GHOSTNOTES_HOME"] != nil {
            return supportDir.appendingPathComponent("Logs", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/GhostNotes", isDirectory: true)
    }()

    /// Free space on the volume holding `url`, preferring the figure that counts purgeable space.
    static func freeBytes(at url: URL) -> Int64? {
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let c = v.volumeAvailableCapacityForImportantUsage {
            return c
        }
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]), let c = v.volumeAvailableCapacity {
            return Int64(c)
        }
        return nil
    }
}
