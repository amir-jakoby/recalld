import Darwin
import Foundation
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

private struct SplitMix64: RandomNumberGenerator {
    let seed: UInt64
    private var state: UInt64

    init() throws {
        if let raw = ProcessInfo.processInfo.environment["RECALLD_SEED"] {
            let hex = raw.lowercased().hasPrefix("0x")
            seed = try #require(UInt64(raw.dropFirst(hex ? 2 : 0), radix: hex ? 16 : 10))
        } else {
            seed = 0x5243_4C31
        }
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func index(_ count: Int) -> Int { Int(next() % UInt64(count)) }
}

struct FormatRobustnessTests {
    private func box(_ start: UInt32, _ length: UInt32, flipX: Bool = false, flipY: Bool = false) -> LineBox {
        LineBox(
            start: start, length: length, minX: flipX ? 1 : 0, minY: flipY ? 1 : 0,
            maxX: 0.8, maxY: 0.75)
    }

    private func valid(_ lines: [LineBox]) -> Bool {
        var end: UInt64 = 0
        for line in lines {
            guard line.minX <= line.maxX, line.minY <= line.maxY, line.start >= end else { return false }
            end = UInt64(line.start) + UInt64(line.length)
            if end > UInt32.max { return false }
        }
        return true
    }

    @Test func binaryLayoutAndHighlights() throws {
        var random = try SplitMix64()
        for iteration in 0..<2_048 {
            let context: Comment = "seed \(random.seed), iteration \(iteration)"
            var lines = [box(0, 8), box(9, 4)]
            var offset: UInt32 = 14
            for _ in 0..<random.index(12) {
                let length = UInt32(random.index(128))
                let x = Double(random.index(65_536)) / 65535
                let y = Double(random.index(65_536)) / 65535
                lines.append(LineBox(start: offset, length: length, minX: x, minY: y, maxX: 1, maxY: 1))
                offset += length + UInt32(random.index(4))
            }
            if iteration.isMultiple(of: 2) { lines.append(box(.max - 2, 2)) }
            let encoded = try RCL1Codec.encode(lines)
            let decoded = try RCL1Codec.decode(encoded)
            #expect(decoded == lines, context)
            #expect(valid(decoded), context)
            // The first line is "שלום". Odd offsets deliberately split a UTF-8 scalar.
            let start = iteration % 3 == 0 ? 1 : random.index(Int(offset))
            let end = start + random.index(32)
            let expected = lines.filter {
                max(start, Int($0.start)) < min(end, Int($0.start) + Int($0.length))
            }
            #expect(RCL1Codec.highlights(decoded, matching: start..<end) == expected, context)

            let bad = [box(9, 1, flipX: true), box(9, 1, flipY: true), box(3, 2), box(.max, 1)]
            var broken = lines
            broken[1] = bad[iteration % bad.count]
            if iteration % bad.count == 2 { broken.swapAt(0, 1) }
            #expect(throws: ArchiveError.invalid, context) { try RCL1Codec.encode(broken) }

            var blob = encoded
            let mutation = iteration % 12
            switch mutation {
            case 0...2:
                let count = [UInt32.max, 0x7FFF_FFFF, 0x1000_0000][mutation]
                for i in 0..<4 { blob[4 + i] = UInt8(truncatingIfNeeded: count >> (8 * i)) }
            case 3: blob = blob.prefix(random.index(8))
            case 4: blob = blob.prefix(8 + random.index(blob.count - 8))
            case 5: blob.append(0)
            case 6: blob[17] = 255  // minX > maxX
            case 7: blob[19] = 255  // minY > maxY
            case 8: blob[8] = 10  // the second record starts before the first
            case 9: blob.replaceSubrange(8..<12, with: repeatElement(UInt8.max, count: 4))
            case 10: blob[0] = 0
            default:
                for _ in 0...random.index(12) {
                    let index = random.index(blob.count)
                    blob[index] ^= UInt8(truncatingIfNeeded: random.next())
                }
            }
            do {
                let result = try RCL1Codec.decode(blob)
                #expect(mutation == 11, context)
                #expect(valid(result), context)
                #expect(try RCL1Codec.encode(result) == blob, context)
            } catch let error as ArchiveError {
                #expect(error == .damaged, context)
            }
        }
    }

    @Test func hebrewLineBoundaries() throws {
        let replay = ReplayDriver(store: try CoreTests().store)
        let frame = try #require(Fixtures.sample("שלום").first)
        func publish(_ line: LineBox) throws {
            try replay.ingest([frame, .observation(frame: 0, value: Observation(.visionOCR, "שלום", lines: [line]))])
        }
        try publish(box(2, 6))
        for invalid in [box(1, 1), box(0, 3), box(6, 4)] {
            #expect(throws: ArchiveError.invalid) { try publish(invalid) }
        }
    }

    @Test func bilingualQueries() throws {
        var random = try SplitMix64()
        let store = try CoreTests().store
        let replay = ReplayDriver(store: store)
        try replay.ingest(Fixtures.load("bilingual-meeting"))
        try replay.ingest(Fixtures.sample("שלום deploy café cafe\u{301} \"quoted\""))
        let service = try SearchService(store: DatabaseStore(store.paths))
        let atoms = [
            "a", "ab", "ש", "של", "שָׁלוֹם", "deploy", "AND", "OR", "NOT", "NEAR", "^", "*", "\"", "(", ")", ":",
            "café", "cafe\u{301}", "\u{301}", "a\"\u{301}b", "💻", "\"quoted\"", "x-y", "שלום", "\"\"\"", "x:y",
        ]
        var queries = atoms
        var seen = Set(atoms.map { Data($0.utf8) })
        while queries.count < 512 {
            var query = ""
            for _ in 0..<(2 + random.index(6)) {
                if !query.isEmpty && random.index(3) == 0 { query += " " }
                query += atoms[random.index(atoms.count)]
            }
            if seen.insert(Data(query.utf8)).inserted { queries.append(query) }
        }
        for mode in ["substring", "words"] {
            for (index, query) in queries.enumerated() {
                do {
                    let result = try service.call(.search, ["query": .string(query), "mode": .string(mode)])
                    #expect(result["items"]?.array != nil)
                } catch {
                    Issue.record("seed \(random.seed), query \(index), \(mode) failed with \(error)")
                    return
                }
            }
            let report = try store.verifyIntegrity()
            #expect(report.isOK && report.fts5Tables.count == 4)
        }
    }

    private final class BundleMarker {}

    private static var cli: URL {
        Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "recalld-cli")
    }

    // Replace the exit-test process so Swift Testing observes the CLI's own status and pipes.
    private static func runCLI(_ args: [String]) throws {
        let argv = ([cli.path] + args).map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        _ = execv(cli.path, argv)
        throw ArchiveError.unavailable
    }

    @Test func invalidCommandExitsWithJSON() async throws {
        let result = await #expect(processExitsWith: .exitCode(1), observing: [\.standardOutputContent]) {
            try FormatRobustnessTests.runCLI(["unknown", "--json"])
        }
        let data = try #require(result?.standardOutputContent)
        #expect(try JSONDecoder().decode(Object.self, from: Data(data)) == ["error": .string("INVALID_ARGUMENT")])
    }

    @Test func invalidMCPOptionsKeepStdoutEmpty() async throws {
        let result = await #expect(
            processExitsWith: .exitCode(1), observing: [\.standardOutputContent, \.standardErrorContent]
        ) {
            try FormatRobustnessTests.runCLI(["mcp", "--verify", "--json"])
        }
        #expect(result?.standardOutputContent.isEmpty == true)
        let data = try #require(result?.standardErrorContent)
        #expect(try JSONDecoder().decode(Object.self, from: Data(data)) == ["error": .string("INVALID_ARGUMENT")])
    }
}
