import CoreAudio
import Foundation

/// Owned by AudioDeviceDriver. A failed query or listener installation must keep capture awake.
enum OutputChange: Sendable { case processList, output }

protocol OutputObserving: AnyObject {
    func refresh(onChange: @escaping @Sendable (OutputChange) -> Void) throws -> Bool
}

final class HALOutputObserver: OutputObserving {
    private var list: HALListener?
    private var outputs: [AudioObjectID: HALListener] = [:]

    func refresh(onChange: @escaping @Sendable (OutputChange) -> Void) throws -> Bool {
        if list == nil {
            list = try HALListener(HAL.system, kAudioHardwarePropertyProcessObjectList) { onChange(.processList) }
        }
        let objects = try HAL.processes()
        let present = Set(objects)
        outputs = outputs.filter { present.contains($0.key) }
        var active = false
        for id in objects {
            // Subscribe before reading, including processes that have not played any audio yet.
            if outputs[id] == nil {
                outputs[id] = try HALListener(id, kAudioProcessPropertyIsRunningOutput) { onChange(.output) }
            }
            let playing = try HAL.read(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))
            if playing != 0, try HAL.read(id, kAudioProcessPropertyPID, initial: pid_t(0)) != getpid() {
                active = true
            }
        }
        return active
    }
}

protocol PausableTap: AudioDeviceSession {
    func setRunning(_ running: Bool) throws
}

protocol MeetingAwareAudio: AudioCapturing {
    func setMeetingActive(_ active: Bool) async
}
