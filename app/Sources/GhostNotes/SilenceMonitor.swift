import Foundation

/// Tracks the last moment either side carried sound and decides when to ask "still in a meeting?".
/// Levels arrive from the writer queues (`noteLevel`); every decision is made on the main thread.
final class SilenceMonitor {
    enum Action: Equatable { case none, prompt, dismissPrompt, autoStop }

    struct Policy {
        var promptAfter: TimeInterval
        /// How long the prompt may sit unanswered, in continued silence, before recording stops.
        var autoStopAfter: TimeInterval
        var thresholdRMS: Float
        var maxPromptAfter: TimeInterval = 30 * 60
        /// Sound needed to close an open prompt on its own, so a notification chime does not count as the meeting resuming.
        var resumeAfterSound: TimeInterval = 2
    }

    let policy: Policy
    private let lock = NSLock()
    private var lastActivity: Date
    private var loudSeconds: Double = 0
    private var loudAtPrompt: Double = 0
    private(set) var currentPromptAfter: TimeInterval
    private(set) var promptShownAt: Date?
    private var keptAt: Date?

    init(policy: Policy, now: Date = Date()) {
        self.policy = policy
        lastActivity = now
        currentPromptAfter = policy.promptAfter
    }

    static func rms(fromDB db: Double) -> Float { Float(pow(10, db / 20)) }

    func noteLevel(_ rms: Float, duration: Double = 0.1, at now: Date = Date()) {
        guard rms >= policy.thresholdRMS else { return }
        lock.lock()
        if now > lastActivity { lastActivity = now }
        loudSeconds += duration
        lock.unlock()
    }

    private var loudTotal: Double {
        lock.lock()
        defer { lock.unlock() }
        return loudSeconds
    }

    var lastActivityAt: Date {
        lock.lock()
        defer { lock.unlock() }
        return lastActivity
    }

    func evaluate(now: Date = Date()) -> Action {
        let last = lastActivityAt
        if let shown = promptShownAt {
            if last > shown && loudTotal - loudAtPrompt >= policy.resumeAfterSound { return .dismissPrompt }
            return now.timeIntervalSince(shown) >= policy.autoStopAfter ? .autoStop : .none
        }
        // Sound came back after "keep recording": go back to the normal interval.
        if let kept = keptAt, last > kept {
            keptAt = nil
            currentPromptAfter = policy.promptAfter
        }
        return now.timeIntervalSince(last) >= currentPromptAfter ? .prompt : .none
    }

    func promptShown(at now: Date = Date()) {
        promptShownAt = now
        loudAtPrompt = loudTotal
    }

    /// "Keep recording": restart the silence clock and wait twice as long before asking again,
    /// so a long quiet stretch is not interrupted every two minutes.
    func keepRecording(at now: Date = Date()) {
        promptShownAt = nil
        keptAt = now
        lock.lock()
        lastActivity = max(lastActivity, now)
        lock.unlock()
        currentPromptAfter = min(currentPromptAfter * 2, policy.maxPromptAfter)
    }

    /// Sound resumed while the prompt was open: close it and use the normal interval again.
    func soundResumed() {
        promptShownAt = nil
        keptAt = nil
        currentPromptAfter = policy.promptAfter
    }
}
