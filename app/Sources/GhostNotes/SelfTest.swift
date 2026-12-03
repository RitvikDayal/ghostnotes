import AVFoundation
import AppKit

/// `GhostNotes --selftest <out.json>`: records about 8 s while macOS speaks a phrase, merges, writes
/// both sides' levels to `out.json` and exits. Launch it through `open` so it runs as the app and
/// uses the app's own audio permissions. A non-zero system peak proves system audio is captured.
enum SelfTest {
    static func run(output: URL) {
        let recorder = Recorder()
        var warnings: [String] = []
        recorder.onWarning = { warnings.append($0) }
        let session: RecordingSession
        do {
            session = try recorder.start()
        } catch {
            finish(output, ["error": "\(error)"], code: 1)
            return
        }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["GhostNotes self test. One, two, three, four, five."]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { try? say.run() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            _ = recorder.stopCapture()
            let wall = Date().timeIntervalSince(session.info.startedAt)
            let legs: [[String: Any]] = session.info.segments.map { seg in
                let frames = (try? AVAudioFile(forReading: session.url(for: seg)).length) ?? -1
                return ["file": seg.file, "offset_s": seg.offset, "frames": Int(frames), "seconds": Double(frames) / 48_000]
            }
            var result: [String: Any] = ["warnings": warnings, "segments": legs, "wall_s": wall]
            do {
                let m = try Merger.merge(session)
                result["duration_s"] = m.duration
                result["system_rms"] = m.systemRMS
                result["system_peak"] = m.systemPeak
                result["mic_rms"] = m.micRMS
                try? FileManager.default.removeItem(at: session.dir)
                finish(output, result, code: 0)
            } catch {
                result["error"] = "\(error)"
                finish(output, result, code: 1)
            }
        }
    }

    private static func finish(_ output: URL, _ result: [String: Any], code: Int32) {
        Log.info("selftest result: \(result)")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output)
        }
        exit(code)
    }
}
