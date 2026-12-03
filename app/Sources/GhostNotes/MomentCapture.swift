import AppKit
import ScreenCaptureKit
import Vision

/// Key moments: while recording, reads the text in the meeting's own window (never any other window)
/// every two seconds and keeps a picture when new content appears and holds still: a new slide, a
/// document page, a dashboard. Text, not pixels, decides: faces moving next to a slide change pixels
/// more than a new slide in the same template does, and they carry no words. Pictures go to `<session>/moments/` with `moments.json`;
/// the worker decides which ones the note shows. Needs Screen Recording permission, asked once at
/// launch; without it nothing is captured and recording is unaffected.
final class MomentCapture {
    struct Moment: Codable, Equatable {
        var t: Double     // seconds from the start of the recording
        var file: String  // inside moments/
        var text: String  // text read off the picture, for captions
    }

    static let folder = "moments"
    static let indexFile = "moments.json"
    static let interval: TimeInterval = 2
    static let maxMoments = 120

    private var task: Task<Void, Never>?

    static func requestAccessIfNeeded() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    }

    func start(session: RecordingSession) {
        stop()
        guard CGPreflightScreenCaptureAccess() else {
            Log.info("key moments off: Screen Recording is not allowed for GhostNotes")
            return
        }
        let dir = session.dir.appendingPathComponent(Self.folder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch {
            Log.error("key moments off: could not create \(dir.path): \(error)")
            return
        }
        let startedAt = session.info.startedAt
        task = Task.detached(priority: .utility) { await Self.watch(dir: dir, startedAt: startedAt) }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: - The loop

    private static func watch(dir: URL, startedAt: Date) async {
        var watch = Watch()
        var saved: [Moment] = []
        var lastApp: String?
        var lastError = ""
        var mismatches = 0
        while !Task.isCancelled && saved.count < maxMoments {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard !Task.isCancelled else { break }
            do {
                // Looked up every time: the user may switch tabs, and only a meeting tab may be captured.
                // The watch is not reset here: coming back from another tab must not save the same slide again.
                guard let (window, app) = try await meetingWindow() else { continue }
                if app != lastApp {
                    Log.info("key moments: watching the \(app) meeting window")
                    lastApp = app
                }
                let sample = try await capture(window, width: min(1000, Int(window.frame.width * 2)))
                let seen = readText(sample, accurate: false)
                guard watch.step(seen) else { continue }
                let t = Date().timeIntervalSince(startedAt)
                let picture = try await capture(window, width: min(1600, Int(window.frame.width * 2)))
                let text = readText(picture, accurate: true).joined(separator: "\n")
                // A tab switched in the moment between the two captures would put another page in the picture.
                // Tried again on the next samples; three misses in a row give up on this slide.
                guard shows(text, seen.joined(separator: "\n")) else {
                    mismatches += 1
                    if mismatches >= 3 { watch.keep(seen); mismatches = 0 }
                    continue
                }
                let moment = Moment(t: (t * 10).rounded() / 10, file: String(format: "m-%03d.jpg", saved.count + 1),
                                    text: String(text.prefix(1500)))
                // Not after stop: the session folder may already be on its way to the meeting folder.
                guard !Task.isCancelled else { break }
                try save(picture, moment, saved + [moment], in: dir)
                saved.append(moment)
                watch.keep(seen)
                mismatches = 0
            } catch {
                // One line per distinct failure, not one every two seconds.
                if "\(error)" != lastError {
                    Log.error("key moments: \(error)")
                    lastError = "\(error)"
                }
            }
        }
        if !saved.isEmpty { Log.info("key moments: kept \(saved.count) pictures") }
    }

    /// The meeting's window: an app that is using the microphone for a call, and for browsers, Slack and
    /// Teams only a window whose title says it is a meeting, so chats, mail and other tabs are never captured.
    private static func meetingWindow() async throws -> (SCWindow, String)? {
        let calls = MeetingDetector.inputBundleIDs().compactMap { id in
            MeetingDetector.callApps.first { id.hasPrefix($0.prefix) }
        }
        guard !calls.isEmpty else { return nil }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.compactMap { w -> (SCWindow, String)? in
            guard w.windowLayer == 0, w.frame.width >= 400, w.frame.height >= 300,
                  let owner = w.owningApplication?.bundleIdentifier,
                  let app = calls.first(where: { owner.hasPrefix(ownerPrefix($0.prefix)) }),
                  isMeetingWindow(app: app.name, title: w.title ?? "") else { return nil }
            return (w, app.name)
        }
        func area(_ w: SCWindow) -> CGFloat { w.frame.width * w.frame.height }
        return candidates.max { area($0.0) < area($1.0) }
    }

    /// Safari's calls run in a WebKit process, but its windows belong to Safari.
    static func ownerPrefix(_ callPrefix: String) -> String {
        callPrefix == "com.apple.WebKit.GPU" ? "com.apple.Safari" : callPrefix
    }

    /// The tab titles meeting web apps use, anchored so a document that merely mentions a meeting
    /// ("Google Meet notes") does not count.
    private static let browserTitles = try! NSRegularExpression(
        pattern: #"^meet [-\x{2013}] |^zoom( meeting| webinar)?( - .*)?$|^(cisco )?webex( meetings?)?( - .*)?$|\b(meeting|call)\b.*\| microsoft teams"#,
        options: [.caseInsensitive])
    /// Documents, mail and wikis, wherever the marker sits (browsers may append a profile name).
    private static let notMeetings = [" - google docs", " - google sheets", " - google slides", " - google drive",
                                      " - gmail", " - notion", " - confluence", " - jira", " - outlook"]

    static func isMeetingWindow(app: String, title: String) -> Bool {
        let t = title.lowercased()
        switch app {
        case "Zoom": return t.contains("meeting") || t.contains("webinar")  // not the Zoom Workplace home window
        case "Slack": return t.contains("huddle")
        case "Teams", "Webex": return t.contains("meeting") || t.contains("call")
        case "FaceTime": return true
        case "Discord": return false  // its call view shares the window with the chat
        default:
            guard !notMeetings.contains(where: { t.contains($0) }) else { return false }
            return browserTitles.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
        }
    }

    // MARK: - Pictures

    private static func capture(_ window: SCWindow, width: Int) async throws -> CGImage {
        let cfg = SCStreamConfiguration()
        let scale = Double(width) / Double(window.frame.width)
        cfg.width = max(1, width)
        cfg.height = max(1, Int(Double(window.frame.height) * scale))
        cfg.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                          configuration: cfg)
    }

    /// Fast for the two-second samples; accurate for a picture that is kept.
    private static func readText(_ image: CGImage, accurate: Bool) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return outsideCaptions((request.results ?? []).compactMap { o in
            o.topCandidates(1).first.map { ($0.string, o.boundingBox) }
        })
    }

    /// Lines above the bottom fifth of the window, where Meet and Zoom show live captions and call controls:
    /// captions change every few seconds and would keep a shared slide from ever holding still.
    static func outsideCaptions(_ lines: [(String, CGRect)]) -> [String] {
        lines.filter { $0.1.midY >= 0.2 }.map(\.0)  // Vision's boxes are normalised, origin bottom-left
    }

    private static func save(_ image: CGImage, _ moment: Moment, _ all: [Moment], in dir: URL) throws {
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try jpeg.write(to: dir.appendingPathComponent(moment.file), options: .withoutOverwriting)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(all).write(to: dir.appendingPathComponent(indexFile), options: .atomic)
    }

    // MARK: - Decisions, kept pure for tests

    /// Text read off successive samples. A candidate is content whose words held still for two samples
    /// and differ from the last kept picture; scrolling and slide animations never hold still. A candidate
    /// stays one until `keep` records it, so a picture that failed to save is tried again.
    struct Watch {
        private var last = ""
        private var kept = ""

        mutating func step(_ lines: [String]) -> Bool {
            let text = lines.joined(separator: "\n")
            defer { last = text }
            return MomentCapture.isContent(lines) && MomentCapture.similar(text, last, atLeast: 0.9)
                && !MomentCapture.similar(text, kept)
        }

        mutating func keep(_ lines: [String]) { kept = lines.joined(separator: "\n") }
    }

    /// Slides and documents have several lines of words; a grid of faces has name tags only.
    static func isContent(_ lines: [String]) -> Bool {
        lines.filter { $0.split(whereSeparator: \.isWhitespace).count >= 3 }.count >= 3
    }

    private static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 })
    }

    /// The sharp picture still shows what the sample showed: most of the sample's words are in it. The careful
    /// reading also finds small print the quick one misses, so the two word sets are never equal; a switch to
    /// another tab leaves almost none of the sample's words.
    static func shows(_ picture: String, _ sample: String) -> Bool {
        let p = words(picture), s = words(sample)
        guard !s.isEmpty else { return false }
        return Double(s.intersection(p).count) / Double(s.count) >= 0.6
    }

    /// Mostly the same words: the same slide read twice, whatever moves around it.
    static func similar(_ a: String, _ b: String, atLeast threshold: Double = 0.75) -> Bool {
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return Double(x.intersection(y).count) / Double(x.union(y).count) >= threshold
    }
}
