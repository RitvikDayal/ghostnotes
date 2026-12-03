import AVFoundation
import Foundation

/// Shrinks a processed meeting's audio: recording.wav (about 0.7 GB an hour) becomes AAC
/// recording.m4a (about 45 MB an hour, both channels kept). Reprocessing converts it back first.
enum Archiver {
    static let compressedName = "recording.m4a"
    /// Every conversion runs here, one at a time: two at once on one meeting could delete both copies.
    static let queue = DispatchQueue(label: "io.github.ritvikdayal.ghostnotes.archiver")

    static func wav(_ ws: URL) -> URL { ws.appendingPathComponent("recording.wav") }
    static func m4a(_ ws: URL) -> URL { ws.appendingPathComponent(compressedName) }

    /// WAV → AAC, then the WAV is removed, but only once the AAC is confirmed to hold the whole
    /// recording. A failed or short conversion keeps the WAV. Call on `queue`.
    static func compress(_ ws: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: wav(ws).path) else { return }
        let tmp = ws.appendingPathComponent("recording-\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: tmp) }
        try afconvert(["-f", "m4af", "-d", "aac", "-b", "96000", wav(ws).path, tmp.path])
        let wavSeconds = try seconds(wav(ws))
        let aacSeconds = try seconds(tmp)
        guard aacSeconds >= wavSeconds - 0.5 else {
            throw ArchiverError.conversionFailed("AAC holds \(Int(aacSeconds)) s of \(Int(wavSeconds)) s; WAV kept")
        }
        try? fm.removeItem(at: m4a(ws))
        try fm.moveItem(at: tmp, to: m4a(ws))
        try fm.removeItem(at: wav(ws))
        Log.info("compressed audio for \(ws.lastPathComponent)")
    }

    private static func seconds(_ url: URL) throws -> Double {
        let f = try AVAudioFile(forReading: url)
        return Double(f.length) / f.fileFormat.sampleRate
    }

    /// AAC → WAV for the worker, which reads only WAV. The AAC copy is kept. Call on `queue`.
    static func restoreWAV(_ ws: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: wav(ws).path), fm.fileExists(atPath: m4a(ws).path) else { return }
        let tmp = ws.appendingPathComponent("recording-\(UUID().uuidString).wav")
        defer { try? fm.removeItem(at: tmp) }
        try afconvert(["-f", "WAVE", "-d", "LEI16@48000", m4a(ws).path, tmp.path])
        try fm.moveItem(at: tmp, to: wav(ws))
    }

    /// Moves audio of meetings finished more than `days` ago to the Trash (0 keeps audio forever).
    static func applyRetention(days: Int, records: [MeetingRecord], now: Date = Date(),
                               remove: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        guard days > 0 else { return }
        for r in records where r.stage == "done" {
            guard let at = r.recordedAt, now.timeIntervalSince(at) > Double(days) * 86_400 else { continue }
            for url in [m4a(r.dir), wav(r.dir)] where FileManager.default.fileExists(atPath: url.path) {
                remove(url)
                Log.info("audio retention: moved \(r.dir.lastPathComponent)/\(url.lastPathComponent) to the Trash")
            }
        }
    }

    private static func afconvert(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ArchiverError.conversionFailed(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

enum ArchiverError: Error, CustomStringConvertible {
    case conversionFailed(String)
    var description: String {
        switch self { case .conversionFailed(let m): return "audio conversion failed: \(m)" }
    }
}
