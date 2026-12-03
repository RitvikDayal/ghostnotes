import CoreAudio
import Foundation

/// Notices a call app starting to use the microphone while GhostNotes is not recording, so the
/// island can offer to record. Reads CoreAudio's process list (macOS 14.4+); records nothing.
final class MeetingDetector {
    enum Event: Equatable {
        case suggest(String)  // bundle ID
        case withdraw
    }

    /// Decision state, kept apart from the polling so it can be tested.
    struct State {
        var seen: [String: Int] = [:]
        var dismissed: Set<String> = []
        var suggested: String?
    }

    /// Bundle ID prefixes of apps whose mic use usually means a call. Prefixes also match helper
    /// processes (browsers capture the mic in a helper).
    static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"), ("com.microsoft.teams", "Teams"), ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.apple.FaceTime", "FaceTime"), ("com.cisco.webex", "Webex"), ("com.webex", "Webex"),
        ("com.hnc.Discord", "Discord"), ("com.google.Chrome", "Chrome"), ("com.apple.Safari", "Safari"),
        ("com.apple.WebKit.GPU", "your browser"), ("company.thebrowser", "Arc"), ("org.mozilla.firefox", "Firefox"),
        ("com.microsoft.edgemac", "Edge"), ("com.brave.Browser", "Brave"), ("app.zen-browser", "Zen"),
    ]

    static let pollInterval: TimeInterval = 3
    /// Consecutive polls of mic use before suggesting, so a voice memo blip does not trigger it.
    static let pollsBeforeSuggesting = 2

    private var state = State()
    private var timer: Timer?
    var onEvent: ((Event) -> Void)?

    static func appName(_ bundleID: String) -> String? {
        callApps.first { bundleID.hasPrefix($0.prefix) }?.name
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Paused while recording; resuming starts from a clean slate.
    func stop() {
        timer?.invalidate()
        timer = nil
        if state.suggested != nil { onEvent?(.withdraw) }
        state = State()
    }

    /// "Not now": stay quiet for this app until it stops using the mic.
    func dismiss() {
        if let s = state.suggested { state.dismissed.insert(s) }
        state.suggested = nil
    }

    private func poll() {
        let active = Set(Self.inputBundleIDs().filter { Self.appName($0) != nil })
        if let event = Self.step(&state, active: active) { onEvent?(event) }
    }

    static func step(_ s: inout State, active: Set<String>) -> Event? {
        s.dismissed.formIntersection(active)  // the next call from that app asks again
        for app in Array(s.seen.keys) where !active.contains(app) { s.seen[app] = nil }
        for app in active { s.seen[app, default: 0] += 1 }
        if let current = s.suggested {
            guard !active.contains(current) else { return nil }
            s.suggested = nil
            return .withdraw
        }
        guard let app = active.sorted().first(where: { (s.seen[$0] ?? 0) >= pollsBeforeSuggesting && !s.dismissed.contains($0) }) else {
            return nil
        }
        s.suggested = app
        return .suggest(app)
    }

    /// Bundle IDs of processes currently capturing audio input, excluding GhostNotes itself.
    static func inputBundleIDs() -> [String] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        let own = Bundle.main.bundleIdentifier ?? "io.github.ritvikdayal.ghostnotes"
        return ids.compactMap { id -> String? in
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &runAddr, 0, nil, &runSize, &running) == noErr, running != 0 else { return nil }
            var bundleAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?
            var cfSize = UInt32(MemoryLayout<CFString?>.size)
            let status = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(id, &bundleAddr, 0, nil, &cfSize, $0) }
            guard status == noErr, let bundle = cf?.takeRetainedValue() as String?, bundle != own else { return nil }
            return bundle
        }
    }
}
