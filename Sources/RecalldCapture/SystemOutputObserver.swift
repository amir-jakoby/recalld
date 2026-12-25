import CoreAudio
import Foundation

enum OutputChange: Sendable { case processList, output }

/// Owned by AudioDeviceDriver. A failed query or listener installation must keep capture awake.
protocol OutputObserving: AnyObject {
    var monitoringComplete: Bool { get }
    func refresh(onChange: @escaping @Sendable (OutputChange) -> Void) throws -> Bool
}

extension OutputObserving {
    var monitoringComplete: Bool { true }
}

final class HALOutputObserver: OutputObserving {
    private var list: HALListener?
    private var outputs: [AudioObjectID: HALListener] = [:]
    private(set) var monitoringComplete = false

    func refresh(onChange: @escaping @Sendable (OutputChange) -> Void) throws -> Bool {
        if list == nil {
            list = try? HALListener(HAL.system, kAudioHardwarePropertyProcessObjectList) { onChange(.processList) }
        }
        monitoringComplete = list != nil
        let objects = try HAL.processes()
        let present = Set(objects)
        outputs = outputs.filter { present.contains($0.key) }
        var active = false
        for id in objects {
            // Subscribe before reading, including processes that have not played any audio yet.
            if outputs[id] == nil {
                outputs[id] = try? HALListener(id, kAudioProcessPropertyIsRunningOutput) { onChange(.output) }
            }
            if outputs[id] == nil { monitoringComplete = false }
            // A disappearing client must not mask a known player for the silence warning.
            do {
                let playing = try HAL.read(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))
                if playing != 0, try HAL.read(id, kAudioProcessPropertyPID, initial: pid_t(0)) != getpid() {
                    active = true
                }
            } catch {
                monitoringComplete = false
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
