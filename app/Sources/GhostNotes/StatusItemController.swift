import AppKit

/// Menu bar icon and menu. The menu is rebuilt every time it opens, so it always shows the
/// current recording, queue, unsaved recordings and recent meetings.
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let hotKey = HotKey() // ⌃⌥R via Carbon RegisterEventHotKey
    private let coordinator: Coordinator
    private let menu = NSMenu()

    init(coordinator: Coordinator) {
        self.coordinator = coordinator
        super.init()
        menu.delegate = self
        item.menu = menu
        hotKey.onPress = { [weak coordinator] in coordinator?.toggle() }
        if !hotKey.isRegistered {
            AppState.shared.lastError = "The ⌃⌥R hotkey could not be registered (another app may use it). Use the menu to record."
        }
        AppState.shared.onChange = { [weak self] in self?.render() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.render() }
        render()
    }

    private func render() {
        let state = AppState.shared
        let (symbol, desc): (String, String)
        if state.isRecording {
            (symbol, desc) = ("record.circle.fill", "recording")
        } else if state.savingCount > 0 || WorkerQueue.shared.isBusy {
            (symbol, desc) = ("gearshape.arrow.triangle.2.circlepath", "processing")
        } else if state.lastError != nil {
            (symbol, desc) = ("exclamationmark.triangle.fill", "needs attention")
        } else {
            (symbol, desc) = ("waveform", "idle")
        }
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "GhostNotes \(desc)")
        item.button?.contentTintColor = (state.isRecording || (state.lastError != nil && symbol.hasPrefix("exclamation"))) ? .systemRed : nil
        // Nothing GhostNotes draws belongs in a screen share. macOS draws this icon in one window per
        // display's menu bar, so every window is covered, not only the button's.
        for window in NSApp.windows { window.sharingType = .none }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menu.removeAllItems()
        let state = AppState.shared

        menu.addItem(disabled(statusLine()))
        if let err = state.lastError {
            menu.addItem(disabled("⚠ \(err.count > 90 ? String(err.prefix(90)) + "…" : err)"))
            menu.addItem(action("Dismiss Message") { AppState.shared.lastError = nil })
        }
        menu.addItem(.separator())
        menu.addItem(action(state.isRecording ? "Stop Recording  ⌃⌥R" : "Start Recording  ⌃⌥R") { [weak coordinator] in coordinator?.toggle() })

        if !coordinator.unsaved.isEmpty {
            let sub = NSMenu()
            for u in coordinator.unsaved {
                let entry = NSMenuItem(title: "\(Self.dayTime.string(from: u.startedAt)) · \(Self.duration(u.duration))", action: nil, keyEquivalent: "")
                let actions = NSMenu()
                actions.addItem(action("Save…") { [weak coordinator] in coordinator?.save(u) })
                actions.addItem(action("Move to Trash") { [weak coordinator] in coordinator?.trash(u) })
                entry.submenu = actions
                sub.addItem(entry)
            }
            let parent = NSMenuItem(title: "Unsaved Recordings (\(coordinator.unsaved.count))", action: nil, keyEquivalent: "")
            parent.submenu = sub
            menu.addItem(parent)
        }

        let records = Array(MeetingStore.list().prefix(10))
        let recent = NSMenuItem(title: "Recent Meetings", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        if records.isEmpty { recentMenu.addItem(disabled("(none yet)")) }
        for r in records {
            let entry = NSMenuItem(title: "\(r.name)\(Self.stageSuffix(r))", action: nil, keyEquivalent: "")
            let actions = NSMenu()
            if let note = r.notePath, FileManager.default.fileExists(atPath: note.path) {
                actions.addItem(action("Open Note") { NoteOpener.open(note) })
            }
            if r.stage == "done" {
                actions.addItem(action("Name Speakers…") { [weak coordinator] in coordinator?.nameSpeakers(r) })
                actions.addItem(action("Update Note (apply names typed in Obsidian)") { [weak coordinator] in coordinator?.rerenderNote(r) })
            }
            if r.isFinished {
                let re = action("Reprocess") { [weak coordinator] in coordinator?.reprocess(r) }
                re.isEnabled = r.hasAudio
                actions.addItem(re)
            }
            actions.addItem(action("Show Files in Finder") { NSWorkspace.shared.activateFileViewerSelecting([r.dir]) })
            entry.submenu = actions
            recentMenu.addItem(entry)
        }
        recent.submenu = recentMenu
        menu.addItem(recent)
        if let note = records.compactMap(\.notePath).first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            menu.addItem(action("Open Last Note") { NoteOpener.open(note) })
        }

        menu.addItem(.separator())
        menu.addItem(action("Open Logs") { NSWorkspace.shared.open(Paths.logsDir) })
        menu.addItem(action("Re-run Preflight") { [weak coordinator] in
            AppState.shared.lastError = nil
            coordinator?.runPreflight(includeWorker: true)
        })
        let login = action("Start at Login") { LoginItem.toggle() }
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit GhostNotes", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func statusLine() -> String {
        let state = AppState.shared
        var parts: [String] = []
        if state.isRecording, let start = state.recordingStartedAt {
            parts.append("Recording · \(Self.duration(Date().timeIntervalSince(start)))")
        }
        if state.savingCount > 0 { parts.append("Saving") }
        let q = WorkerQueue.shared
        if let ws = q.current {
            let name = MeetingStore.record(ws)?.name ?? ws.lastPathComponent
            let stage = (MeetingStore.readStatus(ws)?["stage"] as? String) ?? "starting"
            let elapsed = q.currentStartedAt.map { " · \(Self.duration(Date().timeIntervalSince($0)))" } ?? ""
            parts.append("Processing \(name) (\(stage)\(elapsed))")
        }
        if !q.pending.isEmpty { parts.append("\(q.pending.count) queued") }
        return parts.isEmpty ? "GhostNotes · idle" : parts.joined(separator: " · ")
    }

    private static func stageSuffix(_ r: MeetingRecord) -> String {
        switch r.stage {
        case "done": return ""
        case "error": return "  (failed)"
        default: return "  (\(r.stage))"
        }
    }

    private static let dayTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm"
        return f
    }()

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func action(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
        let i = ClosureMenuItem(title: title, handler: handler)
        return i
    }
}

/// NSMenuItem that runs a closure, so menu entries can capture the meeting they act on.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}
