import Foundation
import GRDB
import MCP
import RecalldCore
import Testing

// Draft 2020-12 subset used on the wire. Fail closed if a new assertion
// keyword appears. Check every branch, even ones the examples never select.
private struct Schema {
    enum Invalid: Error { case keyword(String), schema }

    private let node: [String: Value]
    private let boolean: Bool?
    private var properties: [String: Schema] = [:]
    private var children: [String: [Schema]] = [:]
    private var types: Set<String> = []

    init(_ value: Value) throws {
        boolean = value.boolValue
        node = value.objectValue ?? [:]
        guard boolean == nil else { return }
        guard value.objectValue != nil else { throw Invalid.schema }
        for (key, spec) in node {
            switch key {
            case "type", "required":
                let list = key == "type" && spec.stringValue != nil ? [spec] : spec.arrayValue
                guard let list else { throw Invalid.keyword(key) }
                let strings = Set(list.compactMap(\.stringValue))
                guard strings.count == list.count else { throw Invalid.keyword(key) }
                if key == "type" {
                    let allowed = ["null", "boolean", "object", "array", "string", "number", "integer"]
                    guard !strings.isEmpty, strings.isSubset(of: allowed) else { throw Invalid.keyword(key) }
                    types = strings
                }
            case "enum":
                guard let values = spec.arrayValue, !values.isEmpty, Set(values).count == values.count else {
                    throw Invalid.keyword(key)
                }
            case "default", "const": break
            case "minimum", "maximum":
                guard spec.numberValue != nil else { throw Invalid.keyword(key) }
            case "minLength", "maxLength", "minItems", "maxItems":
                guard let n = spec.intValue, n >= 0 else { throw Invalid.keyword(key) }
            case "properties":
                guard let fields = spec.objectValue else { throw Invalid.keyword(key) }
                properties = try fields.mapValues(Schema.init)
            case "additionalProperties", "items":
                children[key] = [try Schema(spec)]
            case "oneOf", "anyOf":
                guard let branches = spec.arrayValue, !branches.isEmpty else { throw Invalid.keyword(key) }
                children[key] = try branches.map(Schema.init)
            default: throw Invalid.keyword(key)
            }
        }
        if let example = node["default"], !accepts(example) { throw Invalid.keyword("default") }
    }

    func accepts(_ value: Value) -> Bool {
        if let boolean { return boolean }
        if let constant = node["const"], constant != value { return false }
        if node["enum"]?.arrayValue?.contains(value) == false { return false }
        if let branches = children["oneOf"], branches.filter({ $0.accepts(value) }).count != 1 { return false }
        if let branches = children["anyOf"], !branches.contains(where: { $0.accepts(value) }) { return false }
        func allows(_ type: String) -> Bool { types.isEmpty || types.contains(type) }
        func bounded(_ count: Int, _ kind: String) -> Bool {
            count >= node["min" + kind]?.intValue ?? 0 && count <= node["max" + kind]?.intValue ?? .max
        }
        switch value {
        case .null: return allows("null")
        case .bool: return allows("boolean")
        case .string(let text): return allows("string") && bounded(text.unicodeScalars.count, "Length")
        case .double, .int:
            guard let n = value.numberValue, allows("number") || (allows("integer") && n.rounded() == n) else {
                return false
            }
            if let i = value.intValue, let minimum = node["minimum"]?.intValue {
                if i < minimum { return false }
            } else if let minimum = node["minimum"]?.numberValue, n < minimum {
                return false
            }
            if let i = value.intValue, let maximum = node["maximum"]?.intValue {
                if i > maximum { return false }
            } else if let maximum = node["maximum"]?.numberValue, n > maximum {
                return false
            }
            return true
        case .array(let items):
            guard allows("array"), bounded(items.count, "Items") else { return false }
            guard let child = children["items"]?.first else { return true }
            return items.allSatisfy(child.accepts)
        case .object(let object):
            guard allows("object") else { return false }
            for key in node["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where object[key] == nil {
                return false
            }
            for (name, item) in object {
                let child = properties[name] ?? children["additionalProperties"]?.first
                if child?.accepts(item) == false { return false }
            }
            return true
        }
    }
}

struct MCPContractSchemaTests {
    @Test func schemaAssertionsAreEnforced() throws {
        let union = try Schema(["oneOf": [["type": "number"], ["const": 2]]])
        #expect(union.accepts(1) && !union.accepts(2) && !union.accepts("1"))
        let string = try Schema(["type": "string", "minLength": 2, "maxLength": 2])
        #expect(string.accepts("e\u{301}") && !string.accepts("é") && !string.accepts("abc"))
        let number = try Schema(["type": "integer", "minimum": 1, "maximum": 3])
        #expect(number.accepts(2.0) && !number.accepts(1.5) && !number.accepts(0) && !number.accepts(4))
        for bad: Value in [
            ["anyOf": []], ["items": ["type": "unknown"]], ["required": [1]], ["minItems": -1],
            ["properties": ["a": ["maximum": "3"]]], ["oneOf": [true, ["enum": "bad"]]],
        ] {
            #expect(throws: Schema.Invalid.self) { try Schema(bad) }
        }
    }

    private func check(_ result: CallTool.Result, against schema: Schema, error: ArchiveError?, image: Bool = false)
        throws
    {
        let structured = try #require(result.structuredContent)
        #expect(schema.accepts(structured))
        #expect(result.isError == (error != nil))
        var expected = try #require(structured.objectValue)
        if let error {
            #expect(expected["error"] == .string(error.rawValue))
        } else {
            #expect(expected["error"] == nil)
        }
        var text = [Value]()
        var images = [Data]()
        for block in result.content {
            switch block {
            case .text(let json, _, _):
                text.append(try JSONDecoder().decode(Value.self, from: Data(json.utf8)))
            case .image(let data, let mime, _, _):
                #expect(mime == "image/jpeg")
                images.append(data)
            default: Issue.record("Unexpected content block")
            }
        }
        if image {
            let base64 = try #require(expected.removeValue(forKey: "image_base64")?.stringValue)
            #expect(images.map { $0.base64EncodedString() } == [base64])
        } else {
            #expect(images.isEmpty && expected["image_base64"] == nil)
        }
        #expect(text == [.object(expected)])
    }

    @Test func allToolContracts() async throws {
        let fixture = try ContractTests()
        let range: [String: Value] = ["start_iso": .string(fixture.start), "end_iso": .string(fixture.end)]
        let examples: [ToolName: [String: Value]] = [
            .status: [:], .activity: range, .search: ["query": "deploy"], .timeline: range,
            .frame: ["frame_id": 1], .screenshot: ["frame_id": 1, "crop": [0, 0, 0.5, 0.5]],
            .meetings: [:], .transcript: ["meeting_id": 1],
            .recentContext: ["minutes": 30], .meetingBrief: ["meeting_id": 1],
            .errorsSeen: range, .personTimeline: ["person": "System"],
            .semanticSearch: ["query": "deploy"],
            .meetingEvents: ["after": "beginning"],
        ]
        let optionalExampleTools: Set<ToolName> = [
            .activity, .recentContext, .meetingBrief, .errorsSeen, .meetingEvents,
        ]
        try await fixture.connected { client in
            let tools = try await client.listTools().tools
            try #require(
                tools.count == ToolName.allCases.count && Set(tools.map(\.name)) == Set(examples.keys.map(\.rawValue)))
            for tool in tools {
                let name = try #require(ToolName(rawValue: tool.name))
                let valid = try #require(examples[name])
                let input = try Schema(tool.inputSchema)
                let declaration = try #require(tool.outputSchema)
                let output = try Schema(declaration)
                #expect(tool.inputSchema.objectValue?["type"] == "object")
                #expect(declaration.objectValue?["type"] == "object")
                #expect(input.accepts(.object(valid)) && !output.accepts([:]))
                let result = try await client.callTool(name: tool.name, arguments: valid)
                try check(result, against: output, error: nil, image: name == .screenshot)
                var invalid = [valid.merging(["unexpected": true]) { $1 }]
                let fields = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
                for key in fields.keys.sorted() {
                    invalid.append(valid.merging([key: .bool(false)]) { $1 })
                }
                for key in valid.keys where key != "crop" && !optionalExampleTools.contains(name) {
                    var missing = valid
                    missing[key] = nil
                    invalid.append(missing)
                }
                if name == .screenshot { invalid.append(["frame_id": 1, "crop": [0, 1, 2]]) }
                if name == .search {
                    invalid += [["query": ""], ["query": "a", "sources": ["unknown"]], ["query": "a", "limit": 51]]
                }
                for args in invalid {
                    #expect(!input.accepts(.object(args)), "\(tool.name) accepted malformed input")
                    let rejected = try await client.callTool(name: tool.name, arguments: args)
                    try check(rejected, against: output, error: .invalid)
                }
            }
        }
    }

    @Test func auditFailureWithholdsEvidenceAndKeepsTheEnvelope() async throws {
        let fixture = try ContractTests()
        try await fixture.audit.queue.write { try $0.execute(sql: "DROP TABLE mcp_audit") }
        try await fixture.connected { client in
            let tools = try await client.listTools().tools
            let schema = try #require(tools.first { $0.name == "get_screenshot" }?.outputSchema)
            let result = try await client.callTool(name: "get_screenshot", arguments: ["frame_id": 1])
            try check(result, against: Schema(schema), error: .unavailable)
            #expect(result.structuredContent?.objectValue?["items"] == [])
        }
    }

    @Test func everyStdoutByteBelongsToJSONRPC() throws {
        let fixture = try ContractTests()
        let rpc =
            #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"schema","version":"1"}}}"#
        let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let list = #"{"id":2,"jsonrpc":"2.0","method":"tools/list","params":{}}"#
        let call =
            #"{"id":3,"jsonrpc":"2.0","method":"tools/call","params":{"name":"search_memory","arguments":{"query":"שלום"}}}"#
        let invalid =
            #"{"id":4,"jsonrpc":"2.0","method":"tools/call","params":{"name":"search_memory","arguments":{}}}"#
        let out = try fixture.process(["mcp"], requests: [rpc, initialized + "\n" + list, call, invalid])
        let lines = out.split(separator: 10, omittingEmptySubsequences: false)
        try #require(lines.count == 5 && lines.last?.isEmpty == true)
        var replies = [Value]()
        for (index, line) in lines.dropLast().enumerated() {
            try #require(line.first == 123 && line.last == 125)
            let message = try JSONDecoder().decode([String: Value].self, from: Data(line))
            #expect(message["jsonrpc"] == "2.0" && message["id"] == .int(index + 1) && message["error"] == nil)
            replies.append(try #require(message["result"]))
        }
        #expect(replies[0].objectValue?["serverInfo"] != nil)
        let tools = try JSONDecoder().decode(ListTools.Result.self, from: encoded(replies[1])).tools
        let declaration = try #require(tools.first { $0.name == "search_memory" }?.outputSchema)
        let schema = try Schema(declaration)
        for index in 2...3 {
            let result = try JSONDecoder().decode(CallTool.Result.self, from: encoded(replies[index]))
            try check(result, against: schema, error: index == 3 ? .invalid : nil)
        }
    }
}
