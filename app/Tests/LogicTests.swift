import Foundation

func runConfigTests() {
    test("config parse") {
        let text = """
        # comment
        vault_path: "/Users/me/My Drive/Vault #1"   # trailing comment
        meetings_folder: Meetings  # bare value
        worker_dir: '/opt/worker'
        my_name: "Alex"
        known_speakers: []
        speakers:
          - name: Maya
        silence_prompt_seconds: 90
        """
        let v = AppConfig.parse(text)
        check(v["vault_path"] == "/Users/me/My Drive/Vault #1", "a # inside quotes is kept: \(v["vault_path"] ?? "nil")")
        check(v["meetings_folder"] == "Meetings", "bare value loses its comment: \(v["meetings_folder"] ?? "nil")")
        check(v["worker_dir"] == "/opt/worker", "single quotes")
        check(v["known_speakers"] == nil, "flow list skipped")
        check(v["speakers"] == nil && v["name"] == nil, "nested lines skipped")
        let cfg = try AppConfig.from(values: v)
        check(cfg.silencePromptSeconds == 90, "override read")
        check(cfg.silenceAutoStopSeconds == 600 && cfg.silenceThresholdDB == -42, "defaults")
        check(cfg.meetingsDir.path == "/Users/me/My Drive/Vault #1/Meetings", "meetings dir")
        var threw = false
        do { _ = try AppConfig.from(values: ["vault_path": "/x"]) } catch { threw = true }
        check(threw, "missing required key throws")
    }
}

func runNameTests() {
    test("sanitize") {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        check(MeetingStore.sanitizeMeetingName("Maya / Alex: sync", startedAt: start) == "Maya Alex sync", "slash and colon")
        check(MeetingStore.sanitizeMeetingName("say \"hi\" #tag [x]|y^", startedAt: start) == "say hi tag x y", "quotes and link breakers")
        check(MeetingStore.sanitizeMeetingName("line1\nline2", startedAt: start) == "line1 line2", "newline")
        check(MeetingStore.sanitizeMeetingName("..hidden", startedAt: start) == "hidden", "leading dots")
        check(MeetingStore.sanitizeMeetingName("  / : ", startedAt: start).hasPrefix("meeting-"), "empty falls back")
        let long = String(repeating: "क", count: 200)
        let clamped = MeetingStore.sanitizeMeetingName(long, startedAt: start)
        check(clamped.utf8.count <= 180 && !clamped.isEmpty, "clamped to 180 bytes without splitting characters")
    }
    test("unique note and workspace names") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        check(MeetingStore.uniqueNoteName("Sync", in: dir) == "Sync", "free name")
        FileManager.default.createFile(atPath: dir.appendingPathComponent("Sync.md").path, contents: Data())
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sync-2"), withIntermediateDirectories: true)
        check(MeetingStore.uniqueNoteName("Sync", in: dir) == "Sync-3", "skips an existing note and an existing folder")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let id = MeetingStore.workspaceID(name: "Maya & Alex sync!", startedAt: start, in: dir)
        check(id.hasSuffix("-maya-alex-sync"), "slug: \(id)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(id), withIntermediateDirectories: true)
        check(MeetingStore.workspaceID(name: "Maya & Alex sync!", startedAt: start, in: dir) == "\(id)-2", "workspace id is unique")
    }
}

func runSilenceTests() {
    test("silence prompt timing") {
        let t0 = Date(timeIntervalSince1970: 1000)
        let m = SilenceMonitor(policy: .init(promptAfter: 120, autoStopAfter: 600, thresholdRMS: 0.01), now: t0)
        check(m.evaluate(now: t0.addingTimeInterval(119)) == .none, "no prompt before 2 minutes")
        check(m.evaluate(now: t0.addingTimeInterval(120)) == .prompt, "prompt at 2 minutes of silence")
        m.noteLevel(0.005, at: t0.addingTimeInterval(100))
        check(m.evaluate(now: t0.addingTimeInterval(121)) == .prompt, "sound below the threshold does not count")
        m.noteLevel(0.05, at: t0.addingTimeInterval(100))
        check(m.evaluate(now: t0.addingTimeInterval(121)) == .none, "sound resets the clock")
        check(m.evaluate(now: t0.addingTimeInterval(220)) == .prompt, "prompt 2 minutes after the last sound")
    }
    test("silence prompt outcomes") {
        let t0 = Date(timeIntervalSince1970: 1000)
        let m = SilenceMonitor(policy: .init(promptAfter: 120, autoStopAfter: 600, thresholdRMS: 0.01), now: t0)
        m.promptShown(at: t0.addingTimeInterval(120))
        check(m.evaluate(now: t0.addingTimeInterval(700)) == .none, "prompt waits")
        check(m.evaluate(now: t0.addingTimeInterval(720)) == .autoStop, "unanswered for 10 minutes stops")
        m.noteLevel(0.2, duration: 0.3, at: t0.addingTimeInterval(130))
        check(m.evaluate(now: t0.addingTimeInterval(131)) == .none, "a short chime does not close the prompt")
        for i in 0..<20 { m.noteLevel(0.2, duration: 0.1, at: t0.addingTimeInterval(132 + Double(i) * 0.1)) }
        check(m.evaluate(now: t0.addingTimeInterval(135)) == .dismissPrompt, "two seconds of sound closes the prompt")
        m.soundResumed()
        check(m.currentPromptAfter == 120, "normal interval after sound resumed")

        let k = SilenceMonitor(policy: .init(promptAfter: 120, autoStopAfter: 600, thresholdRMS: 0.01), now: t0)
        k.promptShown(at: t0.addingTimeInterval(120))
        k.keepRecording(at: t0.addingTimeInterval(125))
        check(k.currentPromptAfter == 240, "keep recording doubles the wait")
        check(k.evaluate(now: t0.addingTimeInterval(125 + 239)) == .none, "no re-prompt before the doubled wait")
        check(k.evaluate(now: t0.addingTimeInterval(125 + 240)) == .prompt, "re-prompt after the doubled wait")
        k.noteLevel(0.2, at: t0.addingTimeInterval(400))
        _ = k.evaluate(now: t0.addingTimeInterval(401))
        check(k.currentPromptAfter == 120, "sound after keep-recording restores 2 minutes")
        for _ in 0..<10 { k.keepRecording(at: t0) }
        check(k.currentPromptAfter == 1800, "wait is capped at 30 minutes")
        check(abs(SilenceMonitor.rms(fromDB: -40) - 0.01) < 0.0001, "dB conversion")
    }
}

func runSpeakerNamingTests() {
    test("speaker naming keeps only changed names") {
        let speakers = [
            SpeakerNaming.Speaker(label: "Speaker A", name: nil, sample: ""),
            SpeakerNaming.Speaker(label: "Speaker B", name: "Dan", sample: ""),
            SpeakerNaming.Speaker(label: "Speaker C", name: "Priya", sample: ""),
            SpeakerNaming.Speaker(label: "Speaker D", name: nil, sample: ""),
        ]
        let changes = SpeakerNaming.changes(speakers, typed: [" Nora ", "Dan", "", ""])
        check(changes.count == 2, "only A and C changed, got \(changes)")
        check(changes["Speaker A"] == .some("Nora"), "typed name trimmed")
        check(changes.keys.contains("Speaker C") && changes["Speaker C"] == .some(nil), "emptied box clears the name")

        let ws = tempDir()
        try #"{"Speaker B": "Dan", "Speaker C": "Priya"}"#.write(
            to: ws.appendingPathComponent(SpeakerNaming.userFile), atomically: true, encoding: .utf8)
        try SpeakerNaming.save(changes, to: ws)
        let saved = try JSONSerialization.jsonObject(
            with: Data(contentsOf: ws.appendingPathComponent(SpeakerNaming.userFile))) as? [String: Any] ?? [:]
        check(saved["Speaker A"] as? String == "Nora", "new name saved")
        check(saved["Speaker B"] as? String == "Dan", "earlier names kept")
        check(saved["Speaker C"] is NSNull, "cleared name saved as null")
    }
}
