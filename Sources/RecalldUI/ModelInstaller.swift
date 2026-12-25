import AppKit
import Darwin
import RecalldCore
import RecalldMedia
import SwiftUI

/// What a user installs. A pack is one ability, whatever folders it takes on disk.
public enum ModelPack: String, Sendable, CaseIterable, Identifiable {
    case rivok
    case hebrewSpeech = "hebrew_speech"
    case englishSpeech = "english_speech"
    case speakerDiarization = "speaker_diarization"
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rivok: "Hebrew & Mixed Screen Text"
        case .hebrewSpeech: "Hebrew & Mixed Meeting Speech"
        case .englishSpeech: "English Speech & Auto-Detect"
        case .speakerDiarization: "Meeting Speaker Detection"
        }
    }

    public var purpose: String {
        switch self {
        case .rivok: "Finds Hebrew words in anything you saw."
        case .hebrewSpeech: "Transcribes Hebrew, and Hebrew with English in it."
        case .englishSpeech: "Transcribes English and hears which language is spoken."
        case .speakerDiarization: "Separates remote voices on calls and learns speakers locally."
        }
    }

    var symbol: String {
        switch self {
        case .rivok: "text.viewfinder"
        case .hebrewSpeech: "waveform.and.mic"
        case .englishSpeech: "captions.bubble"
        case .speakerDiarization: "person.2.wave.2"
        }
    }

    @MainActor var tint: Color {
        switch self {
        case .rivok: Ink.indigo
        case .hebrewSpeech: Ink.accent
        case .englishSpeech: Ink.teal
        case .speakerDiarization: Ink.success
        }
    }

    /// What `fetch-models.sh` downloads for its pinned revisions. Known before anything is fetched,
    /// so the size and the free space can be shown first.
    public var downloadBytes: Int64 {
        switch self {
        case .rivok: 124_162_343
        case .hebrewSpeech: 1_636_622_464
        case .englishSpeech: 1_622_295_995
        case .speakerDiarization: 11_240_000
        }
    }

    func folders(_ models: LocalModels) -> [URL] {
        switch self {
        case .rivok: [models.rivok]
        case .hebrewSpeech: [models.hebrew]
        case .englishSpeech: [models.english, models.tokenizer]
        case .speakerDiarization: [models.speakerDiarization]
        }
    }

    /// English speech is useless without its tokenizer, so both count as one.
    public func isReady(_ models: LocalModels) -> Bool {
        switch self {
        case .rivok: models.rivokReady
        case .hebrewSpeech: models.hebrewReady
        case .englishSpeech: models.englishReady && models.tokenizerReady
        case .speakerDiarization: models.speakerDiarizationReady
        }
    }

    public static func missing(in models: LocalModels) -> [ModelPack] { allCases.filter { !$0.isReady(models) } }
}

/// One line of `fetch-models.sh --json-progress`.
public struct ModelInstallEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case progress(ModelInstaller.Progress)
        case verifying
        case done
        case failed(String)
    }
    public let pack: ModelPack
    public let kind: Kind

    /// nil for anything that is not a known event. A newer script may say more than this app reads.
    public init?(line: String) {
        struct Line: Decodable {
            let type, pack: String
            let message: String?
            let downloaded_bytes, total_bytes, speed_bps: Int64?
        }
        guard let line = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)),
            let pack = ModelPack(rawValue: line.pack)
        else { return nil }
        self.pack = pack
        switch line.type {
        case "pack_start", "progress":
            guard let downloaded = line.downloaded_bytes, let total = line.total_bytes, total > 0 else { return nil }
            kind = .progress(.init(downloaded: downloaded, total: total, bytesPerSecond: line.speed_bps ?? 0))
        case "verifying": kind = .verifying
        case "pack_done": kind = .done
        case "error": kind = .failed(line.message ?? ModelInstaller.stopped)
        default: return nil
        }
    }
}

/// A running installation: its output, and the way to stop it.
public struct ModelInstallRun: Sendable {
    public enum Output: Equatable, Sendable {
        case line(String)
        case ended(status: Int32)
    }
    public let output: AsyncStream<Output>
    public let cancel: @Sendable () -> Void
    public init(output: AsyncStream<Output>, cancel: @escaping @Sendable () -> Void) {
        self.output = output
        self.cancel = cancel
    }
}

/// Installs one pack. Tests supply scripted output, so no test downloads anything.
public protocol ModelInstallRunning: Sendable {
    func run(_ pack: ModelPack, home: URL) throws -> ModelInstallRun
}

/// Runs `fetch-models.sh` as a separate process. Recalld itself opens no connection.
public struct FetchScriptRunner: ModelInstallRunning {
    public let script: URL?
    private let environment: [String: String]

    public init(
        script: URL? = FetchScriptRunner.locate(), environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.script = script
        self.environment = environment
    }

    /// The copy sealed inside the app. A bare development binary uses the repository it was built in.
    public static func locate(
        bundle: URL = Bundle.main.bundleURL, resources: URL? = Bundle.main.resourceURL,
        executable: URL? = Bundle.main.executableURL
    ) -> URL? {
        func existing(_ url: URL?) -> URL? {
            url.flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }
        }
        if let sealed = existing(resources?.appending(path: "fetch-models.sh")) { return sealed }
        guard bundle.pathExtension != "app", var folder = executable?.resolvingSymlinksInPath() else { return nil }
        while folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
            if existing(folder.appending(path: "Package.swift")) != nil {
                return existing(folder.appending(path: "scripts/fetch-models.sh"))
            }
        }
        return nil
    }

    public func run(_ pack: ModelPack, home: URL) throws -> ModelInstallRun {
        guard let script else { throw ArchiveError.unavailable }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [script.path, "--json-progress", "--only", pack.rawValue]
        process.environment = environment.merging(["RECALLD_HOME": home.path]) { $1 }
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()

        let (output, continuation) = AsyncStream<ModelInstallRun.Output>.makeStream()
        let reader = pipe.fileHandleForReading
        // Reading blocks until the script writes, so it gets a thread of its own.
        DispatchQueue(label: "recalld.models.install", qos: .utility).async {
            var pending = Data()
            while case let chunk = reader.availableData, !chunk.isEmpty {
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    continuation.yield(.line(String(decoding: pending[..<end], as: UTF8.self)))
                    pending.removeSubrange(...end)
                }
            }
            ended.wait()
            continuation.yield(.ended(status: process.terminationStatus))
            continuation.finish()
        }
        return ModelInstallRun(output: output) {
            guard process.isRunning else { return }
            // Foundation gives each child its own process group. Ending the group ends curl too.
            let pid = process.processIdentifier
            let target = getpgid(pid) == pid ? -pid : pid
            kill(target, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                if process.isRunning { kill(target, SIGKILL) }
            }
        }
    }
}

/// Installs model packs one after another, on request only. Setup and Settings show the same
/// installer, so a download started in one is visible in the other.
@MainActor
public final class ModelInstaller: ObservableObject {
    public struct Progress: Equatable, Sendable {
        public var downloaded: Int64
        public var total: Int64
        public var bytesPerSecond: Int64
        public init(downloaded: Int64 = 0, total: Int64, bytesPerSecond: Int64 = 0) {
            self.downloaded = downloaded
            self.total = total
            self.bytesPerSecond = bytesPerSecond
        }
        public var fraction: Double { total > 0 ? min(1, max(0, Double(downloaded) / Double(total))) : 0 }
    }

    public enum PackState: Equatable, Sendable {
        /// `partial` bytes of an earlier attempt are on disk. The next one continues from there.
        case missing(partial: Int64)
        case queued
        case downloading(Progress)
        case verifying(Progress)
        case cancelling
        case failed(String)
        case installed

        var isBusy: Bool {
            switch self {
            case .queued, .downloading, .verifying, .cancelling: true
            case .missing, .failed, .installed: false
            }
        }
    }

    /// Room left over after an installation. Capture needs some of it at once.
    public static let headroom: Int64 = 1_000_000_000
    nonisolated static let stopped = "The installation stopped unexpectedly. Try again to continue."

    @Published public private(set) var states: [ModelPack: PackState] = [:]
    /// Why nothing was started, such as a full disk.
    @Published public private(set) var problem: String?
    @Published public private(set) var copied = false
    /// Runs after each pack, so waiting pictures and audio are read right away.
    public var onPackInstalled: ((ModelPack) -> Void)?
    public let home: URL
    var pasteboard = NSPasteboard.general
    private let models: LocalModels
    private let runner: any ModelInstallRunning
    private let freeBytes: (URL) -> Int64?
    private var queue: [ModelPack] = []
    private var active: (pack: ModelPack, cancel: @Sendable () -> Void)?
    private var reported: String?

    public init(
        paths: RecalldPaths, runner: any ModelInstallRunning = FetchScriptRunner(),
        freeBytes: @escaping (URL) -> Int64? = ModelInstaller.systemFreeBytes
    ) {
        home = paths.home
        models = LocalModels(paths: paths)
        self.runner = runner
        self.freeBytes = freeBytes
        refresh()
    }

    nonisolated public static func systemFreeBytes(_ home: URL) -> Int64? {
        (try? FileManager.default.attributesOfFileSystem(forPath: home.path)[.systemFreeSize] as? NSNumber)?.int64Value
    }

    public subscript(_ pack: ModelPack) -> PackState { states[pack] ?? .missing(partial: 0) }
    public var isBusy: Bool { states.values.contains(where: \.isBusy) }
    public var allInstalled: Bool { ModelPack.allCases.allSatisfy { self[$0] == .installed } }
    /// Packs that a click on Install All would start.
    public var installable: [ModelPack] { ModelPack.allCases.filter { !self[$0].isBusy && self[$0] != .installed } }
    public var remainingBytes: Int64 { installable.reduce(0) { $0 + remaining($1) } }

    /// Looks at the disk. The script also runs from a terminal, so a pack can appear at any time.
    public func refresh() {
        for pack in ModelPack.allCases where !self[pack].isBusy {
            if pack.isReady(models) {
                set(pack, .installed)
            } else if case .failed = self[pack] {
                continue
            } else {
                set(pack, .missing(partial: onDisk(pack)))
            }
        }
    }

    public func install(_ packs: [ModelPack]) {
        refresh()
        let wanted = packs.filter(installable.contains)
        guard !wanted.isEmpty else { return }
        let waiting = ModelPack.allCases.filter { self[$0].isBusy }
        let needed = (waiting + wanted).reduce(Self.headroom) { $0 + remaining($1) }
        if let free = freeBytes(home), free < needed {
            problem = "\(transferSize(needed)) of free space is needed. This disk has \(transferSize(free))."
            return
        }
        problem = nil
        for pack in wanted { set(pack, .queued) }
        queue += wanted
        startNext()
    }

    public func installAll() { install(ModelPack.allCases) }

    /// What was downloaded stays on disk.
    public func cancel(_ pack: ModelPack) {
        if let index = queue.firstIndex(of: pack) {
            queue.remove(at: index)
            set(pack, .missing(partial: onDisk(pack)))
        } else if let active, active.pack == pack, self[pack] != .cancelling {
            set(pack, .cancelling)
            active.cancel()
        }
    }

    /// Also runs when Recalld quits.
    public func cancelAll() { for pack in queue + (active.map { [$0.pack] } ?? []) { cancel(pack) } }

    private func startNext() {
        guard active == nil, !queue.isEmpty else { return }
        let pack = queue.removeFirst()
        let run: ModelInstallRun
        do { run = try runner.run(pack, home: home) } catch {
            set(pack, .failed("The installer is missing from this copy of Recalld. Use the command below."))
            return startNext()
        }
        reported = nil
        active = (pack, run.cancel)
        set(pack, .downloading(Progress(downloaded: onDisk(pack), total: pack.downloadBytes)))
        Task {
            var status: Int32 = -1
            for await output in run.output {
                switch output {
                case .line(let line): receive(line, for: pack)
                case .ended(let code): status = code
                }
            }
            finish(pack, status: status)
        }
    }

    private func receive(_ line: String, for pack: ModelPack) {
        guard let event = ModelInstallEvent(line: line), event.pack == pack, self[pack] != .cancelling else { return }
        switch event.kind {
        case .progress(let progress): set(pack, .downloading(progress))
        case .verifying: if case .downloading(let progress) = self[pack] { set(pack, .verifying(progress)) }
        case .failed(let message): reported = message
        // The end of the process and the files on disk decide.
        case .done: break
        }
    }

    private func finish(_ pack: ModelPack, status: Int32) {
        let cancelled = self[pack] == .cancelling
        active = nil
        if status == 0, pack.isReady(models) {
            set(pack, .installed)
            onPackInstalled?(pack)
        } else if cancelled {
            set(pack, .missing(partial: onDisk(pack)))
        } else {
            set(pack, .failed(reported ?? Self.stopped))
        }
        startNext()
    }

    private func set(_ pack: ModelPack, _ state: PackState) { if states[pack] != state { states[pack] = state } }
    private func remaining(_ pack: ModelPack) -> Int64 { max(0, pack.downloadBytes - onDisk(pack)) }

    private func onDisk(_ pack: ModelPack) -> Int64 {
        pack.folders(models).reduce(0) { sum, folder in
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            return (files?.compactMap { $0 as? URL } ?? []).reduce(sum) {
                $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
    }

    /// The raw folder names, for a tooltip.
    func folders(of pack: ModelPack) -> String {
        pack.folders(models).map { "models/" + $0.path.dropFirst(models.root.path.count + 1) }.joined(separator: "\n")
    }

    // MARK: Command line

    /// The same installation, for a terminal.
    public var command: String { Self.command(home: home, script: (runner as? FetchScriptRunner)?.script) }

    /// The script fills the development archive unless told otherwise, so any other archive is named.
    static func command(home: URL, script: URL?) -> String {
        func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let run = script.map { quoted($0.path) } ?? "./scripts/fetch-models.sh"
        let path = home.standardizedFileURL.path
        let usual = URL.applicationSupportDirectory.appending(path: "recalld-dev.noindex").standardizedFileURL.path
        return path == usual ? run : "RECALLD_HOME=\(quoted(path)) \(run)"
    }

    public func copyCommand() {
        copyLocally(command, to: pasteboard)
        copied = true
    }
}

/// Decimal units, like every download size on macOS: `124 MB`, `1.6 GB`.
func transferSize(_ count: Int64) -> String {
    let gigabytes = Double(count) / 1e9
    if gigabytes >= 0.9995 { return gigabytes.formatted(.number.precision(.fractionLength(1))) + " GB" }
    return (Double(count) / 1e6).formatted(.number.precision(.fractionLength(0))) + " MB"
}
