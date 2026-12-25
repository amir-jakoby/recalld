import AVFAudio
import AudioToolbox
import Foundation
import GRDB
import RecalldCore
import Testing

@testable import RecalldCapture

func captureStore() throws -> DatabaseStore {
    let home = try RecalldPaths.resolve().home.appending(path: UUID().uuidString)
    return try DatabaseStore(RecalldPaths(home: home), readOnly: false)
}

func tone(_ channel: AudioChannel, start: Int64, rate: Int = 48_000, ms: Int = 1000, dropped: Bool = false) -> PCMBlock
{
    let samples = (0..<(rate * ms / 1000)).map { Float(sin(Double($0) * 440 * .pi * 2 / Double(rate))) * 0.2 }
    return PCMBlock(
        channel: channel, sampleRate: rate, timeMS: 10_000 + start,
        monotonicNS: start * 1_000_000, samples: samples, discontinuity: dropped)
}

struct AudioChunkTests {
    @Test func twoChannelsRouteChangeAndPlayback() async throws {
        let store = try captureStore()
        var type = kAudioFormatMPEG4AAC
        var bytes: UInt32 = 0
        let aac = AudioFormatGetPropertyInfo(kAudioFormatProperty_Encoders, 4, &type, &bytes) == 0 && bytes != 0
        let writer = AudioChunkWriter(store: store, encoding: aac ? .aac : .pcm)
        try await writer.append(tone(.system, start: 0), meetingID: nil)
        try await writer.append(tone(.mic, start: 300), meetingID: nil)
        // Reuse the converter for repeated sizes, then shrink and grow across a short packet.
        try await writer.append(tone(.system, start: 1000, ms: 400), meetingID: nil)
        try await writer.append(tone(.system, start: 1400, ms: 400), meetingID: nil)
        try await writer.append(tone(.system, start: 1800, ms: 50), meetingID: nil)
        try await writer.append(tone(.system, start: 1850, ms: 150), meetingID: nil)
        try await writer.append(tone(.system, start: 2300, rate: 44_100), meetingID: nil)
        try await writer.append(tone(.mic, start: 1550, dropped: true), meetingID: nil)
        try await writer.seal()
        let files = try await store.pool.read { db -> [String] in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM audio_segments ORDER BY id")
            #expect(rows.map { $0["channel"] as String } == ["system", "mic", "system", "mic"])
            #expect(rows.map { $0["started_at_ms"] as Int } == [10_000, 10_300, 12_300, 11_550])
            #expect(rows.map { $0["ended_at_ms"] as Int } == [12_000, 11_300, 13_300, 12_550])
            #expect(rows.map { $0["sample_rate_hz"] as Int } == [48000, 48000, 44100, 48000])
            #expect(rows.allSatisfy { $0["status"] as String == "finalized" && $0["byte_size"] as Int > 0 })
            #expect(
                try String.fetchAll(db, sql: "SELECT reason FROM capture_gaps ORDER BY id")
                    == ["audio_discontinuity", "audio_overrun"])
            return rows.map { $0["file_rel_path"] }
        }
        for (i, name) in files.enumerated() {
            let url = try store.paths.mediaFile(name, audio: true)
            let file = try AVAudioFile(forReading: url)
            #expect(
                file.fileFormat.streamDescription.pointee.mFormatID
                    == (aac ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM))
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            #expect(abs(seconds - (i == 0 ? 2 : 1)) < 0.1)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
            let buffer = try file.read(frameCount: 8000)
            #expect(buffer.frameLength > 0)
        }
    }
}
