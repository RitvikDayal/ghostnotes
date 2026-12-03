import AppKit

/// `GhostNotes --e2e <out.json>`: the whole pipeline without a person at the keyboard. Records two
/// macOS voices talking through the speakers, stops, hands off as "GhostNotes E2E" and waits for the
/// worker to write the note, then reports what came out and exits. Run it with GHOSTNOTES_HOME and
/// GHOSTNOTES_CONFIG pointing at throwaway folders so no real vault is touched. With a meeting window
/// open (a browser tab titled "Meet - ..." using the mic), key moments are captured from it too.
enum EndToEnd {
    private static let moments = MomentCapture()
    static let minimumLength: TimeInterval = 50

    static func run(output: URL) {
        let env = ProcessInfo.processInfo.environment
        guard env["GHOSTNOTES_CONFIG"] != nil, env["GHOSTNOTES_HOME"] != nil else {
            finish(output, ["error": "set GHOSTNOTES_CONFIG and GHOSTNOTES_HOME to throwaway paths; --e2e writes a note"], code: 2)
            return
        }
        let recorder = Recorder()
        let lines: [(String, String)] = [
            ("Samantha", "Hi Daniel, thanks for joining. As you can see on this slide, we need to decide the release date for the billing library."),
            ("Daniel", "Thanks Samantha. I think we should ship version one point four on Friday, after the memory fix lands."),
            ("Samantha", "Agreed. Daniel, can you send the release notes by Thursday? I will update the search index documentation."),
            ("Daniel", "Yes, I will send the release notes by Thursday."),
            ("Samantha", "Look at the memory results on the screen. Peak memory dropped from two and a half gigabytes to under two hundred megabytes."),
            ("Daniel", "That is a big win. Large reports now load in thirty seconds instead of ninety."),
            ("Samantha", "This slide shows the open risks. Safari still needs a manual smoke test before Friday."),
            ("Daniel", "I can run the Safari smoke test tomorrow morning."),
        ]
        let session: RecordingSession
        do {
            session = try recorder.start()
        } catch {
            finish(output, ["error": "start: \(error)"], code: 1)
            return
        }
        moments.start(session: session)
        let began = Date()
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: 1)
            for (voice, text) in lines {
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["-v", voice, text]
                try? say.run()
                say.waitUntilExit()
                Thread.sleep(forTimeInterval: 0.6)
            }
            // Long enough for a slide deck changing every 12 s to show each slide while it is discussed.
            Thread.sleep(forTimeInterval: max(0, minimumLength - Date().timeIntervalSince(began)))
            DispatchQueue.main.async { stopAndProcess(recorder, session, output) }
        }
    }

    private static func stopAndProcess(_ recorder: Recorder, _ session: RecordingSession, _ output: URL) {
        _ = recorder.stopCapture()
        moments.stop()
        do {
            let merged = try Merger.merge(session)
            let config = try AppConfig.load()
            let record = try MeetingStore.handoff(session: session, merged: merged, rawName: "GhostNotes E2E", config: config)
            let queue = WorkerQueue.shared
            queue.onFinished = { ws, outcome in
                var result: [String: Any] = [
                    "workspace": ws.path,
                    "system_peak": merged.systemPeak,
                    "mic_rms": merged.micRMS,
                    "duration_s": merged.duration,
                    "status": MeetingStore.readStatus(ws) ?? [:],
                    "moments_kept": ((try? FileManager.default.contentsOfDirectory(atPath: ws.appendingPathComponent(MomentCapture.folder).path)) ?? [])
                        .filter { $0.hasSuffix(".jpg") }.count,
                ]
                if case .failed(let msg) = outcome { result["error"] = msg }
                if let note = record.notePath, let text = try? String(contentsOf: note, encoding: .utf8) {
                    result["note_path"] = note.path
                    result["note"] = text
                }
                finish(output, result, code: outcome.isDone ? 0 : 1)
            }
            queue.enqueue(record.dir)
        } catch {
            finish(output, ["error": "\(error)"], code: 1)
        }
    }

    private static func finish(_ output: URL, _ result: [String: Any], code: Int32) {
        Log.info("e2e finished with code \(code)")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output)
        }
        exit(code)
    }
}

extension WorkerQueue.Outcome {
    var isDone: Bool { if case .done = self { return true } else { return false } }
}
