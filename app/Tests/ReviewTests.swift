import AVFoundation
import Foundation

func runReviewTests() {
    test("calendar prefers the meeting in progress and the user's own") {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func ev(_ title: String, _ s: Double, _ e: Double, attending: Bool = true) -> CalendarLookup.Candidate {
            .init(title: title, start: t.addingTimeInterval(s * 60), end: t.addingTimeInterval(e * 60), declined: false, attending: attending)
        }
        check(CalendarLookup.pick([ev("9:00 sync", -52, 8), ev("10:00 review", 8, 38)], at: t) == 0,
              "at 9:52 the 9:00 meeting wins over the 10:00 one")
        check(CalendarLookup.pick([ev("Team calendar event", -5, 25, attending: false), ev("My 1:1", -2, 28)], at: t) == 1,
              "an event the user attends wins over a shared-calendar one")
    }
    test("a started note that was renamed away or claimed is not reused") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
        let workspaces = root.appendingPathComponent("meetings")
        // A recording saved for later started "Standup.md"; the user renamed that note in Obsidian.
        let (old, start) = try makeTestSession(root.appendingPathComponent("s1"))
        old.setCalendar(CalendarMatch(title: "Standup", attendees: []))
        let oldNote = try MeetingStore.startNote(for: old, config: testConfig(vault), workspacesDir: workspaces)
        check(oldNote.lastPathComponent == "Standup.md", "old recording started Standup.md")
        try FileManager.default.moveItem(at: oldNote, to: vault.appendingPathComponent("Meetings/Renamed.md"))
        // Tomorrow's meeting takes the free name "Standup.md" and is handed off first.
        let (today, start2) = try makeTestSession(root.appendingPathComponent("s2"))
        today.setCalendar(CalendarMatch(title: "Standup", attendees: []))
        let todayNote = try MeetingStore.startNote(for: today, config: testConfig(vault), workspacesDir: workspaces)
        check(todayNote.lastPathComponent == "Standup.md", "today's note: \(todayNote.lastPathComponent)")
        try writeLeg(today, leg: "mic", value: 0.1, seconds: 1, at: start2)
        _ = try MeetingStore.handoff(session: today, merged: try Merger.merge(today), rawName: "Standup",
                                     config: testConfig(vault), workspacesDir: workspaces)
        // Saving the old recording under its default name must not write into today's note.
        try writeLeg(old, leg: "mic", value: 0.1, seconds: 1, at: start)
        let rec = try MeetingStore.handoff(session: old, merged: try Merger.merge(old), rawName: "Standup",
                                           config: testConfig(vault), workspacesDir: workspaces)
        check(rec.notePath?.lastPathComponent == "Standup-2.md", "old recording gets its own note: \(rec.notePath?.lastPathComponent ?? "nil")")
    }
    test("a document put at a started note's old path is never taken for the note") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        let meetings = vault.appendingPathComponent("Meetings")
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let workspaces = root.appendingPathComponent("meetings")
        let (s, start) = try makeTestSession(root.appendingPathComponent("s"))
        s.setCalendar(CalendarMatch(title: "Planning", attendees: []))
        let started = try MeetingStore.startNote(for: s, config: testConfig(vault), workspacesDir: workspaces)
        check(MeetingStore.ownsNote(started, sessionID: s.id), "the started note carries its recording's mark")
        // The user renames the note in Obsidian, then writes an unrelated document under the old name.
        try FileManager.default.moveItem(at: started, to: meetings.appendingPathComponent("Planning (mine).md"))
        try "# Planning\n\nmy own document\n".write(to: started, atomically: true, encoding: .utf8)
        check(!MeetingStore.ownsNote(started, sessionID: s.id), "the document has no mark")
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1, at: start)
        let rec = try MeetingStore.handoff(session: s, merged: try Merger.merge(s), rawName: "Planning",
                                           config: testConfig(vault), workspacesDir: workspaces)
        check(rec.notePath?.lastPathComponent == "Planning-2.md", "the meeting gets its own note: \(rec.notePath?.lastPathComponent ?? "nil")")
        check((try String(contentsOf: started, encoding: .utf8)).contains("my own document"), "the document is untouched")
    }
    test("a failed write leaves room for the audio it lost") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try LegWriter(url: dir.appendingPathComponent("leg.caf"), label: "t")
        var errors = 0
        w.onWriteError = { _ in errors += 1 }
        w.queue.sync {
            w.write(tone(48_000), hostSeconds: 100)  // 0-1 s
            w.simulateWriteFailure = true
            w.write(tone(48_000), hostSeconds: 101)  // 1-2 s lost: disk full for a moment
            w.simulateWriteFailure = false
            w.write(tone(48_000), hostSeconds: 102)  // 2-3 s: must still land at 2 s
        }
        w.close()
        let f = try AVAudioFile(forReading: dir.appendingPathComponent("leg.caf"))
        check(errors == 1, "the failure is reported once")
        check(Int(f.length) == 144_000 && w.framesFilled == 48_000, "the lost second is silence and later audio keeps its place: \(f.length)")
    }
    test("a full disk does not make every buffer retry the whole gap") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try LegWriter(url: dir.appendingPathComponent("leg.caf"), label: "t")
        w.queue.sync {
            w.write(tone(4_800), hostSeconds: 100)
            w.simulateWriteFailure = true
            for i in 1...20 { w.write(tone(4_800), hostSeconds: 100 + Double(i)) }  // 20 s of a full disk
            w.simulateWriteFailure = false
            w.write(tone(4_800), hostSeconds: 121)
        }
        w.close()
        check(w.failedWrites <= 40, "at most one silence attempt and the buffer per sample: \(w.failedWrites)")
        let f = try AVAudioFile(forReading: dir.appendingPathComponent("leg.caf"))
        check(Int(f.length) == 21 * 48_000 + 4_800, "once writes work the gap is filled and the last buffer lands 21 s in: \(f.length)")
    }
    test("the started note's mark survives Obsidian rewriting its properties") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let note = dir.appendingPathComponent("n.md")
        for line in ["ghostnotes: \"20261126-131406\"", "ghostnotes: 20261126-131406", "ghostnotes: '20261126-131406'"] {
            try "---\ntitle: x\n\(line)\n---\n".write(to: note, atomically: true, encoding: .utf8)
            check(MeetingStore.ownsNote(note, sessionID: "20261126-131406"), "accepted: \(line)")
        }
        try "---\nghostnotes: 20261126-131407\n---\n".write(to: note, atomically: true, encoding: .utf8)
        check(!MeetingStore.ownsNote(note, sessionID: "20261126-131406"), "another recording's mark is not")
    }
    test("merge uses the snapshot it was given") {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (s, start) = try makeTestSession(parent)
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        let snapshot = s.info
        try writeLeg(s, leg: "system", value: 0.4, seconds: 3.0, at: start)  // added after the snapshot
        let m = try Merger.merge(s, info: snapshot)
        check(m.frames == 48_000 && m.systemPeak == 0, "later changes do not leak into a merge in progress")
    }
    test("a bad timestamp jump re-anchors instead of writing hours of silence") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try LegWriter(url: dir.appendingPathComponent("leg.caf"), label: "t")
        w.queue.sync {
            w.write(tone(48_000), hostSeconds: 100)
            w.write(tone(48_000), hostSeconds: 100 + 3 * 3600)  // 3 h later: not real audio loss
            w.write(tone(48_000), hostSeconds: 102 + 3 * 3600)  // and the clock continues from there
        }
        w.close()
        check(w.framesFilled == 48_000, "only the 1 s after the jump is filled: \(w.framesFilled)")
        check(w.framesWritten == 48_000 * 4, "written: \(w.framesWritten)")
    }
    test("two compressions of one meeting cannot destroy its audio") {
        let ws = tempDir()
        defer { try? FileManager.default.removeItem(at: ws) }
        let (s, start) = try makeTestSession(ws.appendingPathComponent("s"))
        try writeLeg(s, leg: "mic", value: 0.2, seconds: 3.0, at: start)
        try FileManager.default.moveItem(at: try Merger.merge(s).url, to: Archiver.wav(ws))
        let group = DispatchGroup()
        var errors = 0
        for _ in 0..<2 {
            group.enter()
            Archiver.queue.async {
                do { try Archiver.compress(ws) } catch { errors += 1 }
                group.leave()
            }
        }
        group.wait()
        let fm = FileManager.default
        check(errors == 0 && fm.fileExists(atPath: Archiver.m4a(ws).path), "AAC present")
        let f = try AVAudioFile(forReading: Archiver.m4a(ws))
        check(abs(Double(f.length) / f.fileFormat.sampleRate - 3.0) < 0.2, "AAC holds the whole recording")
        let leftovers = (try fm.contentsOfDirectory(atPath: ws.path)).filter { $0.hasPrefix("recording-") }
        check(leftovers.isEmpty, "no temp files left: \(leftovers)")
    }
}
