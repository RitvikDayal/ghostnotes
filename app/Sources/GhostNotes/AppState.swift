import Foundation

/// Main-thread UI state. Recording is tracked apart from processing and errors on purpose:
/// a busy or failed worker must never stop the hotkey from starting the next recording.
final class AppState {
    static let shared = AppState()

    var isRecording = false { didSet { onChange?() } }
    var recordingStartedAt: Date?
    /// Recordings stopped but not yet merged and handed off.
    var savingCount = 0 { didSet { onChange?() } }
    /// Shown in the menu until dismissed; never blocks recording.
    var lastError: String? { didSet { onChange?() } }

    var onChange: (() -> Void)?
}
