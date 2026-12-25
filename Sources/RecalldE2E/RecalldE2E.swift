import AppKit
import Foundation

/// Drives the real, bundled Recalld.app on this Mac and reports what a user would have seen.
///
///     recalld-e2e --app build/Recalld.app --tier l1 [--json] [--report <file>] [--only <test>]
///     recalld-e2e --helper-window <text>      a window for the live screen test to record
///     recalld-e2e --helper-audio <wav>        a player for the live audio test to tap
///     recalld-e2e --probe-socket              tries one UDP connect, to prove a sandbox denies it
@main
enum RecalldE2E {
    static let usage = """
        Usage: recalld-e2e --app <Recalld.app> --tier l1|l2|all [--json] [--report <file>] [--only <test>]
               recalld-e2e --helper-window <text>
               recalld-e2e --helper-audio <wav>

        """

    struct Options {
        var app: String?
        var tier = "l1"
        var json = false
        var report: String?
        var only: String?
    }

    static func stop(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n" + usage).utf8))
        exit(2)
    }

    @MainActor
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        // The helper modes are separate small programs. They never touch an archive.
        switch arguments.first {
        case "--helper-window":
            guard arguments.count == 2 else { stop("--helper-window needs the text to show") }
            HelperWindow.run(arguments[1])
        case "--helper-audio":
            guard arguments.count == 2 else { stop("--helper-audio needs a WAV file") }
            HelperAudio.run(arguments[1])
        case "--probe-socket":
            SocketProbe.run()
        default: break
        }
        var options = Options()
        while !arguments.isEmpty {
            let flag = arguments.removeFirst()
            func value() -> String {
                guard !arguments.isEmpty else { stop("\(flag) needs a value") }
                return arguments.removeFirst()
            }
            switch flag {
            case "--app": options.app = value()
            case "--tier": options.tier = value()
            case "--json": options.json = true
            case "--report": options.report = value()
            case "--only": options.only = value()
            default: stop("Unknown argument \(flag)")
            }
        }
        guard ["l1", "l2", "all"].contains(options.tier) else { stop("--tier is l1, l2 or all") }
        guard let app = options.app else { stop("--app is required") }
        let bundle = Bundled(app: URL(filePath: app).standardizedFileURL)
        if let problem = bundle.problem { stop("Not a Recalld bundle: \(problem)") }
        guard let driver = Bundle.main.executableURL?.path else { stop("recalld-e2e cannot find itself") }

        var tests = Suite.all.filter { options.tier == "all" || $0.tier == options.tier }
        if let only = options.only {
            tests = tests.filter { $0.name == only }
            if tests.isEmpty { stop("No test named \(only) in tier \(options.tier)") }
        }
        // An interrupted run must not leave an app or an archive behind either.
        var signals: [any DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { Ledger.abandon() }
                exit(130)
            }
            source.resume()
            signals.append(source)
        }
        let chosen = options
        Task { @MainActor in
            let report = await Suite.run(tests, context: Context(bundle: bundle, driver: driver), tier: chosen.tier)
            do {
                let json = try report.json()
                if let file = chosen.report { try json.write(to: URL(filePath: file)) }
                // With --json standard output is the report and nothing else.
                FileHandle.standardOutput.write(chosen.json ? json : Data(report.table.utf8))
                if chosen.json { FileHandle.standardError.write(Data(report.table.utf8)) }
            } catch {
                FileHandle.standardError.write(Data("The report could not be written: \(error)\n".utf8))
                exit(3)
            }
            exit(report.failed ? 1 : 0)
        }
        withExtendedLifetime(signals) { RunLoop.main.run() }
    }
}

/// One UDP connect to this Mac itself. Nothing is sent. Inside a sandbox that denies all IP
/// traffic the kernel refuses it, and that refusal is what the sandbox test wants to see.
enum SocketProbe {
    static func run() -> Never {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else {
            print("socket errno=\(errno)")
            exit(1)
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(9).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let code = result == 0 ? 0 : errno
        close(descriptor)
        print(result == 0 ? "connect ok" : "connect errno=\(code)")
        exit(result == 0 ? 0 : 1)
    }
}
