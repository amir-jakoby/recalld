import Foundation
import RecalldCore
import Testing

enum MovieVerification {
    // Parse top-level atom sizes. A matching string inside compressed media isn't an atom.
    static func fragments(_ bytes: Data) throws -> [Int] {
        var offset = 0
        var atoms = [String]()
        var fragments = [Int]()
        func size(_ range: Range<Int>) -> UInt64 {
            bytes[range].reduce(0) { $0 << 8 | UInt64($1) }
        }
        while offset < bytes.count {
            let remaining = bytes.count - offset
            try #require(remaining >= 8)
            let name = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var length = size(offset..<(offset + 4))
            let header = length == 1 ? 16 : 8
            try #require(remaining >= header)
            if length == 1 { length = size((offset + 8)..<(offset + 16)) }
            if length == 0 { length = UInt64(remaining) }
            try #require(length >= header && length <= remaining)
            if name == "moof" { fragments.append(offset) }
            atoms.append(name)
            offset += Int(length)
        }
        try #require(atoms.first == "ftyp")
        try #require(atoms.prefix(while: { $0 != "moof" }).contains("moov"))
        try #require(fragments.count >= 2)
        return fragments
    }

    static func decode(_ movie: URL) throws {
        func runStatus(_ command: [String]) throws -> (Int32, Data) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = command
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        }
        func run(_ command: [String]) throws -> Data {
            let (status, data) = try runStatus(command)
            try #require(status == 0, "\(command[0]) failed")
            return data
        }
        let data = try run([
            "ffprobe", "-v", "error", "-select_streams", "v:0", "-count_frames",
            "-show_entries", "stream=codec_name,nb_read_frames,duration", "-of", "json", movie.path,
        ])
        let probe = try JSONDecoder().decode(Object.self, from: data)
        let stream = try #require(probe["streams"]?.array?.first?.object)
        #expect(stream["codec_name"] == .string("hevc"))
        #expect(stream["nb_read_frames"] == .string("18"))
        let duration = try #require(stream["duration"]?.string.flatMap(Double.init))
        // 18 samples spaced two seconds apart, with a one-second final hold.
        #expect(abs(duration - 35) < 0.01)
        let hwArgs = [
            "ffmpeg", "-v", "error", "-xerror", "-hwaccel", "videotoolbox", "-i", movie.path, "-f", "null", "-",
        ]
        let (hwStatus, _) = try runStatus(hwArgs)
        if hwStatus != 0 && ProcessInfo.processInfo.environment["CI"] != nil {
            // Virtualized CI runners can lack Apple Media Engine VideoToolbox passthrough; verify full HEVC decode in software.
            _ = try run(["ffmpeg", "-v", "error", "-xerror", "-i", movie.path, "-f", "null", "-"])
        } else {
            try #require(hwStatus == 0, "ffmpeg videotoolbox decode failed")
        }
    }
}
