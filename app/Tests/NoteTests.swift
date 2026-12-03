import Foundation

func runNoteTests() {
    test("note opened at the start") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        let meetings = vault.appendingPathComponent("Meetings")
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let workspaces = root.appendingPathComponent("meetings")
        let (s, start) = try makeTestSession(root.appendingPathComponent("sessions"))
        s.setCalendar(CalendarMatch(title: "Design \"review\"", attendees: []))
        let note = try MeetingStore.startNote(for: s, config: testConfig(vault), workspacesDir: workspaces)
        check(note.lastPathComponent == "Design review.md", "named after the event: \(note.lastPathComponent)")
        let text = try String(contentsOf: note, encoding: .utf8)
        check(text.contains("## My notes") && text.contains("title: \"Design review\""), "has frontmatter and a My notes section")
        check(MeetingStore.noteHasNoOwnNotes(note), "empty My notes detected")
        try MeetingStore.appendNote("  ask Maya about the API  ", to: note, elapsed: 3725)
        check((try String(contentsOf: note, encoding: .utf8)).hasSuffix("- 01:02:05 ask Maya about the API\n"), "timestamped line appended")
        check(!MeetingStore.noteHasNoOwnNotes(note), "own notes detected")
        check(MeetingStore.defaultName(for: s) == "Design review", "the dialog defaults to the note's name")

        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        let m = try Merger.merge(s)
        let kept = try MeetingStore.handoff(session: s, merged: m, rawName: "Design review", config: testConfig(vault), workspacesDir: workspaces)
        check(kept.notePath?.path == note.path, "same name keeps the same note")

        let (t, start2) = try makeTestSession(root.appendingPathComponent("sessions2"))
        let first = try MeetingStore.startNote(for: t, config: testConfig(vault), workspacesDir: workspaces)
        try MeetingStore.appendNote("typed during the call", to: first, elapsed: 10)
        try writeLeg(t, leg: "mic", value: 0.1, seconds: 1.0, at: start2)
        let renamed = try MeetingStore.handoff(session: t, merged: try Merger.merge(t), rawName: "Vendor call",
                                               config: testConfig(vault), workspacesDir: workspaces)
        check(renamed.notePath?.lastPathComponent == "Vendor call.md", "renamed note")
        check(!FileManager.default.fileExists(atPath: first.path), "old name gone")
        let moved = (try? String(contentsOf: renamed.notePath!, encoding: .utf8)) ?? ""
        check(moved.contains("typed during the call"), "notes typed during the meeting move with it")
    }
    test("audio archive") {
        let ws = tempDir()
        defer { try? FileManager.default.removeItem(at: ws) }
        let (s, start) = try makeTestSession(ws.appendingPathComponent("s"))
        try writeLeg(s, leg: "system", value: 0.3, seconds: 2.0, at: start)
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 2.0, at: start)
        let m = try Merger.merge(s)
        try FileManager.default.moveItem(at: m.url, to: Archiver.wav(ws))
        let wavSize = (try FileManager.default.attributesOfItem(atPath: Archiver.wav(ws).path)[.size] as? Int) ?? 0
        try Archiver.compress(ws)
        let fm = FileManager.default
        check(!fm.fileExists(atPath: Archiver.wav(ws).path) && fm.fileExists(atPath: Archiver.m4a(ws).path), "WAV replaced by AAC")
        let aacSize = (try fm.attributesOfItem(atPath: Archiver.m4a(ws).path)[.size] as? Int) ?? 0
        check(aacSize * 5 < wavSize, "much smaller: \(aacSize) vs \(wavSize)")
        let rec = MeetingRecord(dir: ws, name: "x", stage: "done", error: nil, notePath: nil, recordedAt: start)
        check(rec.hasAudio, "compressed audio still counts as audio")
        try Archiver.restoreWAV(ws)
        let (l, r) = try readStereo(Archiver.wav(ws))
        check(l.count > 90_000 && abs(l[48_000] - 0.3) < 0.05 && abs(r[48_000] - 0.1) < 0.05, "restored WAV keeps both channels")
        var removed: [String] = []
        Archiver.applyRetention(days: 30, records: [rec], now: start.addingTimeInterval(31 * 86_400)) { removed.append($0.lastPathComponent) }
        check(removed.sorted() == ["recording.m4a", "recording.wav"], "retention removes old audio: \(removed)")
        removed = []
        Archiver.applyRetention(days: 30, records: [rec], now: start.addingTimeInterval(29 * 86_400)) { removed.append($0.lastPathComponent) }
        Archiver.applyRetention(days: 0, records: [rec], now: start.addingTimeInterval(999 * 86_400)) { removed.append($0.lastPathComponent) }
        check(removed.isEmpty, "recent audio, or keep forever, is left alone")
        let cfg = try AppConfig.from(values: ["vault_path": "/v", "meetings_folder": "m", "worker_dir": "/w",
                                              "keep_audio_days": "45", "create_note_at_start": "false", "detect_meetings": "no"])
        check(cfg.keepAudioDays == 45 && !cfg.createNoteAtStart && !cfg.detectMeetings, "config switches")
    }
}
