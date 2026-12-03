import AppKit
import Foundation

func runFeatureTests() {
    test("calendar event choice") {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func ev(_ title: String, _ startMin: Double, _ endMin: Double, declined: Bool = false) -> CalendarLookup.Candidate {
            .init(title: title, start: t.addingTimeInterval(startMin * 60), end: t.addingTimeInterval(endMin * 60), declined: declined)
        }
        let events = [ev("Focus block", -120, 120), ev("Maya sync", -5, 25), ev("Later 1:1", 30, 60)]
        check(CalendarLookup.pick(events, at: t) == 1, "the meeting inside a long block wins")
        check(CalendarLookup.pick([ev("Standup", 8, 23)], at: t) == 0, "an event starting within 10 minutes counts")
        check(CalendarLookup.pick([ev("Standup", 12, 27)], at: t) == nil, "one starting later does not")
        check(CalendarLookup.pick([ev("Ended", -60, -1)], at: t) == nil, "an ended event does not")
        check(CalendarLookup.pick([ev("Declined", -5, 25, declined: true)], at: t) == nil, "a declined event does not")
        check(CalendarLookup.displayName("Maya Patel", address: "mailto:maya@example.com") == "Maya Patel", "display name")
        check(CalendarLookup.displayName(nil, address: "mailto:maya.patel@example.com") == "Maya Patel", "name from email")
        check(CalendarLookup.displayName("", address: "mailto:sam_lee@example.com") == "Sam Lee", "underscore email")
    }
    test("island stays out of screen sharing") {
        _ = NSApplication.shared
        check(IslandPanel().sharingType == .none, "the island panel is excluded from screen capture")
    }
    test("meeting detection") {
        var s = MeetingDetector.State()
        check(MeetingDetector.step(&s, active: ["us.zoom.xos"]) == nil, "one poll is not enough")
        check(MeetingDetector.step(&s, active: ["us.zoom.xos"]) == .suggest("us.zoom.xos"), "two polls suggest")
        check(MeetingDetector.step(&s, active: ["us.zoom.xos"]) == nil, "suggested once")
        check(MeetingDetector.step(&s, active: []) == .withdraw, "withdrawn when the app releases the mic")
        _ = MeetingDetector.step(&s, active: ["com.google.Chrome.helper"])
        check(MeetingDetector.step(&s, active: ["com.google.Chrome.helper"]) == .suggest("com.google.Chrome.helper"), "browser helper")
        s.dismissed.insert(s.suggested!)
        s.suggested = nil
        check(MeetingDetector.step(&s, active: ["com.google.Chrome.helper"]) == nil, "not now is respected while the mic stays on")
        _ = MeetingDetector.step(&s, active: [])
        _ = MeetingDetector.step(&s, active: ["com.google.Chrome.helper"])
        check(MeetingDetector.step(&s, active: ["com.google.Chrome.helper"]) == .suggest("com.google.Chrome.helper"), "asks again on the next call")
        check(MeetingDetector.appName("us.zoom.xos") == "Zoom" && MeetingDetector.appName("com.apple.Music") == nil, "app names")
        // The processes CoreAudio reported capturing the mic on 2026-11-26 (Chrome, Zen), and the
        // matching helpers inside Arc and Slack.
        let seen = ["com.google.Chrome.helper": "Chrome", "app.zen-browser.zen": "Zen",
                    "company.thebrowser.browser.helper": "Arc", "com.tinyspeck.slackmacgap.helper": "Slack"]
        for (bundle, name) in seen { check(MeetingDetector.appName(bundle) == name, "\(bundle) is \(name)") }
    }
    test("key moments: when a picture is kept") {
        let slide1 = ["Q3 revenue by region", "North America up 12 percent", "Europe flat year on year"]
        let slide2 = ["Hiring plan for next quarter", "Two engineers and one designer", "Interviews start in January"]
        var w = MomentCapture.Watch()
        check(!w.step(slide1), "new words are not kept until they hold still")
        check(w.step(slide1), "the same words two samples running are a candidate")
        check(w.step(slide1), "and stay one until the picture is saved, so a failed save is tried again")
        w.keep(slide1)
        check(!w.step(slide1) && !w.step(slide1 + ["Maya"]), "a saved slide again, or with a name tag added, is not")
        check(!w.step(slide2), "the next slide is not kept on its first sample")
        check(w.step(slide2), "the next slide once it holds still, in the same template")
        w.keep(slide2)
        check(w.step(slide1) == false && w.step(slide1), "a slide shown again after another one is kept again")
        check(MomentCapture.outsideCaptions([("Q3 revenue by region", CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.05)),
                                             ("so we will ship on friday", CGRect(x: 0.1, y: 0.08, width: 0.8, height: 0.05))])
              == ["Q3 revenue by region"], "live captions along the bottom are not read")
        var captions = MomentCapture.Watch()
        var kept = false
        let said = ["so the memory fix landed yesterday", "which means we can ship on friday", "unless safari breaks again",
                    "daniel will write the release notes", "and samantha updates the search index", "any questions before we wrap up"]
        for i in 0..<said.count - 2 {
            kept = captions.step(["\(said[i]) and more words", "\(said[i + 1]) and then", "\(said[i + 2]) right now"]) || kept
        }
        check(!kept, "live captions that change every sample are never kept")
        var faces = MomentCapture.Watch()
        check(!faces.step(["Maya", "Alex", "Sam"]) && !faces.step(["Maya", "Alex", "Sam"]), "a grid of name tags is never kept")
        check(MomentCapture.isContent(["Q3 revenue by region", "North America up 12 percent", "Europe flat year on year", "Notes"]),
              "a slide with several lines of words is content")
        check(!MomentCapture.isContent(["Maya Patel", "Alex Rivera", "Sam Lee", "Nora Quinn"]), "name tags are not")
        check(MomentCapture.similar("Q3 revenue by region, North America up 12", "Q3 revenue by region North America up 12."),
              "the same slide read twice")
        check(!MomentCapture.similar("Q3 revenue by region", "Hiring plan for the next quarter"), "a different slide")
        // Measured live: the quick reading garbles the title and misses a warning bar the careful one reads.
        let quick = "Il•rt.GhostNotss•2•\nLibrary release plan\nVersion 1.4 ships on Friday after the memory fix\nRelease notes owned by Daniel, due Thursday\nearch index documentation updated by Samantha"
        let careful = "Meet - GhostNotes e2e\nYou are using an unsupported command-line flag: --use-fake-ui-for-media-stream. Stability and security will suffer.\nLibrary release plan\n• Version 1.4 ships on Friday after the memory fix\n• Release notes owned by Daniel, due Thursday\n• Search index documentation updated by Samantha"
        check(MomentCapture.shows(careful, quick), "the sharp picture of the same slide shows what the sample saw")
        check(!MomentCapture.shows("Inbox\nMaya: lunch tomorrow?\nJira: PROJ-3223 updated\nYour invoice is ready", quick),
              "a picture of another tab does not")
    }
    test("key moments: only meeting windows are captured") {
        check(MomentCapture.isMeetingWindow(app: "Chrome", title: "Meet - abc-defg-hij"), "a Google Meet tab")
        check(MomentCapture.isMeetingWindow(app: "Arc", title: "Meet \u{2013} Maya / Alex sync"), "a named Meet tab")
        check(!MomentCapture.isMeetingWindow(app: "Chrome", title: "Meeting notes - Google Docs"), "a document about meetings")
        check(!MomentCapture.isMeetingWindow(app: "Zen", title: "Inbox - Gmail"), "mail in the same browser")
        check(!MomentCapture.isMeetingWindow(app: "Chrome", title: "Google Meet notes - Google Docs"), "a document named after Meet")
        check(!MomentCapture.isMeetingWindow(app: "Chrome", title: "Meet - notes - Google Docs"), "a document titled like a Meet tab")
        check(!MomentCapture.isMeetingWindow(app: "Chrome", title: "Meet - notes - Google Docs - Work"), "the same document with a profile name")
        check(!MomentCapture.isMeetingWindow(app: "Arc", title: "Meet notes for Q3"), "Meet without the tab's dash")
        check(MomentCapture.isMeetingWindow(app: "Chrome", title: "Zoom") && MomentCapture.isMeetingWindow(app: "Zen", title: "Zoom Meeting"),
              "the Zoom web client")
        check(!MomentCapture.isMeetingWindow(app: "Chrome", title: "Zoom meeting agenda - Google Docs"), "an agenda document")
        check(MomentCapture.isMeetingWindow(app: "Edge", title: "Meeting with Maya | Microsoft Teams"), "a Teams meeting in a browser")
        check(!MomentCapture.isMeetingWindow(app: "Edge", title: "Chat | Microsoft Teams"), "Teams chat in a browser")
        check(MomentCapture.isMeetingWindow(app: "Edge", title: "Meeting with Maya | Microsoft Teams - Work"),
              "a Teams meeting with a browser profile name")
        check(MomentCapture.isMeetingWindow(app: "Chrome", title: "Zoom Meeting - Work"), "Zoom with a browser profile name")
        check(MomentCapture.isMeetingWindow(app: "Slack", title: "Huddle with Maya"), "a Slack huddle window")
        check(!MomentCapture.isMeetingWindow(app: "Slack", title: "general - Acme - Slack"), "the Slack window with channels and DMs")
        check(MomentCapture.isMeetingWindow(app: "Zoom", title: "Zoom Meeting"), "the Zoom meeting window")
        check(!MomentCapture.isMeetingWindow(app: "Zoom", title: "Zoom Workplace"), "the Zoom home window")
        check(!MomentCapture.isMeetingWindow(app: "Discord", title: "general"), "Discord, whose call view shares the chat window")
        check(MomentCapture.ownerPrefix("com.apple.WebKit.GPU") == "com.apple.Safari", "Safari calls belong to Safari windows")
    }
    test("key moments travel with the meeting") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
        let (s, start) = try makeTestSession(root.appendingPathComponent("sessions"))
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        let moments = s.dir.appendingPathComponent(MomentCapture.folder)
        try FileManager.default.createDirectory(at: moments, withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: moments.appendingPathComponent("m-001.jpg"))
        let rec = try MeetingStore.handoff(session: s, merged: try Merger.merge(s), rawName: "Slides review",
                                           config: testConfig(vault), workspacesDir: root.appendingPathComponent("meetings"))
        check(FileManager.default.fileExists(atPath: rec.dir.appendingPathComponent("moments/m-001.jpg").path), "pictures moved to the meeting")
        check(!FileManager.default.fileExists(atPath: s.dir.path), "session folder removed after hand-off")
    }
    test("handoff carries the calendar event") {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
        let (s, start) = try makeTestSession(root.appendingPathComponent("sessions"))
        try writeLeg(s, leg: "mic", value: 0.1, seconds: 1.0, at: start)
        s.setCalendar(CalendarMatch(title: "Maya / roadmap sync", attendees: ["Maya Patel", "Sam Lee"]))
        check(MeetingStore.defaultName(for: s) == "Maya roadmap sync", "default name from the event title")
        let reloaded = try RecordingSession.load(s.dir)
        check(reloaded.info.calendar?.attendees.count == 2, "calendar survives in session.json for recovery")
        let m = try Merger.merge(s)
        let rec = try MeetingStore.handoff(session: s, merged: m, rawName: MeetingStore.defaultName(for: s),
                                           config: testConfig(vault), workspacesDir: root.appendingPathComponent("meetings"))
        let status = MeetingStore.readStatus(rec.dir) ?? [:]
        check(status["calendar_title"] as? String == "Maya / roadmap sync", "calendar_title")
        check(status["attendees"] as? [String] == ["Maya Patel", "Sam Lee"], "attendees")
    }
}
