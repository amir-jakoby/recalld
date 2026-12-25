import Foundation
import Synchronization

/// What a finished child process left behind.
struct Finished: Sendable {
    let status: Int32
    /// True when a signal ended it. A crash is never an exit status.
    let signaled: Bool
    let timedOut: Bool
    let stdout: Data
    let stderr: Data

    var text: String { String(decoding: stdout, as: UTF8.self) }
    var errors: String { String(decoding: stderr, as: UTF8.self) }
    var lines: [String] { text.split(separator: "\n").map(String.init) }
    var succeeded: Bool { !signaled && !timedOut && status == 0 }
}

enum ShellError: Error, CustomStringConvertible {
    case missing(String)
    var description: String {
        switch self {
        case .missing(let tool): "\(tool) is not installed"
        }
    }
}

/// Runs system tools by absolute path. Nothing goes through a login shell, so an alias or a
/// function in the user's profile can never change what a check sees.
enum Shell {
    static let lsof = "/usr/sbin/lsof"
    static let mdfind = "/usr/bin/mdfind"
    static let mdls = "/usr/bin/mdls"
    static let sandbox = "/usr/bin/sandbox-exec"
    static let sqlite = "/usr/bin/sqlite3"
    static let afplay = "/usr/bin/afplay"

    /// Homebrew tools are optional. A test that needs one reports a skip when it is absent.
    static func locate(_ tool: String) -> String? {
        let folders =
            (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return folders.map { $0 + "/" + tool }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Returns when the child has ended or `timeout` has passed, whichever comes first, and never
    /// later than a second after that. A child that ran out of time is killed and says so.
    static func run(
        _ binary: String, _ arguments: [String] = [], environment: [String: String]? = nil, timeout: Double = 30
    ) async throws -> Finished {
        enum Fate { case running, exited, killed }
        let process = Process()
        process.executableURL = URL(filePath: binary)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        // `waitUntilExit` only returns on the thread that started the child, and a task is moved
        // to another thread at any `await`. Seen live: it then waits for ever on a child that is
        // gone. The handler has no tie to a thread.
        let fate = Mutex(Fate.running)
        let exited = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in
            fate.withLock { if $0 == .running { $0 = .exited } }
            exited.continuation.finish()
        }
        try process.run()
        let pid = process.processIdentifier
        // Both pipes are drained while the child runs, so a large report cannot fill one and stall it.
        let stdout = Drain(out.fileHandleForReading)
        let stderr = Drain(err.fileHandleForReading)
        let watchdog = Task.detached {
            try await Task.sleep(for: .seconds(timeout))
            fate.withLock {
                guard $0 == .running else { return }
                $0 = .killed
                kill(pid, SIGKILL)
            }
            // Something the child started may still hold the pipes open. It gets a second.
            try await Task.sleep(for: .seconds(1))
            stdout.giveUp()
            stderr.giveUp()
        }
        for await _ in exited.stream {}
        let output = await stdout.collected()
        let errors = await stderr.collected()
        watchdog.cancel()
        return Finished(
            status: process.terminationStatus, signaled: process.terminationReason == .uncaughtSignal,
            timedOut: fate.withLock { $0 == .killed }, stdout: output, stderr: errors)
    }
}

/// Collects what a child writes to one pipe, on a queue of its own.
private final class Drain: Sendable {
    private let handle: FileHandle
    private let bytes = Mutex(Data())
    private let end = AsyncStream<Void>.makeStream()

    init(_ handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [weak self] handle in
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self.end.continuation.finish()
            } else {
                self.bytes.withLock { $0.append(chunk) }
            }
        }
    }

    /// Stops waiting for the end of the stream. What has arrived is kept.
    func giveUp() {
        handle.readabilityHandler = nil
        end.continuation.finish()
    }

    func collected() async -> Data {
        for await _ in end.stream {}
        return bytes.withLock { $0 }
    }
}

/// True while the process exists. `NSRunningApplication.isTerminated` only changes when the main
/// run loop turns, so it cannot be trusted from a loop that never returns to it.
func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

/// Polls until `body` returns a value or `seconds` pass.
@MainActor
func eventually<T>(_ seconds: Double, every interval: Double = 0.1, _ body: () async throws -> T?) async rethrows -> T?
{
    let deadline = Date.now.addingTimeInterval(seconds)
    while true {
        if let value = try await body() { return value }
        if Date.now >= deadline { return nil }
        try? await Task.sleep(for: .seconds(interval))
    }
}

@MainActor
func eventually(_ seconds: Double, every interval: Double = 0.1, _ body: () async throws -> Bool) async rethrows
    -> Bool
{
    try await eventually(seconds, every: interval) { try await body() ? true : nil } ?? false
}
