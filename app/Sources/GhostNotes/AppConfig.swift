import Foundation

enum AppConfigError: Error, CustomStringConvertible {
    case fileMissing(String)
    case keyMissing(String)

    var description: String {
        switch self {
        case .fileMissing(let path): return "config.yaml not found at \(path)"
        case .keyMissing(let key): return "config.yaml missing required key: \(key)"
        }
    }
}

/// Reads the same `config.yaml` the worker reads. Only flat top-level `key: value` lines matter
/// here; lists and nested keys belong to the worker and are skipped.
struct AppConfig {
    let vaultPath: URL
    let meetingsFolder: String
    let workerDir: URL
    var silencePromptSeconds: TimeInterval = 120
    var silenceAutoStopSeconds: TimeInterval = 600
    var silenceThresholdDB: Double = -42
    var detectMeetings = true
    var createNoteAtStart = true
    /// Pictures of the meeting window's key moments (slides, shared documents) in the note.
    var screenshots = true
    /// Days to keep a processed meeting's audio; 0 keeps it forever.
    var keepAudioDays = 0

    var meetingsDir: URL { vaultPath.appendingPathComponent(meetingsFolder, isDirectory: true) }

    static func load(from url: URL = Paths.configFile) throws -> AppConfig {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw AppConfigError.fileMissing(url.path)
        }
        return try from(values: parse(text))
    }

    static func from(values: [String: String]) throws -> AppConfig {
        guard let vault = values["vault_path"] else { throw AppConfigError.keyMissing("vault_path") }
        guard let folder = values["meetings_folder"] else { throw AppConfigError.keyMissing("meetings_folder") }
        guard let worker = values["worker_dir"] else { throw AppConfigError.keyMissing("worker_dir") }
        var cfg = AppConfig(
            vaultPath: URL(fileURLWithPath: vault, isDirectory: true),
            meetingsFolder: folder,
            workerDir: URL(fileURLWithPath: worker, isDirectory: true)
        )
        if let v = values["silence_prompt_seconds"].flatMap(Double.init), v > 0 { cfg.silencePromptSeconds = v }
        if let v = values["silence_autostop_seconds"].flatMap(Double.init), v > 0 { cfg.silenceAutoStopSeconds = v }
        if let v = values["silence_threshold_db"].flatMap(Double.init) { cfg.silenceThresholdDB = v }
        if let v = values["detect_meetings"] { cfg.detectMeetings = !isOff(v) }
        if let v = values["create_note_at_start"] { cfg.createNoteAtStart = !isOff(v) }
        if let v = values["screenshots"] { cfg.screenshots = !isOff(v) }
        if let v = values["keep_audio_days"].flatMap(Int.init), v >= 0 { cfg.keepAudioDays = v }
        return cfg
    }

    private static func isOff(_ v: String) -> Bool { ["false", "no", "off", "0"].contains(v.lowercased()) }

    /// Top-level `key: value` pairs. Values may be double-quoted, single-quoted (a `#` inside quotes
    /// is kept) or bare (a trailing ` # comment` is dropped). Indented, list and flow-collection
    /// values are skipped.
    static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            guard let first = raw.first, !first.isWhitespace, first != "#", first != "-" else { continue }
            guard let colon = raw.firstIndex(of: ":") else { continue }
            let key = raw[..<colon].trimmingCharacters(in: .whitespaces)
            let rest = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, let q = rest.first else { continue }
            if q == "\"" || q == "'" {
                let body = rest.dropFirst()
                guard let close = body.firstIndex(of: q) else { continue }
                result[key] = String(body[..<close])
            } else {
                var value = rest
                if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
                value = value.trimmingCharacters(in: .whitespaces)
                if value.isEmpty || value.hasPrefix("[") || value.hasPrefix("{") { continue }
                result[key] = value
            }
        }
        return result
    }
}
