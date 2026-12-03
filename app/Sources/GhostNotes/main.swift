import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator: Coordinator

    init(coordinator: Coordinator) {
        self.coordinator = coordinator
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        coordinator.prepareForTerminate() ? .terminateNow : .terminateLater
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // menu-bar only, no Dock icon
let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--selftest") {
    let out = i + 1 < arguments.count
        ? URL(fileURLWithPath: arguments[i + 1])
        : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ghostnotes-selftest.json")
    SelfTest.run(output: out)
    app.run()
}
if let i = arguments.firstIndex(of: "--e2e") {
    let out = i + 1 < arguments.count
        ? URL(fileURLWithPath: arguments[i + 1])
        : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ghostnotes-e2e.json")
    EndToEnd.run(output: out)
    app.run()
}
if let i = arguments.firstIndex(of: "--island-demo") {
    let step = i + 1 < arguments.count ? Double(arguments[i + 1]) ?? 3 : 3
    IslandDemo.run(stepSeconds: step)
    app.run()
}

// The login item and the crash-relaunch agent can both start the app; only one may own the hotkey.
let bundleID = Bundle.main.bundleIdentifier ?? "io.github.ritvikdayal.ghostnotes"
let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
if !others.isEmpty {
    Log.info("another GhostNotes is already running (pid \(others[0].processIdentifier)); exiting")
    exit(0)
}

let coordinator = Coordinator()
let delegate = AppDelegate(coordinator: coordinator)
app.delegate = delegate
let controller = StatusItemController(coordinator: coordinator)
coordinator.launch()
app.run()
