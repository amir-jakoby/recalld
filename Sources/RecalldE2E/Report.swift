import Foundation

enum Status: String, Codable, Sendable {
    case pass, skip, fail
}

/// One thing a test looked at. A skip always says what was missing, so it never reads as a pass.
struct Check: Codable, Sendable {
    let name: String
    let status: Status
    let detail: String
}

/// Ends a test at once. Everything recorded before it stays in the report.
struct Abort: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// The whole test cannot run here, for example on a locked screen.
struct SkipTest: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// Collects the checks of one test.
@MainActor
final class Recorder {
    private(set) var checks: [Check] = []
    /// Measured values that are reported but not judged.
    private(set) var observations: [String: String] = [:]

    func pass(_ name: String, _ detail: String = "") { checks.append(Check(name: name, status: .pass, detail: detail)) }
    func skip(_ name: String, _ reason: String) { checks.append(Check(name: name, status: .skip, detail: reason)) }
    func fail(_ name: String, _ detail: String) { checks.append(Check(name: name, status: .fail, detail: detail)) }
    func observe(_ key: String, _ value: String) { observations[key] = value }

    /// Records the outcome and returns it, so a test can stop depending on a failed step.
    @discardableResult
    func expect(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") -> Bool {
        condition ? pass(name) : fail(name, detail())
        return condition
    }

    /// For a step nothing after it can do without.
    func require(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") throws {
        if !expect(condition, name, detail()) { throw Abort(name) }
    }

    func require<T>(_ value: T?, _ name: String, _ detail: @autoclosure () -> String = "") throws -> T {
        guard let value else {
            fail(name, detail())
            throw Abort(name)
        }
        pass(name)
        return value
    }
}

struct TestReport: Codable, Sendable {
    let name: String
    let tier: String
    let status: Status
    let seconds: Double
    let checks: [Check]
    let observations: [String: String]

    /// The result and every check that did not pass, as the table prints them.
    var lines: [String] {
        let mark = status == .pass && skipped > 0 ? "pass*" : status.rawValue
        let time = seconds.formatted(.number.precision(.fractionLength(1))) + "s"
        let name = name.padding(toLength: 46, withPad: " ", startingAt: 0)
        var lines = ["\(mark.uppercased().padding(toLength: 6, withPad: " ", startingAt: 0)) \(name) \(time)"]
        for check in checks where check.status != .pass {
            lines.append("       \(check.status.rawValue): \(check.name)")
            if !check.detail.isEmpty { lines.append("             \(check.detail)") }
        }
        return lines
    }

    var skipped: Int { checks.count { $0.status == .skip } }

    /// A failed check fails the test. A test passes only on at least one passed check.
    static func status(of checks: [Check]) -> Status {
        if checks.contains(where: { $0.status == .fail }) { return .fail }
        return checks.contains { $0.status == .pass } ? .pass : .skip
    }
}

struct RunReport: Codable, Sendable {
    let app: String
    let tier: String
    let system: String
    let tests: [TestReport]
    /// Processes or folders a test left behind. Always empty on a clean run.
    let leaks: [String]

    var failed: Bool { !leaks.isEmpty || tests.contains { $0.status == .fail } }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data([10])
    }

    /// The table for a person. A pass that skipped part of its work is marked, never hidden.
    var table: String {
        var lines = ["", "recalld-e2e  tier \(tier)  \(system)", String(repeating: "-", count: 78)]
        for test in tests { lines += test.lines }
        lines.append(String(repeating: "-", count: 78))
        let count = { (status: Status) in tests.count { $0.status == status } }
        let partial = tests.count { $0.status == .pass && $0.skipped > 0 }
        lines.append(
            "\(count(.pass)) passed (\(partial) with skipped checks, marked *), \(count(.skip)) skipped, \(count(.fail)) failed"
        )
        for leak in leaks { lines.append("LEAK   \(leak)") }
        return lines.joined(separator: "\n") + "\n"
    }
}
