import AppKit

enum StopReason: String {
    case user, silence, sleep, lowDisk
}

/// Owns the recording lifecycle: start/stop, the silence question, naming, merging and hand-off to
/// the worker queue. Main thread only. Starting a recording never depends on processing or on an
/// earlier error, and nothing here is modal: questions appear on the island and never take focus
/// away from the call.
final class Coordinator {
    let recorder = Recorder()
    let island = IslandController()
    let detector = MeetingDetector()
    let moments = MomentCapture()
    private(set) var unsaved: [UnsavedRecording] = []
    private var silence: SilenceMonitor?
    private var monitorTimer: Timer?
    private var reminderTimer: Timer?
    private var lastDiskCheck = Date.distantPast
    /// Sessions being merged or named right now; hidden from Unsaved Recordings and never saved twice.
    private var savingIDs: Set<String> = []
    /// Meetings whose audio is being restored for a reprocess: busy until they reach the queue.
    private var restoring: Set<URL> = []
    private var terminating = false
    /// The vault note opened with the current recording.
    private var liveNote: URL?

    static let longRecordingReminder: TimeInterval = 3 * 60 * 60
    static let minFreeBytesToRecord: Int64 = 300_000_000
    static let minFreeBytesWhileRecording: Int64 = 500_000_000
    static let nameTimeout: TimeInterval = 5 * 60

    private enum NameChoice { case name(String), later }

    /// Collects the two halves of saving a recording, which finish in either order.
    private final class PendingSave {
        var name: NameChoice?
        var merge: Result<MergeResult, Error>?
        var done = false
    }

    init() {
        recorder.onWarning = { [weak self] msg in self?.warn(msg) }
        WorkerQueue.shared.onFinished = { [weak self] ws, outcome in self?.workerFinished(ws, outcome) }
        WorkerQueue.shared.onChange = { [weak self] in
            self?.queueChanged()
            AppState.shared.onChange?()
        }
        island.model.onStop = { [weak self] in self?.requestStop(.user) }
        island.model.onKeep = { [weak self] in self?.keepRecording() }
        island.processingDetail = { Self.processingDetail() }
        island.model.onRecord = { [weak self] in self?.startRecording() }
        island.model.onAddNote = { [weak self] in self?.addQuickNote() }
        island.model.onOpenNote = { [weak self] in
            if let note = self?.liveNote { NoteOpener.open(note) }
        }
        island.model.onDismissSuggestion = { [weak self] in
            self?.detector.dismiss()
            self?.island.clearSuggestion()
        }
        detector.onEvent = { [weak self] event in
            switch event {
            case .suggest(let bundle):
                Log.info("\(bundle) started using the microphone: suggesting a recording")
                self?.island.showSuggestion(app: MeetingDetector.appName(bundle) ?? bundle)
            case .withdraw:
                self?.island.clearSuggestion()
            }
        }
    }

    // MARK: - Launch and quit

    func launch() {
        Notifier.setUp()
        runPreflight(includeWorker: true)
        refreshUnsaved()
        if !unsaved.isEmpty {
            Notifier.post("GhostNotes kept \(unsaved.count) unsaved recording\(unsaved.count == 1 ? "" : "s")",
                          "Open the menu bar icon, then Unsaved Recordings, to save or discard.")
        }
        for ws in Recovery.interruptedMeetings(MeetingStore.list()) {
            Log.info("resuming interrupted meeting \(ws.lastPathComponent)")
            WorkerQueue.shared.enqueue(ws)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.requestStop(.sleep)
        }
        CalendarLookup.requestAccessIfNeeded()
        let config = try? AppConfig.load()
        // Asked here, never mid-meeting where the system prompt could end up in a screen share.
        if config?.screenshots ?? true { MomentCapture.requestAccessIfNeeded() }
        if config?.detectMeetings ?? true { detector.start() }
        // Catch up on audio that was never compressed (e.g. processed before this version), then retention.
        let keepDays = config?.keepAudioDays ?? 0
        let records = MeetingStore.list()
        let busy = Set(WorkerQueue.shared.pending + [WorkerQueue.shared.current].compactMap { $0 })
        Archiver.queue.async {
            for r in records where r.stage == "done" && !busy.contains(r.dir.standardizedFileURL) {
                try? Archiver.compress(r.dir)
            }
            Archiver.applyRetention(days: keepDays, records: records)
        }
    }

    /// Quitting mid-recording keeps what was captured as an unsaved recording for the next launch.
    /// A merge in progress is allowed to finish first (returns false; `NSApp.reply` follows).
    func prepareForTerminate() -> Bool {
        moments.stop()
        if let s = recorder.stopCapture() {
            Log.info("quit while recording: kept \(s.id) as an unsaved recording")
        }
        guard AppState.shared.savingCount > 0 else { return true }
        Log.info("quit requested while saving: waiting for the save to finish")
        terminating = true
        island.commitNameIfAsking()
        return false
    }

    // MARK: - Start / stop

    func toggle() {
        if recorder.isRecording { requestStop(.user) } else { startRecording() }
    }

    func startRecording() {
        guard !recorder.isRecording else { return }
        if let free = Paths.freeBytes(at: FileManager.default.homeDirectoryForCurrentUser), free < Self.minFreeBytesToRecord {
            fail("Not enough disk space to record (\(free / 1_000_000) MB free).")
            return
        }
        let config = try? AppConfig.load()
        let monitor = SilenceMonitor(policy: .init(
            promptAfter: config?.silencePromptSeconds ?? 120,
            autoStopAfter: config?.silenceAutoStopSeconds ?? 600,
            thresholdRMS: SilenceMonitor.rms(fromDB: config?.silenceThresholdDB ?? -42)))
        let meter = island.meter
        recorder.onLevel = { leg, rms, seconds in
            monitor.noteLevel(rms, duration: seconds)
            meter.note(leg, rms)
        }
        let session: RecordingSession
        do {
            session = try recorder.start()
        } catch {
            recorder.onLevel = nil
            fail("Couldn't start recording: \(error)")
            return
        }
        detector.stop()
        island.clearSuggestion()
        if let match = CalendarLookup.event(at: session.info.startedAt) {
            session.setCalendar(match)
            Log.info("recording matches calendar event \"\(match.title)\" (\(match.attendees.count) attendees)")
        }
        liveNote = nil
        if let config, config.createNoteAtStart {
            do {
                liveNote = try MeetingStore.startNote(for: session, config: config)
                island.model.hasNote = true
            } catch {
                Log.error("could not start the meeting note: \(error)")
            }
        }
        if config?.screenshots ?? true { moments.start(session: session) }
        silence = monitor
        let now = Date()
        AppState.shared.recordingStartedAt = now
        AppState.shared.isRecording = true
        island.recordingStarted(at: now)
        startTimers()
    }

    func requestStop(_ reason: StopReason) {
        let monitor = silence
        guard let session = recorder.stopCapture() else { return }
        moments.stop()
        Log.info("stop requested (\(reason.rawValue))")
        recorder.onLevel = nil
        silence = nil
        stopTimers()
        AppState.shared.isRecording = false
        AppState.shared.recordingStartedAt = nil
        island.recordingStopped()
        liveNote = nil
        if (try? AppConfig.load())?.detectMeetings ?? true { detector.start() }
        if reason == .silence, let m = monitor {
            // Drop the silent tail, keeping half a minute after the last sound in case it was quiet speech.
            session.setTrimEnd(m.lastActivityAt.timeIntervalSince(session.info.startedAt) + 30)
        }
        switch reason {
        case .user: break
        case .silence: Notifier.post("GhostNotes stopped recording", "Nothing was heard for a while, so the meeting was saved.")
        case .sleep: Log.info("Mac going to sleep: recording stopped and saved")
        case .lowDisk: fail("Disk space ran low, so recording stopped. What was captured is being saved.")
        }
        finish(session, askName: reason == .user)
    }

    private func addQuickNote() {
        let text = island.model.noteText
        guard let note = liveNote, let start = AppState.shared.recordingStartedAt else { return }
        do {
            try MeetingStore.appendNote(text, to: note, elapsed: Date().timeIntervalSince(start))
            island.model.noteText = ""
        } catch {
            warn("Couldn't add the note: \(error.localizedDescription)")
        }
    }

    private func keepRecording() {
        guard let monitor = silence else { return }
        Log.info("silence prompt: keep recording")
        monitor.keepRecording()
        island.clearSilencePrompt()
    }

    // MARK: - Timers and the silence question

    private func startTimers() {
        // .common so they keep firing while a menu is open.
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        monitorTimer = t
        let r = Timer(timeInterval: Self.longRecordingReminder, repeats: true) { _ in
            let hours = Int((Date().timeIntervalSince(AppState.shared.recordingStartedAt ?? Date()) / 3600).rounded())
            Notifier.post("GhostNotes is still recording", "Recording for about \(hours) h. Press ⌃⌥R to stop.")
        }
        RunLoop.main.add(r, forMode: .common)
        reminderTimer = r
    }

    private func stopTimers() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        reminderTimer?.invalidate()
        reminderTimer = nil
    }

    private func tick() {
        guard recorder.isRecording, let monitor = silence else { return }
        if Date().timeIntervalSince(lastDiskCheck) > 60 {
            lastDiskCheck = Date()
            if let free = Paths.freeBytes(at: FileManager.default.homeDirectoryForCurrentUser), free < Self.minFreeBytesWhileRecording {
                requestStop(.lowDisk)
                return
            }
        }
        switch monitor.evaluate() {
        case .prompt:
            Log.info("no sound for \(Int(Date().timeIntervalSince(monitor.lastActivityAt))) s: asking whether the meeting is still on")
            monitor.promptShown()
            island.showSilencePrompt(since: monitor.lastActivityAt, autoStopAt: Date().addingTimeInterval(monitor.policy.autoStopAfter))
            NSSound(named: "Tink")?.play()
        case .dismissPrompt:
            Log.info("silence prompt closed: sound resumed")
            monitor.soundResumed()
            island.clearSilencePrompt()
        case .autoStop:
            Log.info("silence prompt unanswered: stopping")
            requestStop(.silence)
        case .none:
            break
        }
    }

    // MARK: - Saving

    private func finish(_ session: RecordingSession, askName: Bool) {
        guard !savingIDs.contains(session.id) else { return }
        savingIDs.insert(session.id)
        refreshUnsaved()
        AppState.shared.savingCount += 1
        let pending = PendingSave()
        // A copy taken here: the recorder may still update the session's offsets on the main thread.
        let snapshot = session.info
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Merger.merge(session, info: snapshot) }
            DispatchQueue.main.async { [weak self] in
                pending.merge = result
                self?.complete(session, pending)
            }
        }
        let fallback = MeetingStore.defaultName(for: session)
        // A recording stopped while another is still being named keeps its default name.
        if askName && !island.isAskingName {
            island.askName(default: fallback, timeout: Self.nameTimeout) { [weak self] text in
                pending.name = text.map { .name($0) } ?? .later
                self?.complete(session, pending)
            }
        } else {
            pending.name = .name(fallback)
            complete(session, pending)
        }
    }

    private func complete(_ session: RecordingSession, _ pending: PendingSave) {
        guard !pending.done, let name = pending.name, let merge = pending.merge else { return }
        pending.done = true
        AppState.shared.savingCount -= 1
        savingIDs.remove(session.id)
        defer {
            if terminating && AppState.shared.savingCount == 0 { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        switch merge {
        case .failure(let error):
            fail("Couldn't save the recording (\(error)). It is kept under Unsaved Recordings.")
            refreshUnsaved()
        case .success(let merged):
            Log.info(String(format: "merged %@: %.0f s, system rms %.4f peak %.4f, mic rms %.4f",
                            session.id, merged.duration, merged.systemRMS, merged.systemPeak, merged.micRMS))
            if !merged.skipped.isEmpty {
                warn("Part of this recording could not be read (\(merged.skipped.joined(separator: ", "))). The files are kept with the meeting.")
            }
            if merged.systemPeak == 0, merged.duration > 30 {
                warn("No system audio was captured in this recording. If other people were speaking, allow GhostNotes in System Settings → Privacy & Security → Screen & System Audio Recording.")
            }
            guard case .name(let raw) = name else {
                Log.info("\(session.id) saved for later")
                refreshUnsaved()
                return
            }
            do {
                let config = try AppConfig.load()
                let record = try MeetingStore.handoff(session: session, merged: merged, rawName: raw, config: config)
                WorkerQueue.shared.enqueue(record.dir)
            } catch {
                fail("Couldn't hand off the recording (\(error)). It is kept under Unsaved Recordings.")
            }
            refreshUnsaved()
        }
    }

    // MARK: - Unsaved recordings, reprocessing, processing status

    func refreshUnsaved() {
        let busy = savingIDs.union(recorder.session.map { [$0.id] } ?? [])
        unsaved = Recovery.unsavedSessions(excluding: busy)
        AppState.shared.onChange?()
    }

    func save(_ u: UnsavedRecording) {
        finish(u.session, askName: true)
    }

    func trash(_ u: UnsavedRecording) {
        // The note opened at the start goes too, unless something was written in it.
        if let note = u.session.info.notePath.map({ URL(fileURLWithPath: $0) }),
           MeetingStore.ownsNote(note, sessionID: u.session.id), MeetingStore.noteHasNoOwnNotes(note) {
            try? FileManager.default.trashItem(at: note, resultingItemURL: nil)
        }
        do {
            try FileManager.default.trashItem(at: u.session.dir, resultingItemURL: nil)
            Log.info("moved unsaved recording \(u.session.id) to the Trash")
        } catch {
            fail("Couldn't move the recording to the Trash: \(error)")
        }
        refreshUnsaved()
    }

    /// True (and says so) when the worker is on this meeting or has it queued: resetting its status
    /// now would be overwritten by the running worker.
    private func isQueued(_ record: MeetingRecord) -> Bool {
        let q = WorkerQueue.shared
        let ws = record.dir.standardizedFileURL
        guard q.current == ws || q.pending.contains(ws) || restoring.contains(ws) else { return false }
        fail("\(record.name) is being processed. Try again when its notes are ready.")
        return true
    }

    func reprocess(_ record: MeetingRecord) {
        guard !isQueued(record) else { return }
        guard record.hasAudio else {
            fail("The audio for \(record.name) is no longer available, so it can't be reprocessed.")
            return
        }
        let ws = record.dir.standardizedFileURL
        restoring.insert(ws)
        Archiver.queue.async {
            let result = Result { try Archiver.restoreWAV(record.dir) }
            DispatchQueue.main.async { [weak self] in
                defer { self?.restoring.remove(ws) }
                do {
                    try result.get()
                    try MeetingStore.resetForReprocess(record.dir)
                    WorkerQueue.shared.enqueue(record.dir)
                } catch {
                    self?.fail("Couldn't reprocess \(record.name): \(error)")
                }
            }
        }
    }

    func rerenderNote(_ record: MeetingRecord) {
        guard !isQueued(record) else { return }
        do {
            try MeetingStore.resetForRerender(record.dir)
            WorkerQueue.shared.enqueue(record.dir)
        } catch {
            fail("Couldn't update the note for \(record.name): \(error)")
        }
    }

    /// Lists the speakers (off the main thread), asks for names, saves the changed ones and updates the note.
    func nameSpeakers(_ record: MeetingRecord) {
        guard !isQueued(record) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let listed = Result { try SpeakerNaming.load(record.dir) }
            DispatchQueue.main.async {
                guard let self else { return }
                let speakers: [SpeakerNaming.Speaker]
                switch listed {
                case .failure(let error): return self.fail("Couldn't read the speakers of \(record.name): \(error)")
                case .success(let s): speakers = s
                }
                guard !speakers.isEmpty else { return self.warn("\(record.name) has no other speakers to name.") }
                guard let typed = SpeakerNaming.ask(record.name, speakers) else { return }
                let changes = SpeakerNaming.changes(speakers, typed: typed)
                // A reprocess may have been queued while the dialog was open.
                guard !changes.isEmpty, !self.isQueued(record) else { return }
                do {
                    try SpeakerNaming.save(changes, to: record.dir)
                } catch {
                    return self.fail("Couldn't save the speaker names for \(record.name): \(error)")
                }
                self.rerenderNote(record)
            }
        }
    }

    private func queueChanged() {
        if let ws = WorkerQueue.shared.current {
            island.setProcessing("Writing notes for \(MeetingStore.record(ws)?.name ?? ws.lastPathComponent)")
        } else {
            island.setProcessing(nil)
        }
    }

    static let stageNames = [
        "split": "Preparing audio", "asr": "Transcribing", "diarize": "Telling speakers apart",
        "merge": "Writing the transcript", "summarize": "Summarising", "format": "Writing the note",
    ]

    static func processingDetail() -> String {
        let q = WorkerQueue.shared
        guard let ws = q.current else { return "" }
        let stage = (MeetingStore.readStatus(ws)?["stage"] as? String).flatMap { stageNames[$0] } ?? "Starting"
        var parts = [stage]
        if let start = q.currentStartedAt { parts.append(IslandController.clock(Date().timeIntervalSince(start))) }
        if !q.pending.isEmpty { parts.append("\(q.pending.count) queued") }
        return parts.joined(separator: " · ")
    }

    private func workerFinished(_ ws: URL, _ outcome: WorkerQueue.Outcome) {
        let record = MeetingStore.record(ws)
        let name = record?.name ?? ws.lastPathComponent
        switch outcome {
        case .done:
            Notifier.post("Meeting notes ready: \(name)", "Click to open the note.", open: record?.notePath)
            if let note = record?.notePath {
                island.showDone(name: name) { NoteOpener.open(note) }
            }
            Archiver.queue.async {
                // A reprocess queued meanwhile needs the WAV; the next launch compresses it instead.
                let q = WorkerQueue.shared
                let stillNeeded = DispatchQueue.main.sync { q.current == ws || q.pending.contains(ws) }
                guard !stillNeeded else { return }
                do { try Archiver.compress(ws) } catch { Log.error("could not compress \(ws.lastPathComponent): \(error)") }
            }
        case .failed(let msg):
            fail("\(name): \(msg)")
        }
    }

    // MARK: - Preflight and messages

    func runPreflight(includeWorker: Bool) {
        DispatchQueue.global(qos: .userInitiated).async {
            let failures = Preflight.run(includeWorker: includeWorker)
            DispatchQueue.main.async {
                if failures.isEmpty {
                    LoginItem.registerIfNeeded()
                    Log.info("preflight passed")
                } else {
                    let msg = failures.joined(separator: "; ")
                    Log.error("preflight: \(msg)")
                    AppState.shared.lastError = msg
                    Notifier.post("GhostNotes needs attention", failures.joined(separator: "\n"))
                }
            }
        }
    }

    /// Something went wrong: shown in the menu and as a notification, never blocking the hotkey.
    private func fail(_ msg: String) {
        Log.error(msg)
        AppState.shared.lastError = msg
        Notifier.post("GhostNotes", msg)
    }

    private func warn(_ msg: String) {
        Log.info("warning: \(msg)")
        AppState.shared.lastError = msg
        Notifier.post("GhostNotes", msg)
    }
}
