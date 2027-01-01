import CoreAudio
import Foundation
import Testing

@testable import RecalldCapture

/// Emulates Core Audio's fixed-size process properties without opening a device or reading any windows.
private enum ProcessFixture: AudioProcessReading {
    static let own: AudioObjectID = 1
    static let daemon: AudioObjectID = 2
    static let stopped: AudioObjectID = 3
    static let exited: AudioObjectID = 4
    static let speaking: AudioObjectID = 5
    static let muted: AudioObjectID = 6
    static let music: AudioObjectID = 7

    static func read<T: HALPropertyValue & BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T
    ) throws -> T {
        if selector == kAudioProcessPropertyPID {
            guard object != exited, MemoryLayout<T>.size == 4, let pid = pid_t(object + 100) as? T else {
                throw AudioCaptureError.unsupportedFormat
            }
            return pid
        }
        let flag: UInt32
        switch selector {
        case kAudioProcessPropertyIsRunning: flag = object == stopped ? 0 : 1
        case kAudioProcessPropertyIsRunningInput: flag = object == muted || object == music ? 0 : 1
        case kAudioProcessPropertyIsRunningOutput: flag = 1
        default: throw AudioCaptureError.unsupportedFormat
        }
        guard let value = flag as? T else { throw AudioCaptureError.unsupportedFormat }
        return value
    }

    static func bundleID(_ object: AudioObjectID) -> String {
        switch object {
        case daemon: "com.apple.CoreSpeech"
        case muted: "us.zoom.xos"
        default: "org.example.synthetic"
        }
    }
}

struct ExternalCallTests {
    private typealias Fixture = ProcessFixture

    @Test func nonOptionalPIDAndActiveInputSurviveStaleAudioObjects() throws {
        #expect(try Fixture.processID(Fixture.speaking) == 105)
        let skipped = [Fixture.own, Fixture.daemon, Fixture.stopped, Fixture.exited]
        func active(_ ids: [AudioObjectID]) -> Bool {
            MacCaptureEnvironment.hasActiveExternalCall(ids, ownPID: 101, hardware: Fixture.self) { _, _ in
                Issue.record("Unexpected call-window lookup")
                return false
            }
        }
        #expect(!active(skipped))
        #expect(active(skipped + [Fixture.speaking]))
    }

    @Test func mutedOutputRequiresASupportedAppAndAnOpenCallWindow() {
        func active(_ id: AudioObjectID, window: Bool) -> Bool {
            MacCaptureEnvironment.hasActiveExternalCall([id], ownPID: 101, hardware: Fixture.self) { pid, bundle in
                #expect(pid == 106)
                #expect(bundle == "us.zoom.xos")
                return window
            }
        }
        #expect(!active(Fixture.music, window: true))
        #expect(!active(Fixture.muted, window: false))
        #expect(active(Fixture.muted, window: true))
    }

    @Test func externalCallDefersPausedScreenIndexingAcrossPowerAndDisplayChanges() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.clock.state.withLock { $0.inExternalCall = true }
        try await capture.start()
        await test.screens.send(captureFrame(1, pixels: try capturePixels()))
        try await eventually { try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1 }
        try await capture.pause()
        try await capture.setIndexWhilePaused(true)
        test.clock.state.withLock { $0.batteryPercent = 80 }
        await capture.handle(.powerChanged)
        await capture.handle(.displayChanged)
        await capture.waitForIndexing()
        #expect(await test.ocr.calls.isEmpty)
        #expect(try test.count("SELECT count(*) FROM meetings") == 0)
        test.clock.state.withLock { $0.inExternalCall = false }
        await capture.tick()
        await capture.waitForIndexing()
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='done'") == 1)
        #expect(await test.screens.active == false)
        #expect(await test.system.active == false)
        try await capture.stop()
    }
}
