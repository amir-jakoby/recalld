import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import RecalldReplay
import Testing

@testable import RecalldUI

struct ScreenIndexTests {
    private let now = Timestamp.now - 10_000
    private func frame(_ offset: Int64 = 0) -> Frame {
        Frame(
            timeMS: now + offset, monotonicNS: 1_000_000_000 + offset * 1_000_000,
            display: Display(uuid: "demo", width: 7680, height: 3240, scale: 2),
            bundle: "example.terminal", app: "Terminal", title: "Example")
    }

    private func reading(_ body: String, source: TextSource = .visionOCR) -> FrameText {
        FrameText(
            source: source, body: body,
            lines: [LineBox(start: 0, length: UInt32(body.utf8.count), minX: 0.12, minY: 0.24, maxX: 0.51, maxY: 0.28)])
    }

    @Test func aDetailedReadingSurvivesReopeningWithoutChangingSharedFramesOrRepeatingWrites() async throws {
        let store = try scratchStore()
        let coarse = Observation(.visionOCR, "original")
        try ReplayDriver(store: store).ingest([
            .frame(frame: frame()), .observation(frame: 0, value: coarse),
            .frame(frame: frame(1000)), .observation(frame: 1, value: coarse),
            .observation(frame: 1, value: Observation(.axLite, "accessibility")),
        ])
        let writer = HUDArchive(store: store)
        let query = SearchRequest(query: "sample", source: .screen, language: .en)
        #expect(try await writer.search(query, cursor: nil).results.isEmpty)
        let row = reading("sample --port=3030")
        #expect(try await writer.indexScreenText(row, frameID: 2, timeMS: now + 1000))
        #expect(try await !writer.indexScreenText(row, frameID: 2, timeMS: now + 1000))
        let reader = HUDArchive(store: try DatabaseStore(store.paths))
        let results = try await reader.search(query, cursor: nil).results
        #expect(results.map(\.id) == ["o8"])
        #expect(try await reader.search(.init(query: "original"), cursor: nil).results.first?.id == "o8")
        #expect(try await reader.search(.init(query: "sample", source: .meetings), cursor: nil).results.isEmpty)
        #expect(try await reader.context(frameID: 1)?.text(.visionOCR)?.body == "original")
        let detail = try #require(try await reader.context(frameID: 2))
        #expect(detail.text(.axLite)?.body == "accessibility")
        #expect(detail.geometry == row)
        #expect(try await !reader.indexScreenText(reading("never written"), frameID: 2, timeMS: now + 1000))
    }

    @Test func borrowingSelectionGeometryNeverIndexesAnotherScreensText() async throws {
        let store = try scratchStore()
        let donor = reading("donor only")
        try ReplayDriver(store: store).ingest([
            .frame(frame: frame()),
            .observation(frame: 0, value: Observation(.visionOCR, donor.body, lines: donor.lines)),
            .frame(frame: frame(1000)),
        ])
        let archive = HUDArchive(store: store)
        let context = try #require(try await archive.context(frameID: 2))
        let borrowed = try #require(context.geometry)
        #expect(borrowed.body == donor.body)
        #expect(try await !archive.indexScreenText(borrowed, frameID: 2, timeMS: now + 1000))
        let detail = Observation(
            .visionOCR, "inspected",
            lines: [
                LineBox(start: 0, length: 9, minX: 0.1, minY: 0.8, maxX: 0.6, maxY: 0.86)
            ])
        let enriched = await ScreenTextDetail.adding([detail], to: context)
        let exact = try #require(enriched.geometry)
        #expect(try await archive.indexScreenText(exact, frameID: 2, timeMS: now + 1000))
        #expect(try await archive.search(.init(query: "inspected"), cursor: nil).results.first?.id == "o8")
        #expect(try await archive.search(.init(query: "donor"), cursor: nil).results.first?.id == "o4")
    }

    @Test func inspectionsRespectRetentionExclusionsAndIdentity() async throws {
        let store = try scratchStore()
        var old = frame()
        old.timeMS -= 3 * 86_400_000
        try ReplayDriver(store: store).ingest([.frame(frame: old), .frame(frame: frame(1000))])
        let archive = HUDArchive(store: store)
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE retention_policies SET max_age_days=1 WHERE tier='text'")
        }
        let text = reading("בדיקת deployment", source: .paddleOCRHe)
        #expect(try await !archive.indexScreenText(text, frameID: 1, timeMS: old.timeMS))
        #expect(try await !archive.indexScreenText(text, frameID: 2, timeMS: now))
        #expect(try await !archive.indexScreenText(text, frameID: 3, timeMS: now + 1000))
        #expect(try await !archive.indexScreenText(reading("AX", source: .axLite), frameID: 2, timeMS: now + 1000))
        #expect(try await archive.indexScreenText(text, frameID: 2, timeMS: now + 1000))
        #expect(try await archive.search(.init(query: "בדיקת", language: .he), cursor: nil).results.first?.id == "o10")
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO capture_exclusions(rule_type,pattern) VALUES('bundle_id','example.terminal')")
        }
        #expect(try await !archive.indexScreenText(reading("excluded"), frameID: 2, timeMS: now + 1000))
        #expect(try await archive.search(.init(query: "excluded"), cursor: nil).results.isEmpty)
    }

    @Test func englishZoomOnSkippedBilingualFrameKeepsBorrowedHebrewSelectableAndNeverPersistsDonor() async throws {
        let store = try scratchStore()
        let donorEn = Observation(
            .visionOCR, "donor english",
            lines: [LineBox(start: 0, length: 13, minX: 0.05, minY: 0.2, maxX: 0.4, maxY: 0.26)])
        let donorHeText = "שלום מערכת"
        let donorHe = Observation(
            .paddleOCRHe, donorHeText,
            lines: [
                LineBox(start: 0, length: UInt32(donorHeText.utf8.count), minX: 0.6, minY: 0.2, maxX: 0.9, maxY: 0.26)
            ])
        try ReplayDriver(store: store).ingest([
            .frame(frame: frame()),
            .observation(frame: 0, value: donorEn),
            .observation(frame: 0, value: donorHe),
            .frame(frame: frame(1000)),
        ])
        let archive = HUDArchive(store: store)
        let zoomedEn = FrameText(
            source: .visionOCR, body: "zoomed english",
            lines: [LineBox(start: 0, length: 14, minX: 0.05, minY: 0.2, maxX: 0.4, maxY: 0.26)])
        #expect(try await archive.indexScreenText(zoomedEn, frameID: 2, timeMS: now + 1000))

        let reopened = HUDArchive(store: try DatabaseStore(store.paths))
        let context = try #require(try await reopened.context(frameID: 2))
        let vision = try #require(context.text(.visionOCR))
        #expect(vision.body == "zoomed english" && !vision.isBorrowed)
        let borrowedHe = try #require(context.text(.paddleOCRHe))
        #expect(borrowedHe.body == donorHeText && borrowedHe.isBorrowed)
        let regions = ScreenTextDetail.hebrewRegions(in: context)
        #expect(!regions.isEmpty)
        #expect(regions.contains { $0.intersects(CGRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0)) })
        #expect(try await !archive.indexScreenText(borrowedHe, frameID: 2, timeMS: now + 1000))
        #expect(try await reopened.search(.init(query: "שלום", language: .he), cursor: nil).results.map(\.id) == ["o6"])
    }

    @Test func recoveringLocationsForIdenticalTextPersistsOnceWithoutDroppingSelectableLines() async throws {
        let store = try scratchStore()
        let plainText = "alpha\nbeta"
        let locatedFull = Observation(
            .visionOCR, "top_coarse\nbottom_keep",
            lines: [
                LineBox(start: 0, length: 10, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16),
                LineBox(start: 11, length: 11, minX: 0.1, minY: 0.8, maxX: 0.6, maxY: 0.86),
            ])
        try ReplayDriver(store: store).ingest([
            .frame(frame: frame()), .observation(frame: 0, value: Observation(.visionOCR, plainText)),
            .frame(frame: frame(1000)), .observation(frame: 1, value: locatedFull),
        ])
        let archive = HUDArchive(store: store)
        // A partial subset with no new text must not overwrite a fuller location-less text body.
        let subsetOnly = FrameText(
            source: .visionOCR, body: "alpha",
            lines: [LineBox(start: 0, length: 5, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16)])
        #expect(try await !archive.indexScreenText(subsetOnly, frameID: 1, timeMS: now))
        #expect(try await archive.context(frameID: 1)?.text(.visionOCR)?.body == plainText)

        // Identical text WITH recovered locations persists once and is idempotent on repeat.
        let locatedSame = FrameText(
            source: .visionOCR, body: plainText,
            lines: [
                LineBox(start: 0, length: 5, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16),
                LineBox(start: 6, length: 4, minX: 0.1, minY: 0.2, maxX: 0.4, maxY: 0.26),
            ])
        #expect(try await archive.indexScreenText(locatedSame, frameID: 1, timeMS: now))
        #expect(try await !archive.indexScreenText(locatedSame, frameID: 1, timeMS: now))
        let reopened = HUDArchive(store: try DatabaseStore(store.paths))
        #expect(try await reopened.context(frameID: 1)?.geometry == locatedSame)

        // A partial zoomed reading racing against full-screen located text keeps uncovered lines selectable.
        let partialZoom = FrameText(
            source: .visionOCR, body: "top_sharp",
            lines: [LineBox(start: 0, length: 9, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16)])
        #expect(try await archive.indexScreenText(partialZoom, frameID: 2, timeMS: now + 1000))
        #expect(try await !archive.indexScreenText(partialZoom, frameID: 2, timeMS: now + 1000))
        let merged = try #require(try await reopened.context(frameID: 2)?.geometry)
        #expect(merged.body == "top_sharp\nbottom_keep")
        #expect(merged.lines.count == 2)
    }
}
