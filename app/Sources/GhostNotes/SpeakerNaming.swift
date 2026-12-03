import AppKit

/// Naming a meeting's speakers from the menu. The worker lists them (it owns the naming rules,
/// including names typed in Obsidian but not applied yet), the dialog edits them, and the changed
/// names go to speakers_user.json, which wins on the next render of the note.
enum SpeakerNaming {
    struct Speaker: Decodable {
        let label: String
        let name: String?
        let sample: String
    }

    static let userFile = "speakers_user.json"

    /// Runs `ghostnotes-worker speakers`. Starting Python takes seconds, so call it off the main thread.
    static func load(_ ws: URL) throws -> [Speaker] {
        let config = try AppConfig.load()
        guard let uv = WorkerQueue.uvPath() else { throw WorkerQueueError.uvMissing }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--project", config.workerDir.path, "ghostnotes-worker", "speakers", ws.path]
        p.environment = WorkerQueue.workerEnvironment()
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw SpeakerNamingError.worker(p.terminationStatus) }
        return try JSONDecoder().decode([Speaker].self, from: data)
    }

    /// The typed names, or nil when cancelled.
    static func ask(_ meeting: String, _ speakers: [Speaker]) -> [String]? {
        let alert = NSAlert()
        alert.messageText = "Name the speakers in \(meeting)"
        alert.informativeText = "Under each label is that speaker's longest line. Leave a box empty to show the label."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let width: CGFloat = 420
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        var fields: [NSTextField] = []
        for s in speakers {
            let line = NSTextField(wrappingLabelWithString: "\(s.label)  \(s.sample)")
            line.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            line.textColor = .secondaryLabelColor
            let field = NSTextField(string: s.name ?? "")
            field.placeholderString = s.label
            for v in [line, field] {
                stack.addArrangedSubview(v)
                v.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            stack.setCustomSpacing(12, after: field)
            fields.append(field)
        }
        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        alert.layout()
        alert.window.sharingType = .none  // nothing GhostNotes draws belongs in a screen share
        alert.window.initialFirstResponder = fields.first
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return fields.map(\.stringValue)
    }

    /// Names that differ from what the dialog showed, so untouched guesses stay open to later summaries.
    /// An emptied box maps to nil: the speaker goes back to their label.
    static func changes(_ speakers: [Speaker], typed: [String]) -> [String: String?] {
        var out: [String: String?] = [:]
        for (s, text) in zip(speakers, typed) {
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let new: String? = name.isEmpty ? nil : name
            if new != s.name { out[s.label] = new }
        }
        return out
    }

    /// Merges the changes into the workspace's speakers_user.json (label -> name or null).
    static func save(_ changes: [String: String?], to ws: URL) throws {
        let url = ws.appendingPathComponent(userFile)
        var user = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        for (label, name) in changes { user[label] = name ?? NSNull() }
        try JSONSerialization.data(withJSONObject: user, options: [.sortedKeys]).write(to: url, options: .atomic)
    }
}

enum SpeakerNamingError: Error, CustomStringConvertible {
    case worker(Int32)
    var description: String {
        switch self {
        case .worker(3): return "the meeting is being processed; try again when its notes are ready"
        case .worker(let code): return "the worker exited with code \(code) (see worker.log)"
        }
    }
}
