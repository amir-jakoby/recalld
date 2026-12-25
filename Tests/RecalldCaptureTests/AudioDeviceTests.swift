import Foundation
import RecalldCore
import Synchronization
import Testing

@testable import RecalldCapture

private final class SimulatedHAL: Sendable {
    struct State: Sendable {
        var history: [String] = []
        var callbacks: [@Sendable () -> Void] = []
        var excluded: Set<String> = []
    }
    let state = Mutex(State())
    let failAt: Int

    init(failAt: Int = -1) { self.failAt = failAt }

    final class Device: AudioDeviceSession {
        let owner: SimulatedHAL
        var ring = LockFreeAudioRing(capacity: 2, maxFrames: 8)
        var rate = 48_000
        init(owner: SimulatedHAL) { self.owner = owner }
        func open(excluding bundles: Set<String>, routeChanged: @escaping @Sendable () -> Void) throws {
            let number = owner.state.withLock {
                $0.history.append("open")
                $0.callbacks.append(routeChanged)
                $0.excluded = bundles
                return $0.callbacks.count
            }
            if number == owner.failAt { throw AudioCaptureError.unsupportedFormat }
        }
        func close() { owner.state.withLock { $0.history.append("close") } }
    }

    func device() -> any AudioDeviceSession { Device(owner: self) }
    var history: [String] { state.withLock { $0.history } }
    func signal(_ index: Int) { state.withLock { $0.callbacks[index] }() }
}

struct AudioDeviceTests {
    @Test(.timeLimit(.minutes(1))) func routeRebuildAndStaleCallbacks() async throws {
        let hal = SimulatedHAL(failAt: 3)
        let driver = AudioDeviceDriver(channel: .system, makeDevice: hal.device)
        let stream = try await driver.start(exclusions: ["org.example.synthetic"])
        var events = stream.makeAsyncIterator()
        #expect(hal.state.withLock { $0.excluded } == ["org.example.synthetic"])
        hal.signal(0)
        guard case .routeChanged = await events.next() else {
            Issue.record("route event missing")
            return
        }
        await driver.stop()
        #expect(hal.history == ["open", "close", "open", "close"])
        hal.signal(0)
        hal.signal(1)
        await #expect(throws: AudioCaptureError.unsupportedFormat) {
            try await driver.start(exclusions: [])
        }
        #expect(hal.history == ["open", "close", "open", "close", "open", "close"])
        #expect(await events.next() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func failedRebuildTerminates() async throws {
        let hal = SimulatedHAL(failAt: 2)
        let driver = AudioDeviceDriver(channel: .system, makeDevice: hal.device)
        let stream = try await driver.start(exclusions: [])
        hal.signal(0)
        var changes = 0
        var failures = 0
        for await event in stream {
            if case .routeChanged = event { changes += 1 }
            if case .unavailable = event { failures += 1 }
        }
        #expect(changes == 1 && failures == 1)
        #expect(hal.history == ["open", "close", "open", "close"])
    }

    @Test func silenceTransitions() {
        var detector = SilenceDetector()
        let quiet = [Float](repeating: 0, count: 8000)
        for _ in 0..<9 { #expect(detector.observe(quiet, rate: 8000) == nil) }
        #expect(detector.observe(quiet, rate: 8000) == true)
        #expect(detector.observe(quiet, rate: 8000) == nil)
        #expect(detector.observe([0.0002, -0.002], rate: 8000) == false)
        #expect(!detector.warning)
        // Quiet desk with no app playing audio must never warn, and clears an active warning.
        for _ in 0..<15 { #expect(detector.observe(quiet, rate: 8000, activeOutput: false) == nil) }
        #expect(!detector.warning)
    }

    @Test func meetingDetectionUsesExternalInputOnly() {
        let processes = [
            InputProcess(pid: 1, bundle: "unknown", running: true),
            InputProcess(pid: 2, bundle: "any.app", running: false),
            InputProcess(pid: 3, bundle: "ignored", running: true),
            InputProcess(pid: 4, bundle: RecalldPaths.development, running: true),
            InputProcess(pid: 5, bundle: "com.apple.CoreSpeech", running: true),
        ]
        let excluded = CaptureExclusions(bundles: ["ignored"]).bundles
        #expect(MeetingDetector.active(processes, excluding: excluded, ownPID: 1, previous: nil) == .idle)
        let active = processes + [InputProcess(pid: 8, bundle: "org.arbitrary", running: true)]
        let choice = MeetingDetector.active(active, excluding: excluded, ownPID: 1, previous: nil)
        #expect(choice == .input(8, bundle: "org.arbitrary"))
        #expect(MeetingDetector.active(active, excluding: excluded, ownPID: 9, previous: choice) == choice)
    }
}
