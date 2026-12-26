import AppKit
import CryptoKit
import Darwin
import Foundation
import RecalldCore
import RecalldMedia
import Synchronization
import SwiftUI
import Testing

@testable import RecalldUI

extension ModelPack {
    /// What has to exist before Recalld uses the pack, relative to `models/`.
    var essentials: [String] {
        let weights = ["AudioEncoder", "TextDecoder", "MelSpectrogram"].flatMap {
            ["\($0).mlmodelc/coremldata.bin", "\($0).mlmodelc/weights/weight.bin"]
        }
        let tokens = ["tokenizer.json", "tokenizer_config.json"]
        return switch self {
        case .rivok:
            [
                "charset_v2f.txt", "word-det/det.onnx", "server-svtrv2/ctc.int8.onnx",
                "server-svtrv2/nrtr-encoder.onnx", "server-svtrv2/nrtr-decstep.onnx",
            ].map { "rivok-paddleocr-hebrew/" + $0 }
        case .hebrewSpeech: (weights + tokens).map { "whisper/ivrit-ai-whisper-large-v3-turbo-coreml/" + $0 }
        case .englishSpeech:
            weights.map { "whisper/openai_whisper-large-v3-v20240930/" + $0 }
                + tokens.map { "whisper/tokenizer-openai-whisper-large-v3/" + $0 }
        case .speakerDiarization:
            [
                "speaker_segmenter/pyannote-v3/W8A16/SpeakerSegmenter.mlmodelc/weights/weight.bin",
                "speaker_embedder/pyannote-v3/W8A16/SpeakerEmbedder.mlmodelc/weights/weight.bin",
                "speaker_embedder/pyannote-v3/W8A16/SpeakerEmbedderPreprocessor.mlmodelc/weights/weight.bin",
                "speaker_clusterer/pyannote-v4/W32A32/PldaProjector.mlmodelc/weights/weight.bin",
            ].map { "speakerkit-coreml/" + $0 }
        }
    }
}

func write(_ data: Data, to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
}

func provision(_ pack: ModelPack, in paths: RecalldPaths) throws {
    for file in pack.essentials { try write(Data([1]), to: paths.home.appending(path: "models/" + file)) }
}

/// Starts nothing. The test writes the output of each run and decides how it ends.
final class FakeRunner: ModelInstallRunning {
    struct State {
        var started: [ModelPack] = []
        var cancelled: [ModelPack] = []
        var output: AsyncStream<ModelInstallRun.Output>.Continuation?
        var missing = false
    }
    let state = Mutex(State())
    var started: [ModelPack] { state.withLock { $0.started } }
    var cancelled: [ModelPack] { state.withLock { $0.cancelled } }

    func run(_ pack: ModelPack, home: URL) throws -> ModelInstallRun {
        let (output, continuation) = AsyncStream<ModelInstallRun.Output>.makeStream()
        try state.withLock { state in
            if state.missing { throw ArchiveError.unavailable }
            state.started.append(pack)
            state.output = continuation
        }
        return ModelInstallRun(output: output) { [self] in state.withLock { $0.cancelled.append(pack) } }
    }

    func say(_ line: String) { state.withLock { _ = $0.output?.yield(.line(line)) } }
    func end(_ status: Int32) {
        state.withLock { state in
            state.output?.yield(.ended(status: status))
            state.output?.finish()
        }
    }
}

@MainActor
struct ModelInstallerTests {
    private func paths() throws -> RecalldPaths { try scratchStore().paths }

    private func progress(_ pack: ModelPack, _ done: Int64, _ total: Int64, _ speed: Int64) -> String {
        #"{"type":"progress","pack":"\#(pack.rawValue)","downloaded_bytes":\#(done),"total_bytes":\#(total),"speed_bps":\#(speed),"file":"a/b.bin"}"#
    }

    @Test func everyEventOfTheScriptIsRead() {
        func kind(_ line: String) -> ModelInstallEvent.Kind? { ModelInstallEvent(line: line)?.kind }
        #expect(
            kind(#"{"type":"pack_start","pack":"rivok","downloaded_bytes":5,"total_bytes":10,"files":8}"#)
                == .progress(.init(downloaded: 5, total: 10)))
        #expect(kind(progress(.rivok, 7, 10, 3)) == .progress(.init(downloaded: 7, total: 10, bytesPerSecond: 3)))
        #expect(kind(#"{"type":"verifying","pack":"hebrew_speech","file":"x"}"#) == .verifying)
        #expect(kind(#"{"type":"pack_done","pack":"english_speech","total_bytes":10}"#) == .done)
        #expect(kind(#"{"type":"error","pack":"rivok","code":"disk","message":"Full."}"#) == .failed("Full."))
        #expect(ModelInstallEvent(line: progress(.englishSpeech, 1, 2, 3))?.pack == .englishSpeech)
        // Anything else is ignored: shell noise, a newer event, another pack, a half line, no total.
        for line in [
            "", "curl: (6) Could not resolve host", #"{"type":"mirror","pack":"rivok"}"#,
            #"{"type":"verifying","pack":"klingon"}"#, #"{"type":"progress","pack":"rivok","downlo"#,
            #"{"type":"progress","pack":"rivok"}"#, progress(.rivok, 0, 0, 0),
        ] {
            #expect(ModelInstallEvent(line: line) == nil, "\(line)")
        }
        #expect(ModelInstaller.Progress(downloaded: 1, total: 4).fraction == 0.25)
        #expect(ModelInstaller.Progress(downloaded: 9, total: 4).fraction == 1)
        #expect(transferSize(124_162_343) == "124 MB" && transferSize(1_636_622_464) == "1.6 GB")
        #expect(transferSize(ModelPack.allCases.reduce(0) { $0 + $1.downloadBytes }) == "3.4 GB")
    }

    /// A pack is installed when its last file is there. English speech includes its tokenizer.
    @Test(arguments: ModelPack.allCases)
    func aPackIsInstalledOnlyWhenComplete(pack: ModelPack) throws {
        let paths = try paths()
        let installer = ModelInstaller(paths: paths, runner: FakeRunner())
        for (index, file) in pack.essentials.enumerated() {
            installer.refresh()
            #expect(installer[pack] == .missing(partial: Int64(index)))
            #expect(ModelPack.missing(in: LocalModels(paths: paths)) == ModelPack.allCases)
            try write(Data([1]), to: paths.home.appending(path: "models/" + file))
        }
        installer.refresh()
        #expect(installer[pack] == .installed && !installer.installable.contains(pack))
        #expect(ModelPack.allCases.filter { installer[$0] == .installed } == [pack])
        #expect(ModelPack.missing(in: LocalModels(paths: paths)) == ModelPack.allCases.filter { $0 != pack })
    }

    @Test func aDownloadReportsProgressAndEndsInstalled() async throws {
        let paths = try paths()
        let runner = FakeRunner()
        let installer = ModelInstaller(paths: paths, runner: runner, freeBytes: { _ in .max })
        var installed: [ModelPack] = []
        installer.onPackInstalled = { installed.append($0) }
        // Nothing runs until someone asks.
        #expect(runner.started.isEmpty && !installer.isBusy)

        installer.install([.rivok])
        #expect(runner.started == [.rivok] && installer.isBusy)
        #expect(installer[.rivok] == .downloading(.init(total: ModelPack.rivok.downloadBytes)))
        // A second click changes nothing.
        installer.install([.rivok])
        runner.say("noise")
        runner.say(progress(.rivok, 40, 100, 12_000_000))
        let halfway = ModelInstaller.Progress(downloaded: 40, total: 100, bytesPerSecond: 12_000_000)
        try await eventually { installer[.rivok] == .downloading(halfway) }
        runner.say(#"{"type":"verifying","pack":"rivok","file":"x"}"#)
        try await eventually { installer[.rivok] == .verifying(halfway) }
        // The status poll of the window leaves a running pack alone.
        installer.refresh()
        #expect(installer[.rivok] == .verifying(halfway))

        try provision(.rivok, in: paths)
        runner.say(#"{"type":"pack_done","pack":"rivok","total_bytes":100}"#)
        runner.end(0)
        try await eventually { installer[.rivok] == .installed }
        #expect(installed == [.rivok] && !installer.isBusy && runner.started == [.rivok])
        installer.install([.rivok])
        #expect(runner.started == [.rivok])
    }

    @Test func installAllRunsOnePackAfterAnother() async throws {
        let paths = try paths()
        try provision(.hebrewSpeech, in: paths)
        let runner = FakeRunner()
        let installer = ModelInstaller(paths: paths, runner: runner, freeBytes: { _ in .max })
        var installed: [ModelPack] = []
        installer.onPackInstalled = { installed.append($0) }
        installer.installAll()
        // Hebrew speech is already there.
        #expect(runner.started == [.rivok] && installer[.englishSpeech] == .queued)
        #expect(installer[.hebrewSpeech] == .installed)
        try provision(.rivok, in: paths)
        runner.end(0)
        try await eventually { runner.started == [.rivok, .englishSpeech] }
        #expect(installed == [.rivok] && !installer.allInstalled)
        try provision(.englishSpeech, in: paths)
        runner.end(0)
        try await eventually { runner.started == [.rivok, .englishSpeech, .speakerDiarization] }
        try provision(.speakerDiarization, in: paths)
        runner.end(0)
        try await eventually { installer.allInstalled }
        #expect(
            installed == [.rivok, .englishSpeech, .speakerDiarization] && !installer.isBusy
                && installer.remainingBytes == 0)
    }

    @Test func cancelStopsThePackAndKeepsWhatArrived() async throws {
        let paths = try paths()
        let runner = FakeRunner()
        let installer = ModelInstaller(paths: paths, runner: runner, freeBytes: { _ in .max })
        installer.installAll()
        installer.cancel(.hebrewSpeech)
        #expect(installer[.hebrewSpeech] == .missing(partial: 0) && runner.cancelled.isEmpty)

        let partial = paths.home.appending(path: "models/rivok-paddleocr-hebrew/server-svtrv2/ctc.int8.onnx.tmp")
        try write(Data(count: 500), to: partial)
        installer.cancel(.rivok)
        installer.cancel(.rivok)
        #expect(installer[.rivok] == .cancelling && runner.cancelled == [.rivok])
        // A report that was already on its way does not bring the bar back.
        runner.say(progress(.rivok, 60, 100, 1))
        runner.end(143)
        try await eventually { installer[.rivok] == .missing(partial: 500) }
        #expect(FileManager.default.fileExists(atPath: partial.path))
        // The packs behind it go on. Cancel All ends those too.
        #expect(runner.started == [.rivok, .englishSpeech])
        installer.install([.rivok])
        #expect(installer[.rivok] == .queued)
        installer.cancelAll()
        #expect(installer[.englishSpeech] == .cancelling && installer[.rivok] == .missing(partial: 500))
        runner.end(143)
        try await eventually { !installer.isBusy }
        #expect(runner.started == [.rivok, .englishSpeech])
        #expect(installer.remainingBytes == ModelPack.allCases.reduce(0) { $0 + $1.downloadBytes } - 500)
    }

    @Test func aFailureSaysWhyAndCanBeRetried() async throws {
        let paths = try paths()
        let runner = FakeRunner()
        let installer = ModelInstaller(paths: paths, runner: runner, freeBytes: { _ in .max })
        var installed = 0
        installer.onPackInstalled = { _ in installed += 1 }
        installer.install([.englishSpeech])
        runner.say(#"{"type":"error","pack":"english_speech","code":"network","message":"No connection."}"#)
        runner.end(1)
        try await eventually { installer[.englishSpeech] == .failed("No connection.") }
        // The poll keeps the reason on screen.
        installer.refresh()
        #expect(installer[.englishSpeech] == .failed("No connection."))

        // A crash without a word, then a success without files. Neither counts.
        for status: Int32 in [9, 0] {
            installer.install([.englishSpeech])
            #expect(installer[.englishSpeech].isBusy)
            runner.end(status)
            try await eventually { installer[.englishSpeech] == .failed(ModelInstaller.stopped) }
        }
        #expect(installed == 0 && runner.started.count == 3)
        installer.install([.englishSpeech])
        try provision(.englishSpeech, in: paths)
        runner.end(0)
        try await eventually { installer[.englishSpeech] == .installed }
        #expect(installed == 1)

        runner.state.withLock { $0.missing = true }
        installer.installAll()
        for pack in [ModelPack.rivok, .hebrewSpeech] {
            guard case .failed = installer[pack] else { return #expect(Bool(false)) }
        }
    }

    @Test func aFullDiskStopsTheInstallBeforeItStarts() async throws {
        let paths = try paths()
        let runner = FakeRunner()
        let free = Mutex<Int64?>(1_500_000_000)
        let installer = ModelInstaller(paths: paths, runner: runner, freeBytes: { _ in free.withLock { $0 } })
        installer.installAll()
        #expect(runner.started.isEmpty && !installer.isBusy)
        #expect(installer.problem?.contains("4.4 GB") == true && installer.problem?.contains("1.5 GB") == true)
        // The small pack still fits, and clears the message.
        installer.install([.rivok])
        #expect(runner.started == [.rivok] && installer.problem == nil)
        // Room for one more alone is not room for both.
        free.withLock { $0 = ModelInstaller.headroom + ModelPack.hebrewSpeech.downloadBytes + 1 }
        installer.install([.hebrewSpeech])
        #expect(installer.problem != nil && installer[.hebrewSpeech] == .missing(partial: 0))
        runner.end(1)
        try await eventually { !installer.isBusy }
        // What an earlier attempt left on disk is not needed twice.
        free.withLock { $0 = ModelInstaller.headroom + ModelPack.hebrewSpeech.downloadBytes - 1000 }
        installer.install([.hebrewSpeech])
        #expect(installer.problem != nil)
        try write(
            Data(count: 1000), to: paths.home.appending(path: "models/" + ModelPack.hebrewSpeech.essentials[0] + ".tmp")
        )
        installer.install([.hebrewSpeech])
        #expect(installer.problem == nil && runner.started == [.rivok, .hebrewSpeech])
        runner.end(1)
        try await eventually { !installer.isBusy }
        // An unknown amount is not a reason to refuse.
        free.withLock { $0 = nil }
        installer.install([.rivok])
        #expect(installer.problem == nil && installer[.rivok].isBusy)
    }

    @Test func theCommandFillsThisArchive() throws {
        let development = try RecalldPaths.resolve(environment: [:], bundleID: RecalldPaths.development).home
        let production = try RecalldPaths.resolve(environment: [:], bundleID: RecalldPaths.production).home
        #expect(ModelInstaller.command(home: development, script: nil) == "./scripts/fetch-models.sh")
        #expect(
            ModelInstaller.command(home: production, script: nil)
                == "RECALLD_HOME='\(production.path)' ./scripts/fetch-models.sh")
        #expect(
            ModelInstaller.command(
                home: URL(filePath: "/tmp/it's here", directoryHint: .isDirectory),
                script: URL(filePath: "/Applications/My Recalld.app/Contents/Resources/fetch-models.sh"))
                == #"RECALLD_HOME='/tmp/it'\''s here' '/Applications/My Recalld.app/Contents/Resources/fetch-models.sh'"#
        )
        // Initializing an installer inspects model files. Only the command formatter above
        // should ever receive the default archive paths.
        let fixture = try paths()
        let installer = ModelInstaller(paths: fixture, runner: FakeRunner())
        #expect(installer.home == fixture.home)
        #expect(installer.command == ModelInstaller.command(home: fixture.home, script: nil))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        installer.pasteboard = pasteboard
        installer.copyCommand()
        #expect(pasteboard.string(forType: .string) == installer.command && installer.copied)
        #expect(installer.folders(of: .englishSpeech).contains("models/whisper/tokenizer-openai-whisper-large-v3"))
    }

    /// Seen from outside the app: every control in the list answered to the name of the list, so
    /// nothing that reads the screen for a person or for a test could tell one Install from another.
    @Test func everyControlInTheListKeepsItsOwnName() throws {
        let installer = ModelInstaller(paths: try paths(), runner: FakeRunner())
        let host = NSHostingView(rootView: ModelPackListView(installer: installer).frame(width: 520))
        // Never ordered in.
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        // SwiftUI builds its accessibility tree only once an assistive app has announced itself.
        // This is the switch such an app sets, set from inside. Measured on macOS 27.0: without
        // it the view has no children here, with it they are there at once.
        let announce = { (on: Bool) in
            _ = NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber,
                with: "AXEnhancedUserInterface")
        }
        announce(true)
        defer { announce(false) }
        // SwiftUI's nodes answer the accessibility messages without adopting the protocol.
        let identifier = #selector(NSAccessibilityElement.accessibilityIdentifier)
        let children = #selector(NSAccessibilityElement.accessibilityChildren)
        var names: [String] = []
        var queue: [NSObject] = [host]
        var visited = 0
        while !queue.isEmpty, visited < 500 {
            visited += 1
            let element = queue.removeFirst()
            if element.responds(to: identifier),
                let name = element.perform(identifier)?.takeUnretainedValue() as? String, !name.isEmpty
            {
                names.append(name)
            }
            if element.responds(to: children),
                let below = element.perform(children)?.takeUnretainedValue() as? [NSObject]
            {
                queue += below
            }
        }
        for pack in ModelPack.allCases {
            #expect(names.contains("recalld.models.\(pack.rawValue).install"), "\(names)")
        }
        #expect(names.contains("recalld.models.install-all") && names.contains("recalld.models.manual"), "\(names)")
        #expect(names.count { $0 == "recalld.models" } == 1, "\(names)")
    }
}

// MARK: The real process

private let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
private let fetchScript = repository.appending(path: "scripts/fetch-models.sh")

private func scratch() throws -> URL {
    let folder = RecalldPaths.testScratch()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

struct FetchScriptRunnerTests {
    @Test func theSealedScriptWinsAndAnAppNeverLooksElsewhere() throws {
        let root = try scratch()
        let app = root.appending(path: "Recalld.app", directoryHint: .isDirectory)
        let resources = app.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        let inside = app.appending(path: "Contents/MacOS/Recalld")
        let bare = root.appending(path: ".build/debug/Recalld")
        func locate(_ bundle: URL, _ executable: URL) -> String? {
            FetchScriptRunner.locate(bundle: bundle, resources: resources, executable: executable)?.path
        }
        #expect(locate(root, bare) == nil)
        try write(Data(), to: root.appending(path: "Package.swift"))
        try write(Data(), to: root.appending(path: "scripts/fetch-models.sh"))
        try write(Data(), to: bare)
        let found = try #require(locate(bare.deletingLastPathComponent(), bare))
        #expect(found.hasSuffix("/scripts/fetch-models.sh"))
        // An app without its script is broken. It must not run one that happens to lie nearby.
        #expect(locate(app, inside) == nil)
        try write(Data(), to: resources.appending(path: "fetch-models.sh"))
        #expect(locate(app, inside) == resources.appending(path: "fetch-models.sh").path)
        #expect(throws: ArchiveError.self) { try FetchScriptRunner(script: nil).run(.rivok, home: root) }
    }

    /// Cancel has to end curl as well, which is a child of the script.
    @Test func cancelEndsTheWholeProcessGroup() async throws {
        let root = try scratch()
        let script = root.appending(path: "it's a script.sh")
        try write(
            Data(
                """
                sleep 60 & child=$!
                echo "$1 $2 $3 $RECALLD_HOME $child"
                printf 'no newline at the end' >&2
                wait
                """.utf8), to: script)
        let home = root.appending(path: "home with space")
        let run = try FetchScriptRunner(
            script: script, environment: ["PATH": "/usr/bin:/bin", "RECALLD_HOME": "/wrong"]
        )
        .run(.hebrewSpeech, home: home)
        var child: pid_t?
        var status: Int32?
        for await output in run.output {
            switch output {
            case .line(let line):
                let words = line.split(separator: " ")
                #expect(line.hasPrefix("--json-progress --only hebrew_speech \(home.path) "))
                child = words.last.flatMap { pid_t($0) }
                run.cancel()
            case .ended(let code): status = code
            }
        }
        #expect(status != nil && status != 0)
        let pid = try #require(child)
        try await eventually { kill(pid, 0) == -1 && errno == ESRCH }
        // Too late, and harmless.
        run.cancel()
    }
}

/// `fetch-models.sh` itself, against a folder that answers like the model server. curl reads
/// `file://` addresses, so these tests open no connection.
struct FetchScriptTests {
    struct Hub {
        let root: URL
        let home: URL

        init() throws {
            let scratch = try scratch()
            root = scratch.appending(path: "hub", directoryHint: .isDirectory)
            home = scratch.appending(path: "home", directoryHint: .isDirectory)
        }

        /// The large ones are listed with a SHA-256, like files in Git LFS.
        func publish(_ repository: String, _ revision: String, folder: String? = nil, _ files: [String: Data]) throws {
            var entries = [
                #"{"type":"directory","oid":"\#(String(repeating: "a", count: 40))","size":0,"path":"word-det"}"#
            ]
            for (path, data) in files.sorted(by: { $0.key < $1.key }) {
                try write(data, to: root.appending(path: "\(repository)/resolve/\(revision)/\(path)"))
                let blob = Insecure.SHA1.hash(data: Data("blob \(data.count)\0".utf8) + data)
                let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                let lfs =
                    path.hasSuffix(".json") || path.hasSuffix(".txt")
                    ? "" : #","lfs":{"oid":"\#(hex)","size":\#(data.count),"pointerSize":128},"xetHash":"\#(hex)""#
                let oid =
                    lfs.isEmpty ? blob.map { String(format: "%02x", $0) }.joined() : String(repeating: "b", count: 40)
                entries.append(#"{"type":"file","oid":"\#(oid)","size":\#(data.count)\#(lfs),"path":"\#(path)"}"#)
            }
            let tree = "api/models/\(repository)/tree/\(revision)" + (folder.map { "/" + $0 } ?? "")
            try write(Data("[\(entries.joined(separator: ","))]".utf8), to: root.appending(path: tree))
        }

        func model(_ path: String) -> URL { home.appending(path: "models/" + path) }

        func fetch(_ pack: String, _ extra: [String: String] = [:]) async throws -> (status: Int32, events: [Object]) {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/bash")
            process.arguments = [fetchScript.path, "--only", pack, "--json-progress"]
            process.environment = [
                "RECALLD_HOME": home.path, "HF_ENDPOINT": root.absoluteString, "PATH": "/usr/bin:/bin",
            ]
            .merging(extra) { $1 }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        process.waitUntilExit()
                        // Every line has to be JSON.
                        let events = try text.split(separator: "\n").map {
                            try JSONDecoder().decode(Object.self, from: Data($0.utf8))
                        }
                        continuation.resume(returning: (process.terminationStatus, events))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    static let rivok = ("Rivok/paddleocr-hebrew", "2df59d5205b392e22a2862275d637e442a90dc7d")
    static let large = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

    private func rivok(_ hub: Hub) throws -> [String: Data] {
        var files = [
            "LICENSE": Data("license".utf8), "NOTICE": Data("notice".utf8), "charset_v2f.txt": Data("אבג abc\n".utf8),
            "config.json": Data("{}".utf8), "word-det/det.onnx": Data("detector".utf8),
            "server-svtrv2/ctc.int8.onnx": Data("ctc".utf8), "server-svtrv2/nrtr-decstep.onnx": Data("decoder".utf8),
        ]
        files["server-svtrv2/nrtr-encoder.onnx"] = Self.large
        try hub.publish(
            Self.rivok.0, Self.rivok.1, files.merging(["server-svtrv2/ctc.onnx": Data("unused".utf8)]) { $1 })
        return files
    }

    private func names(_ events: [Object]) -> [String] { events.compactMap { $0["type"]?.string } }

    @Test func aPackIsListedDownloadedCheckedAndRenamed() async throws {
        let hub = try Hub()
        let files = try rivok(hub)
        let total = files.values.reduce(0) { $0 + $1.count }
        let first = try await hub.fetch("rivok")
        #expect(first.status == 0)
        let names = names(first.events)
        #expect(names.first == "pack_start" && names.last == "pack_done" && names.contains("verifying"))
        #expect(first.events[0]["total_bytes"] == .int(Int64(total)) && first.events[0]["downloaded_bytes"] == .int(0))
        #expect(first.events.allSatisfy { $0["pack"] == .string("rivok") })
        // Progress only grows, and ends at the total.
        let done = first.events.filter { $0["type"] == .string("progress") }.compactMap { $0["downloaded_bytes"]?.int }
        #expect(done == done.sorted() && done.last == Int64(total))
        for (path, data) in files {
            #expect(try Data(contentsOf: hub.model("rivok-paddleocr-hebrew/" + path)) == data, "\(path)")
        }
        // Only what the app uses, with no lock, list or partial file left behind.
        let left = FileManager.default.enumerator(at: hub.model(""), includingPropertiesForKeys: [.isRegularFileKey])
        let found = (left?.compactMap { $0 as? URL } ?? []).filter { !$0.hasDirectoryPath }
        #expect(found.count == files.count)
        #expect(LocalModels(root: hub.model("")).rivokReady)

        // Nothing is downloaded twice, even when the server lost the files.
        try FileManager.default.removeItem(at: hub.root.appending(path: Self.rivok.0))
        let second = try await hub.fetch("rivok")
        #expect(second.status == 0 && second.events[0]["downloaded_bytes"] == .int(Int64(total)))
    }

    @Test func aPartialFileIsContinuedAndADamagedOneReplaced() async throws {
        let hub = try Hub()
        _ = try rivok(hub)
        let encoder = hub.model("rivok-paddleocr-hebrew/server-svtrv2/nrtr-encoder.onnx")
        let partial = URL(filePath: encoder.path + ".tmp")
        // The server now has only the end of the file, so a restart from zero could not succeed.
        try write(Self.large.prefix(3_000_000), to: partial)
        let source = hub.root.appending(path: "\(Self.rivok.0)/resolve/\(Self.rivok.1)/server-svtrv2/nrtr-encoder.onnx")
        try write(Data(count: 3_000_000) + Self.large.dropFirst(3_000_000), to: source)
        let resumed = try await hub.fetch("rivok")
        #expect(resumed.status == 0)
        #expect(try Data(contentsOf: encoder) == Self.large)
        // The kept bytes count from the first event on, so a progress bar never jumps back.
        let counts = resumed.events.compactMap { $0["downloaded_bytes"]?.int }
        #expect(counts.first == 3_000_000 && counts == counts.sorted(), "\(counts)")

        // Same size as the real file, other content.
        try FileManager.default.removeItem(at: encoder)
        try write(Self.large, to: source)
        try write(Data(count: Self.large.count), to: partial)
        #expect(try await hub.fetch("rivok").status == 0)
        #expect(try Data(contentsOf: encoder) == Self.large)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    /// `config.json` has only Git's own hash and the encoder a SHA-256. Both have to match.
    @Test(arguments: ["config.json", "server-svtrv2/nrtr-encoder.onnx"])
    func aFileThatDoesNotMatchItsHashIsNeverInstalled(path: String) async throws {
        let hub = try Hub()
        let files = try rivok(hub)
        let data = try #require(files[path])
        try write(
            Data(repeating: 65, count: data.count),
            to: hub.root.appending(path: "\(Self.rivok.0)/resolve/\(Self.rivok.1)/\(path)"))
        let result = try await hub.fetch("rivok")
        #expect(result.status == 1 && result.events.last?["code"] == .string("checksum"))
        #expect(result.events.last?["message"]?.string?.isEmpty == false)
        #expect(!FileManager.default.fileExists(atPath: hub.model("rivok-paddleocr-hebrew/" + path).path))
        #expect(!LocalModels(root: hub.model("")).rivokReady)
    }

    @Test func englishSpeechBringsItsTokenizer() async throws {
        let hub = try Hub()
        let folder = "openai_whisper-large-v3-v20240930"
        let weights = ModelPack.englishSpeech.essentials.filter { $0.contains(folder) }
            .map { String($0.dropFirst("whisper/".count)) }
        try hub.publish(
            "argmaxinc/whisperkit-coreml", "0f63a7800b00dd0226abd051b906c246e1907482", folder: folder,
            Dictionary(uniqueKeysWithValues: weights.map { ($0, Data($0.utf8)) }))
        try hub.publish(
            "openai/whisper-large-v3", "06f233fe06e710322aca913c1bc4249a0d71fce1",
            [
                "tokenizer.json": Data("{1}".utf8), "tokenizer_config.json": Data("{2}".utf8),
                "config.json": Data("{3}".utf8), "model.safetensors": Data("6 GB nobody asked for".utf8),
            ])
        #expect(try await hub.fetch("english_speech").status == 0)
        let models = LocalModels(root: hub.model(""))
        #expect(models.englishReady && models.tokenizerReady && !models.hebrewReady && !models.rivokReady)
        #expect(ModelPack.englishSpeech.isReady(models))
        #expect(
            !FileManager.default.fileExists(atPath: models.tokenizer.appending(path: "model.safetensors").path))
    }

    @Test func badListsAndBadOptionsStopTheScript() async throws {
        let hub = try Hub()
        // No list at all.
        let absent = try await hub.fetch("rivok")
        #expect(absent.status == 1 && absent.events.map { $0["code"] } == [.string("unavailable")])
        // A path that would leave the models folder.
        try hub.publish(Self.rivok.0, Self.rivok.1, ["../../escape.json": Data("x".utf8)])
        let hostile = try await hub.fetch("rivok")
        #expect(hostile.status == 1 && hostile.events.map { $0["code"] } == [.string("listing")])
        // A revision without a file the app needs.
        try hub.publish(Self.rivok.0, Self.rivok.1, ["config.json": Data("{}".utf8)])
        let incomplete = try await hub.fetch("rivok")
        #expect(incomplete.status == 1 && incomplete.events.map { $0["code"] } == [.string("listing")])
        // Another installer is at work: this very process stands in for it.
        _ = try rivok(hub)
        try write(Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8), to: hub.model(".rivok.lock"))
        let busy = try await hub.fetch("rivok")
        #expect(busy.status == 1 && busy.events.map { $0["code"] } == [.string("busy")])
        #expect(FileManager.default.fileExists(atPath: hub.model(".rivok.lock").path))

        #expect(try await hub.fetch("everything").status == 2)
        #expect(try await hub.fetch("rivok", ["HF_ENDPOINT": "http://plain.example"]).status == 2)
    }

    @Test func theScriptNeedsNothingBeyondMacOS() throws {
        let text = try String(contentsOf: fetchScript, encoding: .utf8)
        for tool in ["uvx", "python", "huggingface_hub", "/opt/"] { #expect(!text.contains(tool), "\(tool)") }
        #expect(FileManager.default.isExecutableFile(atPath: fetchScript.path))
    }
}
