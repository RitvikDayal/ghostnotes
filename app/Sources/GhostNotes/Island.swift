import AppKit
import SwiftUI

/// Latest level per side, written from the writer queues and read by the island at ~10 fps.
final class LevelMeter {
    private let lock = NSLock()
    private var system: Float = 0
    private var mic: Float = 0

    func note(_ leg: String, _ rms: Float) {
        lock.lock()
        if leg == "system" { system = max(system, rms) } else { mic = max(mic, rms) }
        lock.unlock()
    }

    /// Peak since the last read, then reset, so short syllables still show.
    func take() -> (system: Float, mic: Float) {
        lock.lock()
        defer { system = 0; mic = 0; lock.unlock() }
        return (system, mic)
    }

    /// RMS → 0...1 on a 60 dB scale.
    static func display(_ rms: Float) -> CGFloat {
        guard rms > 0 else { return 0 }
        return CGFloat(max(0, min(1, (20 * log10(rms) + 60) / 60)))
    }
}

final class IslandModel: ObservableObject {
    enum Mode: Equatable { case hidden, recording, silence, naming, suggest, processing, done }

    @Published var mode: Mode = .hidden
    @Published var hovering = false
    @Published var elapsed = "0:00"
    @Published var systemLevel: CGFloat = 0
    @Published var micLevel: CGFloat = 0
    @Published var headline = ""
    @Published var detail = ""
    @Published var nameText = ""
    @Published var recordingInBackground = false
    @Published var noteText = ""
    @Published var typing = false
    @Published var hasNote = false

    var onStop: () -> Void = {}
    var onKeep: () -> Void = {}
    var onSaveName: () -> Void = {}
    var onSaveLater: () -> Void = {}
    var onOpen: () -> Void = {}
    var onRecord: () -> Void = {}
    var onAddNote: () -> Void = {}
    var onOpenNote: () -> Void = {}
    var onDismissSuggestion: () -> Void = {}

    var expanded: Bool {
        switch mode {
        case .silence, .naming, .suggest, .done: return true
        case .recording: return hovering || typing
        case .processing: return hovering
        case .hidden: return false
        }
    }
}

/// Screen geometry for the island: hugs the notch when there is one, otherwise floats under the menu bar.
struct IslandGeometry {
    let screen: NSScreen
    let notch: CGSize  // .zero without a notch

    static func current() -> IslandGeometry? {
        guard let screen = NSScreen.screens.first else { return nil }
        var notch = CGSize.zero
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notch = CGSize(width: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top)
        }
        return IslandGeometry(screen: screen, notch: notch)
    }

    var hasNotch: Bool { notch.width > 0 }
    var compactHeight: CGFloat { hasNotch ? notch.height : 32 }
    static let wing: CGFloat = 86

    var compactWidth: CGFloat { hasNotch ? notch.width + 2 * Self.wing : 230 }
    var expandedWidth: CGFloat { max(compactWidth, 400) }

    func frame(for size: CGSize) -> NSRect {
        let f = screen.frame
        let top = hasNotch ? f.maxY : screen.visibleFrame.maxY - 6
        return NSRect(x: f.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height)
    }
}

final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // Left out of screen sharing and recordings: only the person at this Mac sees the island.
        sharingType = .none
    }

    // Key status lets the name field take typing without activating the app or stealing focus from the meeting.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct IslandView: View {
    @ObservedObject var model: IslandModel
    let geometry: IslandGeometry
    /// True for the off-screen copy used to measure the expanded height.
    var measuring = false
    @FocusState private var nameFocused: Bool
    @FocusState private var noteFocused: Bool

    var body: some View {
        if measuring {
            content.fixedSize(horizontal: false, vertical: true)
        } else {
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            compactRow.frame(height: geometry.compactHeight)
            if model.expanded {
                expandedBody
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
        .background(shape.fill(Color.black))
        .clipShape(shape)
        .foregroundStyle(.white)
        .contentShape(shape)
        .onHover { inside in model.hovering = inside }
        .animation(.spring(duration: 0.3), value: model.expanded)
        .animation(.spring(duration: 0.3), value: model.mode)
    }

    private var shape: UnevenRoundedRectangle {
        let r: CGFloat = model.expanded ? 22 : (geometry.hasNotch ? 12 : 16)
        let top: CGFloat = geometry.hasNotch ? 0 : r  // flush with the screen edge so it reads as part of the notch
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: r,
                                      bottomTrailingRadius: r, topTrailingRadius: top, style: .continuous)
    }

    private var compactRow: some View {
        HStack(spacing: 8) {
            leftWing
            Spacer(minLength: geometry.hasNotch ? geometry.notch.width : 8)
            rightWing
        }
        .padding(.horizontal, 14)
        .font(.system(size: 12, weight: .semibold, design: .rounded))
    }

    @ViewBuilder private var leftWing: some View {
        switch model.mode {
        case .recording, .silence:
            HStack(spacing: 6) {
                PulsingDot(color: model.mode == .silence ? .orange : .red)
                Text(model.elapsed).monospacedDigit()
            }
        case .naming:
            HStack(spacing: 6) {
                if model.recordingInBackground { PulsingDot(color: .red) }
                Image(systemName: "square.and.pencil")
                Text("Name")
            }
        case .processing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(.white)
                Text("Notes")
            }
        case .done:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Ready")
            }
        case .suggest:
            HStack(spacing: 6) {
                Image(systemName: "mic.fill").foregroundStyle(.orange)
                Text("Meeting?")
            }
        case .hidden:
            EmptyView()
        }
    }

    @ViewBuilder private var rightWing: some View {
        switch model.mode {
        case .recording, .silence:
            LevelBars(system: model.systemLevel, mic: model.micLevel)
        case .processing:
            Image(systemName: "waveform").opacity(0.8)
        case .done:
            Image(systemName: "doc.text").opacity(0.8)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var expandedBody: some View {
        switch model.mode {
        case .recording:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Recording").font(.system(size: 13, weight: .semibold))
                        Text("Press ⌃⌥R or Stop to finish").font(.system(size: 11)).opacity(0.6)
                    }
                    Spacer()
                    Meter(label: "Others", level: model.systemLevel, color: .cyan)
                    Meter(label: "You", level: model.micLevel, color: .green)
                    IslandButton(title: "Stop", prominent: true, action: model.onStop)
                }
                if model.hasNote {
                    HStack(spacing: 8) {
                        TextField("Add a note, press Return", text: $model.noteText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.12)))
                            .focused($noteFocused)
                            .onSubmit { model.onAddNote() }
                            .onChange(of: noteFocused) { _, focused in model.typing = focused }
                        IslandButton(title: "Open Note", action: model.onOpenNote)
                    }
                }
            }
        case .silence:
            VStack(alignment: .leading, spacing: 6) {
                Text(model.headline).font(.system(size: 13, weight: .semibold))
                Text(model.detail).font(.system(size: 11)).opacity(0.65)
                HStack {
                    Spacer()
                    IslandButton(title: "Stop and Save", action: model.onStop)
                    IslandButton(title: "Keep Recording", prominent: true, action: model.onKeep)
                }
            }
        case .naming:
            VStack(alignment: .leading, spacing: 8) {
                Text("Name this meeting").font(.system(size: 13, weight: .semibold))
                TextField("Meeting name", text: $model.nameText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.12)))
                    .focused($nameFocused)
                    .onSubmit { model.onSaveName() }
                HStack {
                    Text(model.detail).font(.system(size: 11)).opacity(0.6)
                    Spacer()
                    IslandButton(title: "Later", action: model.onSaveLater)
                    IslandButton(title: "Save", prominent: true, action: model.onSaveName)
                }
            }
            .onAppear { nameFocused = true }
        case .processing:
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.headline).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(model.detail).font(.system(size: 11)).opacity(0.65)
                }
                Spacer()
            }
        case .suggest:
            VStack(alignment: .leading, spacing: 6) {
                Text(model.headline).font(.system(size: 13, weight: .semibold))
                Text(model.detail).font(.system(size: 11)).opacity(0.65)
                HStack {
                    Spacer()
                    IslandButton(title: "Not Now", action: model.onDismissSuggestion)
                    IslandButton(title: "Record", prominent: true, action: model.onRecord)
                }
            }
        case .done:
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Notes ready").font(.system(size: 13, weight: .semibold))
                    Text(model.headline).font(.system(size: 11)).opacity(0.65).lineLimit(1)
                }
                Spacer()
                IslandButton(title: "Open Note", prominent: true, action: model.onOpen)
            }
        case .hidden:
            EmptyView()
        }
    }
}

struct PulsingDot: View {
    let color: Color
    @State private var bright = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(bright ? 1 : 0.35)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { bright = true }
            }
            .accessibilityLabel("Recording")
    }
}

struct LevelBars: View {
    let system: CGFloat
    let mic: CGFloat

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            bar(system * 0.7, .cyan)
            bar(system, .cyan)
            bar(mic, .green)
            bar(mic * 0.7, .green)
        }
        .frame(height: 16)
        .accessibilityLabel("Sound levels")
    }

    private func bar(_ level: CGFloat, _ color: Color) -> some View {
        Capsule()
            .fill(color)
            .frame(width: 3, height: 3 + 13 * level)
            .animation(.easeOut(duration: 0.12), value: level)
    }
}

struct Meter: View {
    let label: String
    let level: CGFloat
    let color: Color

    var body: some View {
        VStack(spacing: 3) {
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.white.opacity(0.15)).frame(width: 6, height: 26)
                Capsule().fill(color).frame(width: 6, height: max(3, 26 * level))
                    .animation(.easeOut(duration: 0.12), value: level)
            }
            Text(label).font(.system(size: 9, weight: .medium)).opacity(0.7)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) level")
    }
}

struct IslandButton: View {
    let title: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(prominent ? Color.white : Color.white.opacity(0.16)))
                .foregroundStyle(prominent ? Color.black : Color.white)
        }
        .buttonStyle(.plain)
    }
}

/// Drives the island from the coordinator's state. One thing is shown at a time, by priority:
/// naming a meeting, the silence question, recording, a finished note, processing.
final class IslandController {
    let model = IslandModel()
    let meter = LevelMeter()
    private let panel = IslandPanel()
    private var geometry: IslandGeometry?
    private var timer: Timer?
    private var hoverWatch: Any?
    private var typingWatch: Any?
    private var layoutPending = false

    private var recordingStart: Date?
    private var silence: (since: Date, autoStopAt: Date)?
    private var naming: (deadline: Date, completion: (String?) -> Void)?
    private var processingTitle: String?
    private var done: (name: String, until: Date)?
    private var suggestion: (app: String, since: Date)?
    /// An unanswered "record this meeting?" counts as "not now" after this long.
    static let suggestionTimeout: TimeInterval = 90
    /// Second line while processing (e.g. "Transcribing · 3:12"); read on every UI tick.
    var processingDetail: () -> String = { "" }

    init() {
        model.onSaveName = { [weak self] in self?.finishNaming(save: true) }
        model.onSaveLater = { [weak self] in self?.finishNaming(save: false) }
        hoverWatch = model.$hovering.removeDuplicates().sink { [weak self] _ in self?.setNeedsLayout() }
        typingWatch = model.$typing.removeDuplicates().sink { [weak self] _ in self?.setNeedsLayout() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
        rebuild()
    }

    var isAskingName: Bool { naming != nil }

    func recordingStarted(at date: Date) {
        recordingStart = date
        refresh()
    }

    func recordingStopped() {
        recordingStart = nil
        model.typing = false
        model.noteText = ""
        model.hasNote = false
        silence = nil
        refresh()
    }

    func showSilencePrompt(since: Date, autoStopAt: Date) {
        silence = (since, autoStopAt)
        refresh()
    }

    func clearSilencePrompt() {
        silence = nil
        refresh()
    }

    /// Calls `completion` with the typed name, or nil for "Later". Saves the current text on timeout.
    func askName(default name: String, timeout: TimeInterval, completion: @escaping (String?) -> Void) {
        model.nameText = name
        naming = (Date().addingTimeInterval(timeout), completion)
        refresh()
    }

    func showSuggestion(app: String) {
        suggestion = (app, Date())
        refresh()
    }

    func clearSuggestion() {
        suggestion = nil
        refresh()
    }

    func setProcessing(_ title: String?) {
        processingTitle = title
        refresh()
    }

    func showDone(name: String, open: @escaping () -> Void) {
        model.onOpen = { [weak self] in
            open()
            self?.done = nil
            self?.refresh()
        }
        done = (name, Date().addingTimeInterval(12))
        refresh()
    }

    /// Saves whatever is in the name field now (used when the app quits mid-question).
    func commitNameIfAsking() { finishNaming(save: true) }

    private func finishNaming(save: Bool) {
        guard let n = naming else { return }
        naming = nil
        let text = model.nameText
        panel.resignKey()
        refresh()
        n.completion(save ? text : nil)
    }

    private func rebuild() {
        geometry = IslandGeometry.current()
        guard let g = geometry else { return }
        panel.contentView = NSHostingView(rootView: IslandView(model: model, geometry: g))
        layout(animated: false)
    }

    private func currentMode() -> IslandModel.Mode {
        // The silence question has a countdown to an automatic stop, so it outranks naming.
        if recordingStart != nil && silence != nil { return .silence }
        if naming != nil { return .naming }
        if recordingStart != nil { return .recording }
        if suggestion != nil { return .suggest }
        if done != nil { return .done }
        if processingTitle != nil { return .processing }
        return .hidden
    }

    private func refresh() {
        let mode = currentMode()
        model.recordingInBackground = mode == .naming && recordingStart != nil
        if model.mode != mode { model.mode = mode }
        updateTexts(now: Date())
        setNeedsLayout()
        if mode == .hidden {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func tick() {
        let now = Date()
        if let n = naming, now >= n.deadline {
            finishNaming(save: true)
            return
        }
        if let s = suggestion, now.timeIntervalSince(s.since) >= Self.suggestionTimeout {
            model.onDismissSuggestion()
            return
        }
        if let d = done, now >= d.until {
            done = nil
            refresh()
            return
        }
        if let start = recordingStart {
            model.elapsed = Self.clock(now.timeIntervalSince(start))
            let levels = meter.take()
            // Rise fast, fall slowly, so the bars read as speech rather than flicker.
            model.systemLevel = Self.smooth(model.systemLevel, LevelMeter.display(levels.system))
            model.micLevel = Self.smooth(model.micLevel, LevelMeter.display(levels.mic))
        }
        updateTexts(now: now)
    }

    private func updateTexts(now: Date) {
        switch model.mode {
        case .silence:
            if let s = silence {
                let mins = max(1, Int(now.timeIntervalSince(s.since) / 60))
                model.headline = "No sound for \(mins) minute\(mins == 1 ? "" : "s"). Still in a meeting?"
                model.detail = "Stops and saves on its own in \(Self.clock(max(0, s.autoStopAt.timeIntervalSince(now))))"
            }
        case .naming:
            if let n = naming {
                model.detail = "Saves on its own in \(Self.clock(max(0, n.deadline.timeIntervalSince(now))))"
            }
        case .suggest:
            model.headline = "\(suggestion?.app ?? "An app") is using the microphone"
            model.detail = "Record this meeting?"
        case .processing:
            model.headline = processingTitle ?? ""
            model.detail = processingDetail()
        case .done:
            model.headline = done?.name ?? ""
        default:
            break
        }
    }

    /// Coalesces the several state changes of one user action (e.g. stop, then ask for a name)
    /// into a single resize, so an earlier animation can't land after the final frame.
    private func setNeedsLayout() {
        guard !layoutPending else { return }
        layoutPending = true
        DispatchQueue.main.async { [weak self] in
            self?.layoutPending = false
            self?.layout(animated: true)
        }
    }

    private func targetSize(_ g: IslandGeometry) -> CGSize {
        guard model.expanded else { return CGSize(width: g.compactWidth, height: g.compactHeight) }
        let width = g.expandedWidth
        let probe = NSHostingView(rootView: IslandView(model: model, geometry: g, measuring: true).frame(width: width))
        return CGSize(width: width, height: ceil(max(probe.fittingSize.height, g.compactHeight)))
    }

    private func layout(animated: Bool) {
        guard let g = geometry else { return }
        if model.mode == .hidden {
            panel.orderOut(nil)
            return
        }
        let frame = g.frame(for: targetSize(g))
        let appearing = !panel.isVisible
        // Always through the animator, so a new frame replaces any animation still in flight.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = (animated && !appearing) ? 0.25 : 0
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
        }
        if appearing { panel.orderFrontRegardless() }
        // Only the name field needs typing; key status never activates the app or leaves the call.
        if model.mode == .naming && !panel.isKeyWindow { panel.makeKey() }
    }

    /// For `--island-demo`: the panel's frame next to the size its content asks for now.
    func diagnostics() -> String {
        guard let g = geometry else { return "no screen" }
        let want = targetSize(g)
        let live = panel.contentView?.fittingSize ?? .zero
        return "mode=\(model.mode) expanded=\(model.expanded) hovering=\(model.hovering) panel=\(panel.frame.size) want=\(want) liveFitting=\(live)"
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func smooth(_ current: CGFloat, _ target: CGFloat) -> CGFloat {
        target > current ? target : current * 0.85 + target * 0.15
    }
}
