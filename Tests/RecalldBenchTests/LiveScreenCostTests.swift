import CoreGraphics
import CoreText
import Darwin
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

/// Exercise full-screen extraction without reading the desktop, a database or any real text.
/// Compare UTF-8 bytes and every box outside each timed interval.
extension PerformanceTests {
    private static func screenForOCR(hebrew: Bool, edit: Int) throws -> CGImage {
        let width = 3456, height = 2234
        let canvas = try StillStore.canvas(width: width, height: height)
        canvas.setFillColor(gray: 0.06, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Menlo" as CFString, 34, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1),
        ]
        for row in 0..<(hebrew ? 10 : 36) {
            let suffix = row == 2 ? edit : row
            let text =
                hebrew
                ? "Build \(row)     שלום עולם   בדיקה מספר \(suffix)       review pending"
                : "Project Atlas  \(row)  Review the local build and search the selected text.  Item \(suffix)  status ready.  End of line."
            let line = NSAttributedString(string: text, attributes: attributes)
            canvas.textPosition = CGPoint(x: 60, y: height - 100 - 58 * row)
            CTLineDraw(CTLineCreateWithAttributedString(line), canvas)
        }
        return try #require(canvas.makeImage())
    }

    private static func ownEnergy() throws -> UInt64 {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        try #require(result == 0)
        return info.ri_energy_nj
    }

    @Test func liveScreenExtractionCost() async throws {
        let env = ProcessInfo.processInfo.environment
        let models = LocalModels(
            root: env["RECALLD_PERF_MODELS"].map { URL(filePath: $0) } ?? RecalldPaths.testScratch("models"))
        let pipeline = BilingualOCRPipeline(models: models)
        let rounds = Bench.stress ? 24 : 6
        for hebrew in [false, true] where !hebrew || models.rivokReady {
            let pages = try [0, 1].map { try Self.screenForOCR(hebrew: hebrew, edit: $0) }
            var hints = OCRHints(hebrewApp: hebrew)
            var expected = [[Observation]]()
            for image in pages {
                let ref = await pipeline.recognize(image, hints: hints)
                try #require(!ref.failed && ref.observations.count == (hebrew ? 2 : 1))
                try #require(!ref.observations[0].lines.isEmpty)
                expected.append(ref.observations)
            }
            hints.source = .liveRing
            let key = LiveVisionReuse.Key(segmentID: 1, chunkID: 1, hints: hints)
            var slots: [LiveVisionSlot] = []
            for i in -2..<rounds {
                let page = (i + 2) % 2
                let image = pages[page]
                let slot = LiveVisionSlot()
                slot.prepare(key)
                let exact = i >= 0 && i % 3 == 0
                // A, B, A with an exact match two slots back. Otherwise use the changed-row path.
                let prior = exact ? slots.first : slots.last
                hints.liveVision = LiveVisionReuse(
                    key: key, target: slot, sourceHeight: image.height, source: prior,
                    changedRows: exact ? 0..<0 : 160..<240)
                let before = EnergyCounters.shared.snapshot()
                let startEnergy = try Self.ownEnergy()
                let start = Bench.Instant()
                let result = await pipeline.recognize(image, hints: hints)
                let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start.cpu
                let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start.wall
                let energy = try Self.ownEnergy() - startEnergy
                let after = EnergyCounters.shared.snapshot()
                try #require(after.liveBilingualExact - before.liveBilingualExact == (exact && hebrew ? 1 : 0))
                let reference = expected[page]
                try #require(!result.failed && result.observations.count == reference.count)
                for (a, b) in zip(result.observations, reference) {
                    try #require(a.source == b.source && a.text.utf8.elementsEqual(b.text.utf8) && a.lines == b.lines)
                }
                slots.append(slot)
                if slots.count > 2 { slots.removeFirst().retire() }
                if i >= 0 {
                    print(
                        "SCREEN lang=\(hebrew ? "mixed" : "en") exact=\(exact) lines=\(reference[0].lines.count)"
                            + " cpu_ns=\(cpu) wall_ns=\(wall) energy_nj=\(energy)")
                }
            }
            if hebrew {
                // Never reuse a previous load's second recognition after model unload,
                // even when the exact pixel proof and the English result are still valid.
                await pipeline.releaseMemory()
                let before = EnergyCounters.shared.snapshot()
                hints.liveVision = LiveVisionReuse(
                    key: key, target: LiveVisionSlot(), sourceHeight: pages[1].height,
                    source: slots.last, changedRows: 0..<0)
                let fresh = await pipeline.recognize(pages[1], hints: hints)
                let after = EnergyCounters.shared.snapshot()
                try #require(!fresh.failed && fresh.observations.count == 2)
                #expect(fresh.observations[1].lines == expected[1][1].lines)
                #expect(after.liveBilingualExact == before.liveBilingualExact)
                #expect(after.hebrewWorkerLoads > before.hebrewWorkerLoads)
            }
            slots.forEach { $0.retire() }
        }
        await pipeline.releaseMemory()
    }
}
