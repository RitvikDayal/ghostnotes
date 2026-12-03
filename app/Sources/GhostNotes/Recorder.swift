import AVFoundation
import CoreAudio
import Foundation

enum RecorderError: Error, CustomStringConvertible {
    case alreadyRecording
    case noInputs(String)

    var description: String {
        switch self {
        case .alreadyRecording: return "already recording"
        case .noInputs(let m): return "neither system audio nor the microphone could start: \(m)"
        }
    }
}

/// Captures system audio and the mic into a `RecordingSession`. Each leg is written as segments:
/// a mic route change or an output-device change closes the current segment and opens a new one,
/// so audio captured before the change is never truncated. Main thread only.
final class Recorder {
    private(set) var session: RecordingSession?
    private var tap: SystemAudioTap?
    private var mic: MicRecorder?
    private var systemWriter: LegWriter?
    private var micWriter: LegWriter?
    private var routeObserver: NSObjectProtocol?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var micRestart: DispatchWorkItem?
    private var systemRestart: DispatchWorkItem?

    /// Called on writer queues with the leg ("system" or "mic"), the RMS and the duration of each written buffer.
    var onLevel: ((String, Float, Double) -> Void)?
    /// Called on the main thread.
    var onWarning: ((String) -> Void)?

    var isRecording: Bool { session != nil }

    func start(in sessionsDir: URL = Paths.sessionsDir) throws -> RecordingSession {
        guard session == nil else { throw RecorderError.alreadyRecording }
        let s = try RecordingSession.create(in: sessionsDir)
        session = s
        let systemError = startSystemSegment()
        let micError = startMicSegment()
        if let systemError, let micError {
            session = nil
            try? FileManager.default.removeItem(at: s.dir)  // holds no audio yet
            throw RecorderError.noInputs("system: \(systemError); mic: \(micError)")
        }
        if let systemError { onWarning?("System audio is not being recorded (\(systemError)). Recording the microphone only.") }
        if let micError { onWarning?("The microphone is not being recorded (\(micError)). Recording system audio only.") }
        installObservers()
        Log.info("recording started → \(s.dir.path)")
        return s
    }

    /// Stops both legs and closes their files. Returns the session for merging; deletes nothing.
    func stopCapture() -> RecordingSession? {
        guard let s = session else { return nil }
        removeObservers()
        stopSystemLeg()
        stopMicLeg()
        s.markStopped()
        session = nil
        Log.info("capture stopped for \(s.id)")
        return s
    }

    // MARK: - Legs

    /// Returns an error description, or nil when the leg started.
    @discardableResult
    private func startSystemSegment() -> String? {
        guard let s = session else { return "no session" }
        let file = s.nextSegmentFile(leg: "system")
        do {
            let writer = try makeWriter(s.dir.appendingPathComponent(file), label: "system")
            let t = SystemAudioTap()
            t.onInvalidated = { [weak self] reason in self?.restartSystem(reason) }
            do {
                try t.start(writer: writer)
            } catch {
                writer.close()
                try? FileManager.default.removeItem(at: writer.url)
                throw error
            }
            tap = t
            systemWriter = writer
            s.addSegment(leg: "system", file: file)
            return nil
        } catch {
            Log.error("system leg failed to start: \(error)")
            return "\(error)"
        }
    }

    @discardableResult
    private func startMicSegment() -> String? {
        guard let s = session else { return "no session" }
        let file = s.nextSegmentFile(leg: "mic")
        do {
            let writer = try makeWriter(s.dir.appendingPathComponent(file), label: "mic")
            let m = MicRecorder()
            do {
                try m.start(writer: writer)
            } catch {
                writer.close()
                try? FileManager.default.removeItem(at: writer.url)
                throw error
            }
            mic = m
            micWriter = writer
            s.addSegment(leg: "mic", file: file)
            return nil
        } catch {
            Log.error("mic leg failed to start: \(error)")
            return "\(error)"
        }
    }

    private func stopSystemLeg() {
        systemRestart?.cancel()
        systemRestart = nil
        tap?.stop()
        tap = nil
        systemWriter?.close()
        systemWriter = nil
    }

    private func stopMicLeg() {
        micRestart?.cancel()
        micRestart = nil
        mic?.stop()
        mic = nil
        micWriter?.close()
        micWriter = nil
    }

    private func makeWriter(_ url: URL, label: String) throws -> LegWriter {
        let w = try LegWriter(url: url, label: label)
        w.onLevel = { [weak self] rms, seconds in self?.onLevel?(label, rms, seconds) }
        let session = self.session
        let file = url.lastPathComponent
        w.onFirstSample = { host in
            DispatchQueue.main.async { session?.setOffset(file: file, firstSampleHost: host) }
        }
        w.onWriteError = { [weak self] error in
            DispatchQueue.main.async {
                self?.onWarning?("Audio is not being saved (\(label)): \(error.localizedDescription). Check free disk space.")
            }
        }
        return w
    }

    // MARK: - Device changes

    private func installObservers() {
        // Bursts of configuration changes are common (Bluetooth renegotiating), so restart once they settle.
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            Log.info("audio configuration changed: restarting the mic into a new segment")
            self.stopMicLeg()
            self.scheduleMicRestart(after: 0.4, retries: 3)
        }

        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restartSystem("default output device changed")
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, listener) == noErr {
            outputListener = listener
        }
    }

    /// New system-audio segment after a device change. Bluetooth often needs a moment to settle,
    /// so a failed start is retried a few times before giving up.
    private func restartSystem(_ reason: String) {
        guard isRecording else { return }
        Log.info("\(reason): restarting system audio into a new segment")
        stopSystemLeg()
        scheduleSystemRestart(after: 0.5, retries: 4)
    }

    private func scheduleSystemRestart(after delay: TimeInterval, retries: Int) {
        systemRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording, self.tap == nil else { return }
            if let err = self.startSystemSegment() {
                if retries > 0 {
                    self.scheduleSystemRestart(after: 2, retries: retries - 1)
                } else {
                    self.onWarning?("System audio stopped after an audio device change (\(err)). The microphone is still recording.")
                }
            }
        }
        systemRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleMicRestart(after delay: TimeInterval, retries: Int) {
        micRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording, self.mic == nil else { return }
            if let err = self.startMicSegment() {
                if retries > 0 {
                    self.scheduleMicRestart(after: 2, retries: retries - 1)
                } else {
                    self.onWarning?("The microphone stopped after an audio device change (\(err)). System audio is still recording.")
                }
            }
        }
        micRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func removeObservers() {
        if let obs = routeObserver {
            NotificationCenter.default.removeObserver(obs)
            routeObserver = nil
        }
        if let listener = outputListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, listener)
            outputListener = nil
        }
    }
}
