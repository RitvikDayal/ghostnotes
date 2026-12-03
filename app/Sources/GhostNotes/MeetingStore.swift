import Foundation

/// A saved meeting's workspace (`Application Support/GhostNotes/meetings/<id>/`), read from its status.json.
struct MeetingRecord {
    let dir: URL
    let name: String
    let stage: String
    let error: String?
    let notePath: URL?
    let recordedAt: Date?
    var hasAudio: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("recording.wav").path)
            || fm.fileExists(atPath: dir.appendingPathComponent(Archiver.compressedName).path)
    }
    var isFinished: Bool { stage == "done" || stage == "error" }
}

enum MeetingStoreError: Error, CustomStringConvertible {
    case createFailed(String)
    case moveFailed(String)
    case statusWriteFailed(String)

    var description: String {
        switch self {
        case .createFailed(let m): return "could not create the meeting folder: \(m)"
        case .moveFailed(let m): return "could not move the recording into the meeting folder: \(m)"
        case .statusWriteFailed(let m): return "could not write status.json: \(m)"
        }
    }
}

/// Hand-off from a finished recording to a meeting workspace the worker processes, plus the
/// naming rules for workspaces and notes. Keys written to status.json follow docs/architecture.md.
enum MeetingStore {
    static let localISO: DateFormatter = formatter("yyyy-MM-dd'T'HH:mm:ss")
    private static let defaultNameFormatter = formatter("yyyy-MM-dd-HHmm")

    private static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = pattern
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }

    static func defaultName(startedAt: Date) -> String { "meeting-\(defaultNameFormatter.string(from: startedAt))" }

    /// The note started with the recording, else the calendar event's title, else `meeting-<date-time>`.
    static func defaultName(for session: RecordingSession) -> String {
        if let note = session.info.notePath {
            return URL(fileURLWithPath: note).deletingPathExtension().lastPathComponent
        }
        if let title = session.info.calendar?.title, !title.isEmpty {
            return sanitizeMeetingName(title, startedAt: session.info.startedAt)
        }
        return defaultName(startedAt: session.info.startedAt)
    }

    /// Removes characters that break paths, YAML frontmatter or Obsidian links, trims, drops leading
    /// dots and falls back to the default name when nothing is left.
    static func sanitizeMeetingName(_ raw: String, startedAt: Date = Date()) -> String {
        let banned = CharacterSet(charactersIn: "/\\:\"#|[]^*?<>").union(.controlCharacters).union(.newlines)
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.map { banned.contains($0) ? " " : $0 }))
        name = name.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = defaultName(startedAt: startedAt) }
        return clampToUtf8Bytes(name, maxBytes: 180)
    }

    /// Truncates without splitting a multi-byte character, so long pasted names never hit ENAMETOOLONG.
    static func clampToUtf8Bytes(_ s: String, maxBytes: Int) -> String {
        guard s.utf8.count > maxBytes else { return s }
        var result = ""
        var bytes = 0
        for ch in s {
            let n = String(ch).utf8.count
            if bytes + n > maxBytes { break }
            result.append(ch)
            bytes += n
        }
        return result
    }

    /// A note name not used by an existing `<name>.md` or `<name>/` in the vault meetings folder, nor
    /// reserved by a meeting still being processed (whose note does not exist yet).
    static func uniqueNoteName(_ name: String, in meetingsDir: URL, reserved: Set<String> = []) -> String {
        let fm = FileManager.default
        func taken(_ n: String) -> Bool {
            let note = meetingsDir.appendingPathComponent("\(n).md")
            return reserved.contains(note.standardizedFileURL.path)
                || fm.fileExists(atPath: note.path)
                || fm.fileExists(atPath: meetingsDir.appendingPathComponent(n, isDirectory: true).path)
        }
        if !taken(name) { return name }
        var i = 2
        while taken("\(name)-\(i)") { i += 1 }
        return "\(name)-\(i)"
    }

    /// `YYYY-MM-DD-HHmm-<slug>`, unique inside `workspacesDir`.
    static func workspaceID(name: String, startedAt: Date, in workspacesDir: URL) -> String {
        let slugChars = name.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let slug = String(slugChars).split(separator: "-").joined(separator: "-")
        let base = "\(defaultNameFormatter.string(from: startedAt))-\(String(slug.prefix(60)))"
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        var id = base
        var i = 2
        while FileManager.default.fileExists(atPath: workspacesDir.appendingPathComponent(id).path) {
            id = "\(base)-\(i)"
            i += 1
        }
        return id
    }

    /// Moves the merged recording into a new workspace and writes its initial status.json.
    /// The session folder is removed only after all of that succeeded.
    @discardableResult
    static func handoff(session: RecordingSession, merged: MergeResult, rawName: String, config: AppConfig,
                        workspacesDir: URL = Paths.workspacesDir, now: Date = Date()) throws -> MeetingRecord {
        let fm = FileManager.default
        let startedAt = session.info.startedAt
        let wanted = sanitizeMeetingName(rawName, startedAt: startedAt)
        let reserved = reservedNotePaths(workspacesDir)
        // The note opened at the start is used only while it is still there and no other meeting has
        // claimed that path (it may have been renamed in Obsidian and the name reused since).
        let started = session.info.notePath.map { URL(fileURLWithPath: $0) }
            .flatMap { ownsNote($0, sessionID: session.id) && !reserved.contains($0.standardizedFileURL.path) ? $0 : nil }
        var notePath: URL
        if let started, started.deletingPathExtension().lastPathComponent == wanted {
            notePath = started
        } else {
            let unique = uniqueNoteName(wanted, in: config.meetingsDir, reserved: reserved)
            notePath = config.meetingsDir.appendingPathComponent("\(unique).md")
            // Renamed in the dialog: carry the notes typed during the meeting over to the new name.
            if let started {
                if (try? fm.moveItem(at: started, to: notePath)) == nil { notePath = started }
            }
        }
        if notePath.path != session.info.notePath { session.setNotePath(notePath) }
        let noteName = notePath.deletingPathExtension().lastPathComponent
        let id = workspaceID(name: noteName, startedAt: startedAt, in: workspacesDir)
        let ws = workspacesDir.appendingPathComponent(id, isDirectory: true)
        do {
            try fm.createDirectory(at: ws, withIntermediateDirectories: true)
        } catch {
            throw MeetingStoreError.createFailed("\(error)")
        }
        do {
            try fm.moveItem(at: merged.url, to: ws.appendingPathComponent("recording.wav"))
        } catch {
            try? fm.removeItem(at: ws)
            throw MeetingStoreError.moveFailed("\(error)")
        }
        var status: [String: Any] = [
            "meeting": noteName,
            "created": localISO.string(from: now),
            "stage": "split",
            "completed": [String](),
            "error": NSNull(),
            "degraded": [String](),
            "timings": [String: Double](),
            "recorded_at": localISO.string(from: startedAt),
            "duration_s": merged.duration,
            "note_path": notePath.path,
        ]
        if let cal = session.info.calendar {
            status["calendar_title"] = cal.title
            status["attendees"] = cal.attendees
        }
        do {
            try writeStatus(status, to: ws)
        } catch {
            // Put the audio back so the session stays recoverable.
            try? fm.moveItem(at: ws.appendingPathComponent("recording.wav"), to: merged.url)
            try? fm.removeItem(at: ws)
            throw error
        }
        if !merged.skipped.isEmpty {
            // Unreadable segments are kept with the meeting, not deleted with the session.
            let keep = ws.appendingPathComponent("unmerged", isDirectory: true)
            try? fm.createDirectory(at: keep, withIntermediateDirectories: true)
            for file in merged.skipped {
                try? fm.moveItem(at: session.dir.appendingPathComponent(file), to: keep.appendingPathComponent(file))
            }
        }
        let moments = session.dir.appendingPathComponent(MomentCapture.folder, isDirectory: true)
        if fm.fileExists(atPath: moments.path) {
            try? fm.moveItem(at: moments, to: ws.appendingPathComponent(MomentCapture.folder, isDirectory: true))
        }
        try? fm.removeItem(at: session.dir)
        Log.info("handed off \(session.id) → \(ws.lastPathComponent), note \(notePath.lastPathComponent)")
        return MeetingRecord(dir: ws, name: noteName, stage: "split", error: nil, notePath: notePath, recordedAt: startedAt)
    }

    static func reservedNotePaths(_ workspacesDir: URL = Paths.workspacesDir) -> Set<String> {
        Set(list(in: workspacesDir).compactMap { $0.notePath?.standardizedFileURL.path })
    }

    private static let dayFormatter = formatter("yyyy-MM-dd")
    private static let timeFormatter = formatter("HH:mm")
    static let mySection = "## My notes"

    /// Creates the meeting's note when recording starts, so notes can be typed during the meeting.
    /// The worker later fills in summary and transcript and keeps the "My notes" section word for word.
    static func startNote(for session: RecordingSession, config: AppConfig, workspacesDir: URL = Paths.workspacesDir) throws -> URL {
        let name = uniqueNoteName(defaultName(for: session), in: config.meetingsDir, reserved: reservedNotePaths(workspacesDir))
        let note = config.meetingsDir.appendingPathComponent("\(name).md")
        let start = session.info.startedAt
        let quotedTitle = String(data: try JSONSerialization.data(withJSONObject: name, options: .fragmentsAllowed), encoding: .utf8) ?? "\"\(name)\""
        let text = """
        ---
        title: \(quotedTitle)
        date: \(dayFormatter.string(from: start))
        type: meeting
        tags: [meeting]
        \(ownerLine(session.id))
        ---

        # \(name)

        > Recording started at \(timeFormatter.string(from: start)). GhostNotes adds the summary and transcript when the meeting ends; anything under My notes is kept.

        \(mySection)


        """
        try text.write(to: note, atomically: true, encoding: .utf8)
        session.setNotePath(note)
        return note
    }

    /// Appends a timestamped line to the note's My notes section (the last section while recording).
    static func appendNote(_ line: String, to note: URL, elapsed: TimeInterval) throws {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let s = Int(elapsed)
        let stamp = String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
        let handle = try FileHandle(forWritingTo: note)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("- \(stamp) \(trimmed)\n".utf8))
    }

    /// True when the note's My notes section has no text, i.e. it was never written in.
    /// Marks the note GhostNotes started for a recording, so a file later put at the same path (the note
    /// renamed in Obsidian and the name reused) is never taken for it.
    static func ownerLine(_ sessionID: String) -> String { "ghostnotes: \"\(sessionID)\"" }

    static func ownsNote(_ note: URL, sessionID: String) -> Bool {
        guard let text = try? String(contentsOf: note, encoding: .utf8) else { return false }
        // Obsidian may rewrite the property without quotes when any property is edited.
        let accepted: Set<String> = [ownerLine(sessionID), "ghostnotes: \(sessionID)", "ghostnotes: '\(sessionID)'"]
        return text.components(separatedBy: "\n").contains { accepted.contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func noteHasNoOwnNotes(_ note: URL) -> Bool {
        guard let text = try? String(contentsOf: note, encoding: .utf8), let r = text.range(of: mySection) else { return false }
        return text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func writeStatus(_ status: [String: Any], to ws: URL) throws {
        do {
            let data = try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: ws.appendingPathComponent("status.json"), options: .atomic)
        } catch {
            throw MeetingStoreError.statusWriteFailed("\(error)")
        }
    }

    static func readStatus(_ ws: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: ws.appendingPathComponent("status.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func record(_ ws: URL) -> MeetingRecord? {
        guard let s = readStatus(ws), let stage = s["stage"] as? String else { return nil }
        return MeetingRecord(dir: ws,
                             name: (s["meeting"] as? String) ?? ws.lastPathComponent,
                             stage: stage,
                             error: s["error"] as? String,
                             notePath: (s["note_path"] as? String).map { URL(fileURLWithPath: $0) },
                             recordedAt: (s["recorded_at"] as? String).flatMap { localISO.date(from: $0) })
    }

    /// Workspaces newest first.
    static func list(in workspacesDir: URL = Paths.workspacesDir) -> [MeetingRecord] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: workspacesDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap(record).sorted { ($0.recordedAt ?? .distantPast) > ($1.recordedAt ?? .distantPast) }
    }

    /// Clears progress so the worker runs every stage again. Needs the recording to still exist.
    static func resetForReprocess(_ ws: URL) throws {
        guard var s = readStatus(ws) else { throw MeetingStoreError.statusWriteFailed("no readable status.json") }
        s["stage"] = "split"
        s["completed"] = [String]()
        s["error"] = NSNull()
        s["degraded"] = [String]()
        s["timings"] = [String: Double]()
        try writeStatus(s, to: ws)
    }

    /// Marks every stage but the last as done, so the worker only rewrites the note: speaker names
    /// fixed in the note's frontmatter take effect without transcribing again.
    static func resetForRerender(_ ws: URL) throws {
        guard var s = readStatus(ws) else { throw MeetingStoreError.statusWriteFailed("no readable status.json") }
        s["stage"] = "format"
        s["completed"] = ["split", "asr", "diarize", "merge", "summarize"]
        s["error"] = NSNull()
        try writeStatus(s, to: ws)
    }

    /// Records a worker that died without writing its own error, so it is not resumed on every launch.
    static func markError(_ ws: URL, message: String) {
        guard var s = readStatus(ws), (s["stage"] as? String) != "done" else { return }
        s["stage"] = "error"
        s["error"] = message
        try? writeStatus(s, to: ws)
    }
}
