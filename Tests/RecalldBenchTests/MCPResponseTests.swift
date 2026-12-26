import Foundation
import MCP
import RecalldCore
import Testing

@testable import RecalldTool

private struct Disclosure: Equatable {
    let byteCount: Int
    let result: CallTool.Result

    static func reference(_ response: Object, error: Bool = false) throws -> Self {
        let audit = try encoded(response)
        var content: [Tool.Content] = []
        var fallback = response
        if let base64 = fallback.removeValue(forKey: "image_base64")?.string,
            let image = Data(base64Encoded: base64)
        {
            content.append(.image(image, mimeType: "image/jpeg"))
        }
        content.append(.text(String(decoding: try encoded(fallback), as: UTF8.self)))
        let result = try CallTool.Result(content: content, structuredContent: Value(encoding: response), isError: error)
        return Self(byteCount: audit.count, result: result)
    }

    static func current(_ response: Object, error: Bool = false) throws -> Self {
        var count = 0
        let result = try MemoryServer.reply(response, isError: error) { count = $0 }
        return Self(byteCount: count, result: result)
    }
}

private func timelineReply() -> Object {
    var items: [JSON] = []
    for id: Int64 in 1...40 {
        let time = PerfArchive.epoch + id * 180_000
        items.append(
            .object([
                "segment_id": .int(id), "app_name": .string("App \(id % 20)"),
                "bundle_id": .string("app.\(id % 20)"), "window_title": .string("פגישה \(id) — deploy"),
                "url": .null, "started_at_iso": .string(Timestamp.iso(time)),
                "ended_at_iso": .string(Timestamp.iso(time + 178_000)), "frame_count": .int(90),
                "frame_id": .int(id * 90),
            ]))
    }
    return [
        "schema_version": .int(1), "untrusted_evidence": .bool(true), "items": .array(items),
        "coverage": .object(["complete": .bool(true), "gaps": .array([]), "permissions": .object([:])]),
        "truncated": .bool(true), "next_cursor": .string("opaque"),
    ]
}

extension PerformanceTests {
    @Test func timelineReplyEncoding() throws {
        let response = timelineReply()
        try Bench.compare(
            "mcp-reply-40", before: { try Disclosure.reference(response) },
            after: { try Disclosure.current(response) })
    }
}

struct MCPResponseParityTests {
    @Test func auditTextStructuredContentAndImageMatchTheSDK() throws {
        let values: [JSON] = [
            .int(.min), .int(.max), .double(1), .double(-0.0), .double(0.185), .double(1e20), .bool(false), .null,
            .string("é e\u{301} ״שלום״\n💾/a"), .object(["nested": .array([.int(1), .bool(true)])]),
        ]
        let base64 = Data([1, 2, 3, 4]).base64EncodedString()
        for payload in [
            timelineReply(), ["items": .array(values)], ["image_base64": .string(base64)],
            ["image_base64": .string("???")], ["image_base64": .null], ["error": .string("SCOPE_DENIED")],
        ] {
            let error = payload["error"] != nil
            let reference = try Disclosure.reference(payload, error: error)
            let actual = try Disclosure.current(payload, error: error)
            #expect(actual == reference)
            #expect(try encoded(actual.result) == encoded(reference.result))
        }
    }

    @Test func auditFailureDisclosesNeitherImageNorText() throws {
        var response = timelineReply()
        response["image_base64"] = .string(Data([1, 2, 3]).base64EncodedString())
        var attempted = [Int]()
        let result = try MemoryServer.reply(response, isError: false) { count in
            attempted.append(count)
            throw ArchiveError.unavailable
        }
        let expected = try Disclosure.reference(
            [
                "error": .string(ArchiveError.unavailable.rawValue), "schema_version": .int(1),
                "untrusted_evidence": .bool(true), "items": .array([]), "next_cursor": .null, "truncated": .bool(false),
                "coverage": .object(["complete": .bool(false), "gaps": .array([]), "permissions": .object([:])]),
            ], error: true)
        #expect(try attempted == [encoded(response).count])
        #expect(result == expected.result)
    }
}
