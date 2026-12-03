import Foundation

/// Append-only file logger → ~/Library/Logs/GhostNotes/app.log (also echoes to stderr).
enum Log {
    private static let queue = DispatchQueue(label: "io.github.ritvikdayal.ghostnotes.log")
    private static let handle: FileHandle? = {
        let url = Paths.logsDir.appendingPathComponent("app.log")
        rotate(url)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? h.seekToEnd()
        return h
    }()

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func info(_ msg: String) { write("INFO", msg) }
    static func error(_ msg: String) { write("ERROR", msg) }

    /// Keeps one previous generation once a log passes `maxBytes`; called before a log is opened.
    static func rotate(_ url: URL, maxBytes: Int = 5_000_000) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes else { return }
        let old = url.appendingPathExtension("1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: url, to: old)
    }

    private static func write(_ level: String, _ msg: String) {
        let line = "\(fmt.string(from: Date())) [\(level)] \(msg)\n"
        queue.async {
            FileHandle.standardError.write(Data(line.utf8))
            try? handle?.write(contentsOf: Data(line.utf8))
        }
    }
}
