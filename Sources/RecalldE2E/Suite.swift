import AppKit
import Foundation

/// What every test is given.
struct Context: Sendable {
    let bundle: Bundled
    /// The path of this program, for the helper window and the helper player.
    let driver: String
}

@MainActor
struct TestCase {
    let name: String
    let tier: String
    /// True for a test that drives windows, which a locked screen stops.
    var needsDesktop = false
    let body: @MainActor (Context, Recorder) async throws -> Void
}

@MainActor
enum Suite {
    /// The switch for the tests that record the real screen and real audio.
    static let liveSwitch = "RECALLD_LIVE_E2E"

    static var all: [TestCase] { L1.tests + L2.tests }

    static func run(_ tests: [TestCase], context: Context, tier: String) async -> RunReport {
        var reports: [TestReport] = []
        var leaks: [String] = []
        let live = ProcessInfo.processInfo.environment[liveSwitch] == "1"
        for test in tests {
            let recorder = Recorder()
            let began = Date.now
            let front = NSWorkspace.shared.frontmostApplication
            FileHandle.standardError.write(Data("▸ \(test.name)\n".utf8))
            if test.tier == "l2", !live {
                recorder.skip(
                    test.name, "live capture is off. Set \(liveSwitch)=1 to record the real screen and audio.")
            } else {
                do {
                    try await test.body(context, recorder)
                } catch let stop as SkipTest {
                    recorder.skip(test.name, stop.reason)
                } catch let stop as Abort {
                    // `require` has already recorded the step that failed. A stop from anywhere
                    // else, such as a helper that never answers, is recorded here. Without this
                    // the test would keep only the checks that passed before it stopped.
                    let last = recorder.checks.last
                    if last?.status != .fail || last?.name != stop.reason {
                        recorder.fail("the test stopped early", stop.reason)
                    }
                } catch {
                    recorder.fail("unexpected error", "\(error)")
                }
            }
            // Seen live: the screen locked while a test was driving a window. Whatever failed
            // after that says nothing about the app, and the report must show why.
            if TestReport.status(of: recorder.checks) == .fail, test.needsDesktop,
                let blocker = Desktop.inspect().blocker
            {
                recorder.fail("the desktop stayed usable until the test ended", blocker)
            }
            // A test that fails half way must not hand its processes to the next one.
            leaks += await Ledger.sweep().map { "\(test.name): \($0)" }
            // Setup and Settings come to the front. The user's app gets its place back.
            if let front, !front.isTerminated,
                NSWorkspace.shared.frontmostApplication?.processIdentifier != front.processIdentifier
            {
                front.activate()
            }
            let report = TestReport(
                name: test.name, tier: test.tier, status: TestReport.status(of: recorder.checks),
                seconds: Date.now.timeIntervalSince(began), checks: recorder.checks,
                observations: recorder.observations)
            // Said at once, so a run that is stopped later has still told what it found.
            FileHandle.standardError.write(Data((report.lines.joined(separator: "\n") + "\n").utf8))
            reports.append(report)
        }
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        return RunReport(
            app: context.bundle.app.path, tier: tier, system: "macOS \(system)", tests: reports, leaks: leaks)
    }
}
