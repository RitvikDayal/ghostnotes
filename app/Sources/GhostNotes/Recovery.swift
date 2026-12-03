import Foundation

/// A recording that never reached a meeting workspace: the app quit or crashed mid-recording,
/// the name dialog was answered "Save Later", or the hand-off failed.
struct UnsavedRecording {
    let session: RecordingSession
    let duration: TimeInterval
    var startedAt: Date { session.info.startedAt }
}

/// Launch-time scan. Leftover sessions are listed for the user (never deleted or merged
/// automatically: a forgotten overnight recording would otherwise fill the disk), and meetings
/// whose processing was interrupted go back on the worker queue.
enum Recovery {
    static func unsavedSessions(in dir: URL = Paths.sessionsDir, excluding busy: Set<String> = []) -> [UnsavedRecording] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var found: [UnsavedRecording] = []
        for d in dirs where !busy.contains(d.lastPathComponent) {
            guard let s = try? RecordingSession.load(d) else { continue }
            let duration = s.estimatedDuration()
            if duration < 1 && !s.hasAudioFiles() {
                // Nothing was ever written (e.g. a start that failed). Anything with audio is listed, readable or not.
                try? fm.removeItem(at: d)
                continue
            }
            found.append(UnsavedRecording(session: s, duration: duration))
        }
        return found.sorted { $0.startedAt > $1.startedAt }
    }

    /// Meetings whose worker was interrupted (not done, not failed). Errors wait for a manual Reprocess.
    static func interruptedMeetings(_ records: [MeetingRecord]) -> [URL] {
        records.filter { !$0.isFinished }.map(\.dir)
    }
}
