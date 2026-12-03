import AVFoundation
import Foundation

struct SessionSegment: Codable, Equatable {
    var leg: String      // "system" or "mic"
    var file: String     // file name inside the session folder
    var offset: Double   // seconds from session start when the segment was opened
}

struct SessionInfo: Codable {
    var id: String
    var startedAt: Date
    var segments: [SessionSegment] = []
    var stoppedAt: Date?
    /// Keep audio only up to this many seconds (the silent tail is cut after a silence auto-stop).
    var trimEnd: Double?
    /// The calendar event this recording belongs to, looked up when it started.
    var calendar: CalendarMatch?
    /// Host-clock seconds at `startedAt`; segment offsets are measured on this clock.
    var hostStart: Double?
    /// The vault note created when recording started, for notes typed during the meeting.
    var notePath: String?
}

/// One recording on disk: `sessions/<id>/session.json` plus one CAF per leg segment. Nothing here
/// deletes audio; a session folder is only removed after a successful hand-off.
final class RecordingSession {
    let dir: URL
    private(set) var info: SessionInfo

    var id: String { info.id }
    var mergedURL: URL { dir.appendingPathComponent("recording.wav") }
    private var infoURL: URL { dir.appendingPathComponent("session.json") }

    private init(dir: URL, info: SessionInfo) {
        self.dir = dir
        self.info = info
    }

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    static func create(in parent: URL, now: Date = Date()) throws -> RecordingSession {
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var id = idFormatter.string(from: now)
        var n = 2
        while fm.fileExists(atPath: parent.appendingPathComponent(id).path) {
            id = "\(idFormatter.string(from: now))-\(n)"
            n += 1
        }
        let dir = parent.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        var info = SessionInfo(id: id, startedAt: now)
        info.hostStart = LegWriter.nowHostSeconds() - Date().timeIntervalSince(now)
        let s = RecordingSession(dir: dir, info: info)
        try s.save()
        return s
    }

    static func load(_ dir: URL) throws -> RecordingSession {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let info = try d.decode(SessionInfo.self, from: Data(contentsOf: dir.appendingPathComponent("session.json")))
        return RecordingSession(dir: dir, info: info)
    }

    func save() throws {
        try Self.encoder().encode(info).write(to: infoURL, options: .atomic)
    }

    func nextSegmentFile(leg: String) -> String {
        let n = info.segments.filter { $0.leg == leg }.count + 1
        return "\(leg)-\(n).caf"
    }

    func addSegment(leg: String, file: String, at now: Date = Date()) {
        info.segments.append(SessionSegment(leg: leg, file: file, offset: max(0, now.timeIntervalSince(info.startedAt))))
        persist()
    }

    /// Moves a segment to when its first sample actually arrived (the open time is only an estimate).
    /// Persisted at once, so a crash later in the recording keeps the two sides aligned.
    func setOffset(file: String, firstSampleHost: Double) {
        guard let i = info.segments.firstIndex(where: { $0.file == file }), let hostStart = info.hostStart else { return }
        info.segments[i].offset = max(0, firstSampleHost - hostStart)
        persist()
    }

    func markStopped(at now: Date = Date()) {
        info.stoppedAt = now
        persist()
    }

    func setNotePath(_ url: URL?) {
        info.notePath = url?.path
        persist()
    }

    func setCalendar(_ match: CalendarMatch) {
        info.calendar = match
        persist()
    }

    func setTrimEnd(_ seconds: Double) {
        info.trimEnd = max(0, seconds)
        persist()
    }

    func url(for seg: SessionSegment) -> URL { dir.appendingPathComponent(seg.file) }

    /// True when any leg file holds more than a header: such a session is never deleted automatically.
    func hasAudioFiles() -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.contains { f in
            ["caf", "wav"].contains(f.pathExtension)
                && ((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 8192
        }
    }

    /// Recorded length in seconds, from the leg files. The merged file is ignored: a merge cut short
    /// by a full disk or a quit can look shorter than the audio really is.
    func estimatedDuration() -> TimeInterval {
        var end = 0.0
        for seg in info.segments {
            guard let f = try? AVAudioFile(forReading: url(for: seg)) else { continue }
            end = max(end, seg.offset + Double(f.length) / f.fileFormat.sampleRate)
        }
        if let trim = info.trimEnd { end = min(end, trim) }
        return end
    }

    private func persist() {
        do { try save() } catch { Log.error("session.json write failed for \(id): \(error)") }
    }
}

enum Timeline {
    /// Start frame of each segment of one leg: its recorded offset, or right after the previous
    /// segment when the offsets (wall-clock estimates) would make them overlap.
    static func place(offsets: [Int], lengths: [Int]) -> [Int] {
        var starts: [Int] = []
        var end = 0
        for (offset, length) in zip(offsets, lengths) {
            let start = max(offset, end)
            starts.append(start)
            end = start + length
        }
        return starts
    }
}

struct MergeResult {
    let url: URL
    let frames: Int
    /// Segment files that could not be read; kept with the meeting rather than deleted.
    var skipped: [String] = []
    let systemRMS: Float
    let micRMS: Float
    /// Largest absolute system sample; exactly zero means system audio captured nothing at all.
    let systemPeak: Float
    var duration: TimeInterval { Double(frames) / Merger.sampleRate }
}

enum MergeError: Error, CustomStringConvertible {
    case empty
    case unexpectedFormat(String)
    case outputFailed(String)

    var description: String {
        switch self {
        case .empty: return "both sides are empty (0 frames)"
        case .unexpectedFormat(let f): return "unexpected leg format in \(f)"
        case .outputFailed(let m): return "could not write recording.wav: \(m)"
        }
    }
}

/// Builds the stereo 48 kHz 16-bit `recording.wav` (LEFT = system, RIGHT = mic) from the session's
/// leg segments, placing each segment on the shared timeline. Streams in chunks, so memory stays
/// flat however long the recording is.
enum Merger {
    static let sampleRate = 48_000.0
    private static let chunk = 48_000 * 4

    private struct Placed {
        let file: AVAudioFile
        let start: Int
        let length: Int
        var end: Int { start + length }
    }

    /// `info` defaults to the session's current state; pass a copy taken on the main thread when
    /// merging on another thread.
    static func merge(_ session: RecordingSession, info: SessionInfo? = nil) throws -> MergeResult {
        let info = info ?? session.info
        do {
            return try mergeUnchecked(session, info)
        } catch {
            // A partial recording.wav must not outlive a failed merge; the leg files are the source.
            try? FileManager.default.removeItem(at: session.mergedURL)
            throw error
        }
    }

    private static func mergeUnchecked(_ session: RecordingSession, _ info: SessionInfo) throws -> MergeResult {
        let out = session.mergedURL
        var skipped: [String] = []
        let system = try placedLeg("system", session, info, skipped: &skipped)
        let mic = try placedLeg("mic", session, info, skipped: &skipped)
        var frames = max(system.last?.end ?? 0, mic.last?.end ?? 0)
        if let trim = info.trimEnd { frames = min(frames, Int(trim * sampleRate)) }
        guard frames > 0 else { throw MergeError.empty }

        try? FileManager.default.removeItem(at: out)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let outFile: AVAudioFile
        do {
            outFile = try AVAudioFile(forWriting: out, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            throw MergeError.outputFailed("\(error)")
        }
        guard let stereo = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 2, interleaved: true) else {
            throw MergeError.outputFailed("no stereo format")
        }

        var left = [Float](repeating: 0, count: chunk)
        var right = [Float](repeating: 0, count: chunk)
        var sysSq = 0.0, micSq = 0.0
        var sysPeak: Float = 0
        var a = 0
        while a < frames {
            let n = min(chunk, frames - a)
            try fill(&left, from: system, range: a..<(a + n))
            try fill(&right, from: mic, range: a..<(a + n))
            guard let buf = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(n)),
                  let dst = buf.int16ChannelData?[0] else {
                throw MergeError.outputFailed("could not allocate a buffer")
            }
            buf.frameLength = AVAudioFrameCount(n)
            for j in 0..<n {
                let l = left[j], r = right[j]
                sysSq += Double(l * l)
                micSq += Double(r * r)
                sysPeak = max(sysPeak, abs(l))
                dst[j * 2] = toInt16(l)
                dst[j * 2 + 1] = toInt16(r)
            }
            do { try outFile.write(from: buf) } catch { throw MergeError.outputFailed("\(error)") }
            a += n
        }
        return MergeResult(url: out, frames: frames, skipped: skipped,
                           systemRMS: Float((sysSq / Double(frames)).squareRoot()),
                           micRMS: Float((micSq / Double(frames)).squareRoot()),
                           systemPeak: sysPeak)
    }

    private static func placedLeg(_ leg: String, _ session: RecordingSession, _ info: SessionInfo,
                                  skipped: inout [String]) throws -> [Placed] {
        var files: [AVAudioFile] = []
        var offsets: [Int] = []
        for seg in info.segments where seg.leg == leg {
            let url = session.url(for: seg)
            // A missing or unreadable segment is skipped: the rest of the recording still merges.
            guard let f = try? AVAudioFile(forReading: url), f.length > 0 else {
                Log.info("merge: skipping empty or unreadable segment \(seg.file)")
                if FileManager.default.fileExists(atPath: url.path) { skipped.append(seg.file) }
                continue
            }
            let fmt = f.processingFormat
            guard fmt.sampleRate == sampleRate, fmt.channelCount == 1 else {
                throw MergeError.unexpectedFormat("\(seg.file): \(fmt)")
            }
            files.append(f)
            offsets.append(Int((seg.offset * sampleRate).rounded()))
        }
        let lengths = files.map { Int($0.length) }
        let starts = Timeline.place(offsets: offsets, lengths: lengths)
        return zip(files, zip(starts, lengths)).map { Placed(file: $0.0, start: $0.1.0, length: $0.1.1) }
    }

    private static func fill(_ dst: inout [Float], from leg: [Placed], range: Range<Int>) throws {
        for i in 0..<range.count { dst[i] = 0 }
        for p in leg where p.start < range.upperBound && p.end > range.lowerBound {
            let from = max(range.lowerBound, p.start)
            let to = min(range.upperBound, p.end)
            p.file.framePosition = AVAudioFramePosition(from - p.start)
            guard let buf = AVAudioPCMBuffer(pcmFormat: p.file.processingFormat, frameCapacity: AVAudioFrameCount(to - from)) else { continue }
            try p.file.read(into: buf, frameCount: AVAudioFrameCount(to - from))
            guard let src = buf.floatChannelData?[0] else { continue }
            let base = from - range.lowerBound
            for j in 0..<Int(buf.frameLength) { dst[base + j] = src[j] }
        }
    }

    private static func toInt16(_ f: Float) -> Int16 {
        Int16(max(-1, min(1, f)) * 32_767)
    }
}
