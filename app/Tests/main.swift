import Foundation

var checks = 0
var failures = 0

func check(_ cond: @autoclosure () throws -> Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
    checks += 1
    do {
        if try !cond() {
            failures += 1
            print("FAIL \(file):\(line) \(msg)")
        }
    } catch {
        failures += 1
        print("FAIL \(file):\(line) \(msg) threw \(error)")
    }
}

func test(_ name: String, _ body: () throws -> Void) {
    do { try body() } catch {
        failures += 1
        print("FAIL \(name): threw \(error)")
    }
}

func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("gn-test-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// Spins the main run loop until `cond` holds or `timeout` passes (callbacks arrive on the main queue).
func waitUntil(_ timeout: TimeInterval = 10, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while !cond() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    return cond()
}

runConfigTests()
runNameTests()
runSilenceTests()
runTimelineAndMergeTests()
runMeetingStoreTests()
runRecoveryTests()
runWorkerQueueTests()
runFeatureTests()
runNoteTests()
runReviewTests()
runSpeakerNamingTests()

print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
