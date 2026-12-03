import Foundation
import ServiceManagement

/// Thin wrapper around SMAppService.mainApp. SMAppService requires the binary to be running from
/// an installed .app bundle (Contents/MacOS/...) with a proper bundle identifier — running the
/// bare swiftc binary in dev throws. Every entry point here swallows failures into Log so a dev
/// run (or any registration hiccup) never blocks the rest of the app.
enum LoginItem {
    /// Registers as a login item, but only if not already registered/enabled. Safe to call on
    /// every launch — intended to be called once "first successful launch" is established by the
    /// caller (i.e. after preflight passes).
    static func registerIfNeeded() {
        let service = SMAppService.mainApp
        guard service.status == .notRegistered else {
            Log.info("login item registration skipped — status is \(service.status)")
            return
        }
        do {
            try service.register()
            Log.info("registered as login item")
        } catch {
            Log.error("login item registration failed: \(error)")
        }
    }

    static var isEnabled: Bool {
        switch SMAppService.mainApp.status {
        case .enabled: return true
        default: return false
        }
    }

    /// Toggles the login item on/off. Failures are logged, never thrown/crashed on.
    static func toggle() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                Log.info("unregistered login item")
            } else {
                try service.register()
                Log.info("registered login item")
            }
        } catch {
            Log.error("login item toggle failed: \(error)")
        }
    }
}
