import AVFoundation
import Foundation

/// Writes a constant-value leg segment through the real LegWriter.
func writeLeg(_ session: RecordingSession, leg: String, value: Float, seconds: Double, at offsetDate: Date) throws {
    let file = session.nextSegmentFile(leg: leg)
    let w = try LegWriter(url: session.dir.appendingPathComponent(file), label: "test")
    let frames = Int(seconds * 48_000)
    let buf = AVAudioPCMBuffer(pcmFormat: LegWriter.format, frameCapacity: AVAudioFrameCount(frames))!
    buf.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { buf.floatChannelData![0][i] = value }
    w.queue.sync { w.write(buf, hostSeconds: nil) }
    w.close()
    session.addSegment(leg: leg, file: file, at: offsetDate)
}

func readStereo(_ url: URL) throws -> (left: [Float], right: [Float]) {
    let f = try AVAudioFile(forReading: url)
    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: buf)
    let n = Int(buf.frameLength)
    return (Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: n)),
            Array(UnsafeBufferPointer(start: buf.floatChannelData![1], count: n)))
}

func near(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 0.001 }

func tone(_ frames: Int, value: Float = 0.3) -> AVAudioPCMBuffer {
    let b = AVAudioPCMBuffer(pcmFormat: LegWriter.format, frameCapacity: AVAudioFrameCount(frames))!
    b.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { b.floatChannelData![0][i] = value }
    return b
}

func makeTestSession(_ parent: URL) throws -> (RecordingSession, Date) {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    return (try RecordingSession.create(in: parent, now: start), start)
}

func runTimelineAndMergeTests() {
    test("timeline placement") {
        check(Timeline.place(offsets: [0, 100, 150], lengths: [50, 80, 10]) == [0, 100, 180], "gap kept, overlap pushed after the previous segment")
        check(Timeline.place(offsets: [], lengths: []) == [], "empty")
    }
    test("merge places segments and keeps channel order") {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (s, start) = try makeTestSession(parent)
        try writeLeg(s, leg: "system", value: 0.5, seconds: 1.0, at: start)
        try writeLeg(s, leg: "mic", value: -0.25, seconds: 0.5, at: start)
        // A route change: the second mic segment opened 2 s in, after a 1.5 s gap.
        try writeLeg(s, leg: "mic", value: 0.25, seconds: 0.5, at: start.addingTimeInterval(2.0))
        let m = try Merger.merge(s)
        check(m.frames == 120_000, "length runs to the end of the last segment: \(m.frames)")
        let (l, r) = try readStereo(m.url)
        guard l.count == 120_000 else { return }  // the length check above already failed
        check(near(l[100], 0.5) && near(l[47_000], 0.5) && near(l[49_000], 0), "LEFT is system audio")
        check(near(r[100], -0.25) && near(r[30_000], 0), "RIGHT is the mic, gap filled with silence")
        check(near(r[96_100], 0.25) && near(r[119_000], 0.25), "second mic segment starts at its offset (2 s)")
        check(m.systemPeak > 0.49, "system peak measured")
    }
    test("segments move to their first real sample") {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (s, start) = try makeTestSession(parent)
        let w = try LegWriter(url: s.dir.appendingPathComponent("system-1.caf"), label: "t")
        check(w.firstSampleHost == nil, "no sample yet")
        var reported: Double?
        w.onFirstSample = { reported = $0 }
        w.queue.sync { w.write(tone(4800), hostSeconds: 500.0) }
        w.close()
        check(w.firstSampleHost == 500.0 && reported == 500.0, "first sample time comes from the host clock")
        s.addSegment(leg: "system", file: "system-1.caf", at: start)
        let hostStart = s.info.hostStart ?? 0
        s.setOffset(file: "system-1.caf", firstSampleHost: hostStart + 2.2)
        check(abs(s.info.segments[0].offset - 2.2) < 0.0001, "offset follows the first sample")
        check(abs((try RecordingSession.load(s.dir)).info.segments[0].offset - 2.2) < 0.0001, "and is persisted at once")
    }
    test("leg writer keeps to the host clock") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try LegWriter(url: dir.appendingPathComponent("leg.caf"), label: "t")
        w.queue.sync {
            w.write(tone(48_000), hostSeconds: 100.0)       // 0-1 s
            w.write(tone(48_000), hostSeconds: 101.5)       // arrives 0.5 s late: gap filled
            w.write(tone(48_000), hostSeconds: 102.3)       // 0.2 s early (clock drift): excess dropped
            w.write(tone(48_000), hostSeconds: 103.31)      // within tolerance: written as is
        }
        w.close()
        check(w.framesFilled == 24_000, "0.5 s of silence filled: \(w.framesFilled)")
        check(w.framesDropped == 9_600, "0.2 s dropped: \(w.framesDropped)")
        check(w.framesWritten == 48_000 * 4 + 24_000 - 9_600, "total stays on the clock: \(w.framesWritten)")
        let f = try AVAudioFile(forReading: dir.appendingPathComponent("leg.caf"))
        check(Int(f.length) == w.framesWritten, "file length matches")
    }
    test("merge trims the silent tail and reports silent system audio") {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (s, start) = try makeTestSession(parent)
        try writeLeg(s, leg: "system", value: 0, seconds: 3.0, at: start)
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 3.0, at: start)
        s.setTrimEnd(1.0)
        let m = try Merger.merge(s)
        check(m.frames == 48_000, "trimmed to 1 s: \(m.frames)")
        check(m.systemPeak == 0, "all-zero system side is detectable")
        let reloaded = try RecordingSession.load(s.dir)
        check(reloaded.info.trimEnd == 1.0 && reloaded.info.segments.count == 2, "session.json persisted")
    }
    test("merge skips a missing segment instead of failing") {
        let parent = tempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (s, start) = try makeTestSession(parent)
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        s.addSegment(leg: "system", file: "system-1.caf", at: start)  // never written
        let m = try Merger.merge(s)
        check(m.frames == 48_000 && m.systemPeak == 0, "mic-only merge")
        var threw = false
        let (empty, _) = try makeTestSession(parent)
        FileManager.default.createFile(atPath: empty.mergedURL.path, contents: Data(count: 44))  // left by an earlier cut-short merge
        do { _ = try Merger.merge(empty) } catch { threw = true }
        check(threw, "a session with no audio fails loudly")
        check(!FileManager.default.fileExists(atPath: empty.mergedURL.path), "a failed merge leaves no recording.wav behind")
    }
}

func testConfig(_ vault: URL) -> AppConfig {
    AppConfig(vaultPath: vault, meetingsFolder: "Meetings", workerDir: URL(fileURLWithPath: "/tmp"))
}

func runMeetingStoreTests() {
    test("handoff writes the contract status.json and removes the session") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: vault.appendingPathComponent("Meetings/Weekly sync.md").path, contents: Data())
        let (s, start) = try makeTestSession(root.appendingPathComponent("sessions"))
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.5, at: start)
        let m = try Merger.merge(s)
        let workspaces = root.appendingPathComponent("meetings")
        let rec = try MeetingStore.handoff(session: s, merged: m, rawName: "Weekly sync", config: testConfig(vault),
                                           workspacesDir: workspaces, now: start.addingTimeInterval(60))
        check(rec.name == "Weekly sync-2", "note name avoids the existing note: \(rec.name)")
        check(!FileManager.default.fileExists(atPath: s.dir.path), "session folder removed after hand-off")
        check(FileManager.default.fileExists(atPath: rec.dir.appendingPathComponent("recording.wav").path), "recording moved")
        let status = MeetingStore.readStatus(rec.dir) ?? [:]
        let keys = Set(status.keys)
        check(keys == ["meeting", "created", "stage", "completed", "error", "degraded", "timings", "recorded_at", "duration_s", "note_path"],
              "status keys match the contract: \(keys.sorted())")
        check(status["note_path"] as? String == vault.appendingPathComponent("Meetings/Weekly sync-2.md").path, "note path in the vault")
        check(status["recorded_at"] as? String == MeetingStore.localISO.string(from: start), "recorded_at is the recording start")
        check(abs((status["duration_s"] as? Double ?? 0) - 1.5) < 0.01, "duration")
        check(status["stage"] as? String == "split" && (status["error"] is NSNull), "initial stage")

        let listed = MeetingStore.list(in: workspaces)
        check(listed.count == 1 && listed[0].name == "Weekly sync-2" && !listed[0].isFinished, "listed")
        MeetingStore.markError(rec.dir, message: "boom")
        check(MeetingStore.record(rec.dir)?.stage == "error", "markError")
        try MeetingStore.resetForReprocess(rec.dir)
        let reset = MeetingStore.readStatus(rec.dir) ?? [:]
        check(reset["stage"] as? String == "split" && (reset["completed"] as? [String]) == [] && reset["note_path"] != nil,
              "reprocess clears progress but keeps the contract fields")
        try MeetingStore.resetForRerender(rec.dir)
        let rerender = MeetingStore.readStatus(rec.dir) ?? [:]
        check(rerender["stage"] as? String == "format"
              && (rerender["completed"] as? [String]) == ["split", "asr", "diarize", "merge", "summarize"],
              "update-note re-runs only the note stage")
        var done = reset
        done["stage"] = "done"
        try MeetingStore.writeStatus(done, to: rec.dir)
        MeetingStore.markError(rec.dir, message: "late")
        check(MeetingStore.record(rec.dir)?.stage == "done", "markError never overwrites done")
    }
    test("queued meetings never share a note, unreadable segments are kept") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
        let workspaces = root.appendingPathComponent("meetings")
        var notes: [String] = []
        for i in 0..<2 {
            let s = try RecordingSession.create(in: root.appendingPathComponent("sessions"), now: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 600))
            try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: s.info.startedAt)
            if i == 1 {
                FileManager.default.createFile(atPath: s.dir.appendingPathComponent("system-1.caf").path, contents: Data(repeating: 9, count: 20_000))
                s.addSegment(leg: "system", file: "system-1.caf", at: s.info.startedAt)
            }
            let m = try Merger.merge(s)
            let rec = try MeetingStore.handoff(session: s, merged: m, rawName: "Standup", config: testConfig(vault), workspacesDir: workspaces)
            notes.append(rec.notePath?.lastPathComponent ?? "")
            if i == 1 {
                check(m.skipped == ["system-1.caf"], "unreadable segment reported: \(m.skipped)")
                check(FileManager.default.fileExists(atPath: rec.dir.appendingPathComponent("unmerged/system-1.caf").path), "and kept with the meeting")
            }
        }
        check(notes == ["Standup.md", "Standup-2.md"], "second meeting gets its own note before the first is written: \(notes)")
    }
    test("failed handoff keeps the recording recoverable") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (s, start) = try makeTestSession(root.appendingPathComponent("sessions"))
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        let m = try Merger.merge(s)
        let blocker = root.appendingPathComponent("meetings")
        FileManager.default.createFile(atPath: blocker.path, contents: Data())  // a file where the folder should be
        var threw = false
        do {
            try MeetingStore.handoff(session: s, merged: m, rawName: "x", config: testConfig(root), workspacesDir: blocker)
        } catch { threw = true }
        check(threw, "hand-off fails")
        check(FileManager.default.fileExists(atPath: s.mergedURL.path), "merged recording still in the session")
        check(Recovery.unsavedSessions(in: root.appendingPathComponent("sessions")).count == 1, "listed as unsaved")
    }
}

func runRecoveryTests() {
    test("recovery") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions")
        let (a, start) = try makeTestSession(sessions)
        try writeLeg(a, leg: "mic", value: 0.1, seconds: 2.0, at: start)
        let b = try RecordingSession.create(in: sessions, now: start.addingTimeInterval(10))
        try writeLeg(b, leg: "system", value: 0.1, seconds: 1.5, at: start.addingTimeInterval(10))
        let empty = try RecordingSession.create(in: sessions, now: start.addingTimeInterval(20))
        let found = Recovery.unsavedSessions(in: sessions, excluding: [b.id])
        check(found.count == 1 && found[0].session.id == a.id, "lists the leftover, skips the active one")
        check(abs(found[0].duration - 2.0) < 0.01, "duration from leg files: \(found[0].duration)")
        check(!FileManager.default.fileExists(atPath: empty.dir.path), "a session with no audio is cleaned up")

        // A merge cut short leaves a header-only recording.wav: the legs still decide, nothing is deleted.
        let partial = try RecordingSession.create(in: sessions, now: start.addingTimeInterval(30))
        try writeLeg(partial, leg: "mic", value: 0.1, seconds: 3.0, at: start.addingTimeInterval(30))
        FileManager.default.createFile(atPath: partial.mergedURL.path, contents: Data(count: 44))
        // An unreadable leg with real bytes in it is listed, not deleted.
        let garbled = try RecordingSession.create(in: sessions, now: start.addingTimeInterval(40))
        FileManager.default.createFile(atPath: garbled.dir.appendingPathComponent("mic-1.caf").path, contents: Data(repeating: 7, count: 20_000))
        garbled.addSegment(leg: "mic", file: "mic-1.caf", at: start.addingTimeInterval(40))
        let again = Recovery.unsavedSessions(in: sessions, excluding: [b.id])
        check(again.contains { $0.session.id == partial.id && abs($0.duration - 3.0) < 0.01 }, "partial merge: duration from the legs")
        check(again.contains { $0.session.id == garbled.id }, "unreadable audio is listed, not deleted")
        check(FileManager.default.fileExists(atPath: garbled.dir.path), "garbled session kept")

        let recs = [
            MeetingRecord(dir: URL(fileURLWithPath: "/a"), name: "a", stage: "asr", error: nil, notePath: nil, recordedAt: nil),
            MeetingRecord(dir: URL(fileURLWithPath: "/b"), name: "b", stage: "done", error: nil, notePath: nil, recordedAt: nil),
            MeetingRecord(dir: URL(fileURLWithPath: "/c"), name: "c", stage: "error", error: "x", notePath: nil, recordedAt: nil),
        ]
        check(Recovery.interruptedMeetings(recs).map(\.path) == ["/a"], "only interrupted meetings resume")
    }
}

func runWorkerQueueTests() {
    test("worker queue") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        func workspace(_ name: String, stage: String = "split") throws -> URL {
            let ws = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
            try MeetingStore.writeStatus(["meeting": name, "stage": stage, "error": NSNull()], to: ws)
            return ws
        }
        let q = WorkerQueue()
        q.isOtherWorkerRunning = { false }
        var outcomes: [String: String] = [:]
        var order: [String] = []
        q.onFinished = { ws, outcome in
            switch outcome {
            case .done: outcomes[ws.lastPathComponent] = "done"
            case .failed(let m): outcomes[ws.lastPathComponent] = "failed: \(m)"
            }
        }
        // The fake worker's behaviour comes from the workspace name.
        q.makeProcess = { ws in
            order.append(ws.lastPathComponent)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            let script: String
            switch ws.lastPathComponent {
            case "ok": script = "sleep 0.3; exit 0"
            case "err": script = "exit 1"
            case "killed": script = "kill -9 $$"
            default: script = "exit 0"
            }
            p.arguments = ["-c", script]
            return p
        }
        let ok = try workspace("ok"), err = try workspace("err"), killed = try workspace("killed")
        q.enqueue(ok)
        q.enqueue(err)
        q.enqueue(ok)  // duplicate of the running one
        q.enqueue(killed)
        check(q.isBusy && q.pending.count == 2, "one runs at a time, duplicates dropped")
        check(waitUntil { outcomes.count == 3 }, "all finished: \(outcomes)")
        check(order == ["ok", "err", "killed"], "runs in order: \(order)")
        check(outcomes["ok"] == "done", "exit 0 is done")
        check(outcomes["err"] == "failed: worker exited with code 1", "exit 1 is failure: \(outcomes["err"] ?? "nil")")
        check(outcomes["killed"]?.contains("signal 9") == true, "a killed worker is reported")
        check(MeetingStore.record(killed)?.stage == "error", "a killed worker's meeting is marked error so it is not resumed forever")
        check(!q.isBusy, "idle afterwards")

        let busy = try workspace("busy")
        var busyRuns = 0
        q.busyRetryDelay = 0.2
        q.makeProcess = { _ in
            busyRuns += 1
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", busyRuns == 1 ? "exit 3" : "exit 0"]
            return p
        }
        q.enqueue(busy)
        check(waitUntil { outcomes["busy"] != nil }, "busy meeting retried")
        check(busyRuns == 2 && outcomes["busy"] == "done", "exit 3 retries later instead of failing")

        // A worker left over from a previous launch delays the next start instead of running alongside it.
        var foreign = true
        var started = 0
        q.isOtherWorkerRunning = { foreign }
        q.makeProcess = { _ in
            started += 1
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "exit 0"]
            return p
        }
        let later = try workspace("later")
        q.enqueue(later)
        check(started == 0 && !q.isBusy && q.pending.count == 1, "waits while another worker runs")
        foreign = false
        check(waitUntil { outcomes["later"] != nil }, "starts once the other worker is gone")
        check(started == 1, "started exactly once")
    }
}
