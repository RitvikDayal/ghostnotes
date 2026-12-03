import AppKit

/// `GhostNotes --island-demo <seconds-per-step>`: walks the island through every state on screen
/// so it can be checked by eye or screenshot, then exits. Records nothing.
enum IslandDemo {
    static func run(stepSeconds: TimeInterval) {
        let island = IslandController()
        // The demo exists to be screenshotted, so its island is capturable, unlike the real one.
        NSApp.windows.forEach { $0.sharingType = .readOnly }
        island.processingDetail = { "Transcribing · 3:12 · 1 queued" }
        var levelTimer: Timer?
        let steps: [(String, () -> Void)] = [
            ("suggest", { island.showSuggestion(app: "Zoom") }),
            ("recording", {
                island.clearSuggestion()
                island.recordingStarted(at: Date().addingTimeInterval(-754))
                let t = Timer(timeInterval: 0.05, repeats: true) { _ in
                    island.meter.note("system", Float.random(in: 0.005...0.12))
                    island.meter.note("mic", Float.random(in: 0.001...0.05))
                }
                RunLoop.main.add(t, forMode: .common)
                levelTimer = t
            }),
            ("recording-expanded", { island.model.hasNote = true; island.model.hovering = true }),
            ("silence", {
                island.model.hovering = false
                levelTimer?.invalidate()
                island.showSilencePrompt(since: Date().addingTimeInterval(-125), autoStopAt: Date().addingTimeInterval(590))
            }),
            ("naming", {
                island.clearSilencePrompt()
                island.recordingStopped()
                island.askName(default: "Maya roadmap sync", timeout: 300) { _ in }
            }),
            ("processing", {
                island.model.onSaveLater()
                island.setProcessing("Writing notes for Maya roadmap sync")
            }),
            ("processing-expanded", { island.model.hovering = true }),
            ("done", {
                island.model.hovering = false
                island.setProcessing(nil)
                island.showDone(name: "Maya roadmap sync") {}
            }),
        ]
        // Longest gap between 20 ms ticks since the last report: a stalled main thread freezes the panel's resize.
        var lastBeat = Date(), worstGap = 0.0
        let beat = Timer(timeInterval: 0.02, repeats: true) { _ in
            worstGap = max(worstGap, Date().timeIntervalSince(lastBeat)); lastBeat = Date()
        }
        RunLoop.main.add(beat, forMode: .common)
        let begin = Date()
        for (i, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * stepSeconds + 0.5) {
                let late = Date().timeIntervalSince(begin) - (Double(i) * stepSeconds + 0.5)
                print("island-demo step \(step.0) late=\(String(format: "%.2f", late)) worstGap=\(String(format: "%.2f", worstGap))")
                worstGap = 0
                fflush(stdout)
                step.1()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * stepSeconds + 0.5 + stepSeconds * 0.8) {
                print("island-demo settled \(step.0): \(island.diagnostics()) worstGap=\(String(format: "%.2f", worstGap))")
                worstGap = 0
                fflush(stdout)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(steps.count) * stepSeconds + 1) { exit(0) }
    }
}
