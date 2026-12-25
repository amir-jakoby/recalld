import Foundation
import RecalldCore

/// Only bounded metadata goes into a trace. Encode once, then derive TLC's
/// input from the actual NDJSON bytes, with no Java extension or JSON parser in TLC.
package struct TraceRecorder<State: Codable & Equatable> {
    package private(set) var states: [State] = []

    package init() {}
    package mutating func record(_ state: State) { states.append(state) }

    package func export(_ name: String, to root: URL) throws {
        let folder = root.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appending(path: "trace.ndjson")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = Data()
        for state in states {
            lines.append(try encoder.encode(state))
            lines.append(10)
        }
        try lines.write(to: output, options: .atomic)
        let bytes = try Data(contentsOf: output)
        let records = bytes.split(separator: 10)
        guard try records.map({ try JSONDecoder().decode(State.self, from: $0) }) == states else {
            throw ArchiveError.damaged
        }
        let module = try Self.module(from: bytes)
        try module.write(to: folder.appending(path: "TraceData.tla"), atomically: true, encoding: .utf8)
    }

    package static func module(from bytes: Data) throws -> String {
        guard bytes.last == 10 else { throw ArchiveError.invalid }
        let records = try bytes.dropLast().split(separator: 10, omittingEmptySubsequences: false).map { line in
            let fields = try JSONDecoder().decode([String: Literal].self, from: line)
            guard fields["event"] != nil, fields.keys.allSatisfy(identifier) else { throw ArchiveError.invalid }
            return "[" + fields.keys.sorted().map { "\($0) |-> \(fields[$0]!.value)" }.joined(separator: ", ") + "]"
        }
        return """
            ---- MODULE TraceData ----
            Trace == <<
            \(records.joined(separator: ",\n"))
            >>
            ====

            """
    }
}

private func identifier(_ text: String) -> Bool {
    text.first?.isLetter == true && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
}

private struct Literal: Decodable {
    let value: String
    init(from decoder: any Decoder) throws {
        let input = try decoder.singleValueContainer()
        if let flag = try? input.decode(Bool.self) {
            value = flag ? "TRUE" : "FALSE"
        } else if let n = try? input.decode(Int32.self), n >= 0 {
            value = String(n)
        } else if let label = try? input.decode(String.self), identifier(label) {
            value = "\"\(label)\""
        } else if let labels = try? input.decode([String].self), labels.allSatisfy(identifier) {
            value = "{" + labels.map { "\"\($0)\"" }.joined(separator: ", ") + "}"
        } else {
            throw ArchiveError.invalid
        }
    }
}
