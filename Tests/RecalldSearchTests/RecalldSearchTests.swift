import Foundation
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Synchronization
import Testing

struct SearchTests {
    let db: DatabaseStore
    let replay: ReplayDriver
    let service: SearchService
    init() throws {
        let home = RecalldPaths.testScratch()
        db = try DatabaseStore(.init(home: home), readOnly: false)
        replay = ReplayDriver(store: db)
        service = try SearchService(store: DatabaseStore(db.paths))
    }

    func find(_ query: String, _ filters: Object = [:]) throws -> [Object] {
        var args = filters
        args["query"] = .string(query)
        return try service.call(.search, args)["items"]?.array?.compactMap(\.object) ?? []
    }

    @Test(arguments: [
        "error[E0382]", "C++", "token_claim", "https://example.test/repo", "podip", "🚀", "שלום", "ה-deploy",
        "token_claim C++",
    ])
    func literal(query: String) throws {
        for name in ["terminal-compiler-error", "hebrew-english-terminal", "hebrish-slack-ocr"] {
            let events = try Fixtures.load(name)
            try replay.ingest(events)
        }
        // Keep the short-query budget independent of runner scheduling. shortDeadline exercises expiry.
        let matching = SearchService(store: service.store, clock: VirtualClock())
        let page = try matching.call(.search, ["query": .string(query)])
        #expect(page["coverage"]?.object?["deadline_reached"] == .bool(false))
        #expect(page["items"]?.array?.first?.object != nil)
        #expect(try find("Podip").isEmpty)
    }

    @Test func unicode() throws {
        for body in ["ע 🚀 café", "ע 🚀 cafe\u{301}"] { try replay.ingest(Fixtures.sample(body)) }
        for query in ["café", "cafe\u{301}"] {
            let rows = try find(query)
            #expect(rows.count == 2)
            let matches = rows.compactMap { $0["matches"]?.array?.first?.object }
            #expect(matches.map { $0["utf8_start"] } == [.int(8), .int(8)])
            #expect(matches.map { $0["utf8_len"] } == [.int(6), .int(5)])
        }
    }

    @Test func wordsAndSmartCase() throws {
        try replay.ingest(Fixtures.sample("Rust Borrowed token_claim"))
        try replay.ingest(Fixtures.sample("borrowing Rust"))
        for order in ["recency", "relevance"] {
            let args: Object = ["mode": .string("words"), "order": .string(order)]
            #expect(try find("rust borr", args).count == 2)
            #expect(try find("token_claim", args).count == 1)
            #expect(try find("Rust OR nonsense", args).isEmpty)
            #expect(try find("\" OR *", args).isEmpty)
        }
        #expect(try find("Rust borrowed").isEmpty)
    }

    @Test func latePublication() throws {
        let a = try replay.ingest(Fixtures.sample("hit 1"))
        let b = try replay.ingest(Fixtures.sample("miss"))
        try replay.ingest(Fixtures.sample("hit 3"))
        let first = try service.call(.search, ["query": .string("hit"), "limit": .int(1)])
        let cursor = try #require(first["next_cursor"]?.string)
        try replay.publish(frameID: b[0], Observation(.paddleOCRHe, "hit late"))
        try replay.ingest(Fixtures.sample("hit new"))
        let second = try find("hit", ["cursor": .string(cursor)])
        #expect(second.map { $0["frame_id"] } == [.int(a[0])])
        #expect(throws: ArchiveError.expired) { try find("miss", ["cursor": .string(cursor)]) }
        #expect(try find("hit").count == 4)
    }

    @Test(arguments: [20, 40])
    func shortDeadline(stepMS: Int) throws {
        final class StepClock: RecalldCore.Clock {
            let nowMS: Int64 = 0
            let ticks = Mutex<Int64>(0)
            let stepNS: Int64
            init(stepMS: Int) { stepNS = Int64(stepMS) * 1_000_000 }
            var monotonicNS: Int64 {
                ticks.withLock { instant in
                    defer { instant += stepNS }
                    return instant
                }
            }
        }
        try replay.ingest(Fixtures.sample("זה ישן"))
        try replay.ingest(Fixtures.sample("זה חדש"))
        let timed = SearchService(store: service.store, clock: StepClock(stepMS: stepMS))
        let page = try timed.call(.search, ["query": .string("זה")])
        #expect(page["coverage"]?.object?["complete"] == .bool(false))
        #expect(page["coverage"]?.object?["deadline_reached"] == .bool(true))
        #expect(page["truncated"] == .bool(true))
        let first = try #require(page["items"]?.array)
        #expect(first.map { $0.object?["frame_id"] } == (stepMS == 20 ? [.int(2)] : []))
        let cursor = try #require(page["next_cursor"]?.string)
        let resumed = SearchService(store: service.store, clock: VirtualClock())
        let next = try resumed.call(.search, ["query": .string("זה"), "cursor": .string(cursor)])
        let remaining = try #require(next["items"]?.array)
        #expect((first + remaining).map { $0.object?["frame_id"] } == [.int(2), .int(1)])
        #expect(next["coverage"]?.object?["complete"] == .bool(true))
        #expect(next["coverage"]?.object?["deadline_reached"] == .bool(false))
        #expect(next["truncated"] == .bool(false))
        #expect(next["next_cursor"] == .null)
    }

    @Test func rankedAndGroupedPages() throws {
        try replay.ingest(Fixtures.load("dual-display-retina"))
        try replay.ingest(Fixtures.sample("mixed DPI mixed DPI"))
        for mode in ["words", "substring"] {
            var args: Object = ["query": .string("mixed"), "mode": .string(mode), "limit": .int(1)]
            if mode == "words" { args["order"] = .string("relevance") }
            let first = try service.call(.search, args)
            let cursor = try #require(first["next_cursor"]?.string)
            args["cursor"] = .string(cursor)
            let second = try service.call(.search, args)
            #expect(second["next_cursor"] == .null)
            let ids = [first, second].compactMap { $0["items"]?.array?.first?.object?["segment_id"]?.int }
            #expect(Set(ids) == [1, 2])
            let other = SearchService(store: db, scope: Scope(apps: ["test.Code"]))
            #expect(throws: ArchiveError.expired) { try other.call(.search, args) }
        }
    }

    @Test func transcriptCursorAndFilter() throws {
        try replay.ingest(Fixtures.load("bilingual-meeting"))
        let args: Object = ["query": .string("deploy"), "group_by": .string("none"), "limit": .int(1)]
        let first = try service.call(.search, args)
        let cursor = try #require(first["next_cursor"]?.string)
        let more = try service.call(.search, args.merging(["cursor": .string(cursor)]) { _, new in new })
        #expect(first["items"]?.array?.first?.object?["chunk_id"] == .int(3))
        #expect(more["items"]?.array?.first?.object?["chunk_id"] == .int(1))
        #expect(try find("deploy", ["sources": .array([.string("ax_lite")])]).isEmpty)
        #expect(try find("deploy", ["language": .string("he")]).count == 1)
    }

    @Test func titleURLAndQuerySafety() throws {
        try replay.ingest(Fixtures.load("terminal-compiler-error"))
        let hits = try find(
            "demo example.test borrow", ["app_name": .string("terminal"), "url_contains": .string("/repo")])
        let fields = hits.first?["matches"]?.array?.compactMap { $0.object?["field"]?.string }
        #expect(fields == ["window_title", "url", "text"])
        #expect(try find("demo", ["bundle_id": .string("test.Missing")]).isEmpty)
        #expect(try find("foo\"bar").isEmpty)
        #expect(try find("OR NOT NEAR()").isEmpty)
        #expect(throws: ArchiveError.invalid) { try find(" ") }
        #expect(throws: ArchiveError.invalid) { try find("demo", ["max_chars": .int(32001)]) }
    }

    @Test func budget() throws {
        let body = String(repeating: "e\u{301}א🚀", count: 450)
        try replay.ingest(Fixtures.sample(body))
        var args: Object = ["frame_id": .int(1), "max_chars": .int(501)]
        var combined = ""
        repeat {
            let page = try service.call(.frame, args)
            let text = try #require(page["items"]?.array?.first?.object?["text"]?.string)
            #expect(text.unicodeScalars.count <= 501)
            combined += text
            args["cursor"] = page["next_cursor"]?.string.map(JSON.string)
        } while args["cursor"] != nil
        #expect(combined.utf8.elementsEqual(body.utf8))
    }
}
