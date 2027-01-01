import Accelerate
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RecalldCore
import Synchronization

public struct OCRHints: Sendable {
    public enum Source: Sendable { case archive, liveRing }
    /// Only an actual capture ring hit opts in. Disk, catch-up and on-demand OCR default to stock.
    public var source: Source = .archive
    package var liveVision: LiveVisionReuse?
    public var hebrewKeyboard: Bool
    public var hebrewApp: Bool
    public var hebrewScript: Bool
    public var alwaysBilingual: Bool
    public var needsHebrew: Bool { alwaysBilingual || hebrewKeyboard || hebrewApp || hebrewScript }

    public init(
        title: String = "", axText: String = "", hebrewKeyboard: Bool = false,
        hebrewApp: Bool = false, alwaysBilingual: Bool = false
    ) {
        self.hebrewKeyboard = hebrewKeyboard
        self.hebrewApp = hebrewApp
        self.alwaysBilingual = alwaysBilingual
        hebrewScript =
            title.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
            || axText.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
    }

    /// Read this at capture time. Input source may have changed by the time OCR runs.
    @MainActor public static func currentKeyboardIsHebrew() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
        else { return false }
        let languages = Unmanaged<CFArray>.fromOpaque(value).takeUnretainedValue() as? [String]
        return languages?.contains { $0 == "he" || $0.hasPrefix("he-") } == true
    }
}

public protocol ScreenTextExtracting: Sendable {
    func warmUp() async
    func hasHebrewModel() async -> Bool
    func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction
    func releaseMemory() async
}

extension ScreenTextExtracting {
    public func hasHebrewModel() async -> Bool { true }
    public func releaseMemory() async {}
}

public struct VisionPassResult: Sendable {
    public let observation: Observation
    public let preparedImage: CGImage
    public let latinRegions: [CGRect]
    public let latinWords: [CGRect]
    public let strictASCII: [CGRect]

    public init(
        observation: Observation, preparedImage: CGImage,
        latinRegions: [CGRect], latinWords: [CGRect], strictASCII: [CGRect]
    ) {
        self.observation = observation
        self.preparedImage = preparedImage
        self.latinRegions = latinRegions
        self.latinWords = latinWords
        self.strictASCII = strictASCII
    }
}

/// Optional fast-path interface allowing `ArchiveIndexer` to decouple Vision ANE workers
/// from Rivok CPU lanes during high-throughput AC catch-up with zero head-of-line blocking.
public protocol DecoupledScreenTextExtracting: ScreenTextExtracting {
    var hebrewLaneCount: Int { get }
    func recognizeVisionOnly(_ image: CGImage, maxWidth: Int) async -> VisionPassResult?
    func recognizeHebrew(_ visionPass: VisionPassResult, forceFull: Bool) async -> Observation?
}

public struct OCRExtraction: Sendable {
    public let observations: [Observation]
    public let failed: Bool
    public init(_ observations: [Observation], failed: Bool = false) {
        self.observations = observations
        self.failed = failed
    }
}

public struct BilingualOCRPipeline: DecoupledScreenTextExtracting {
    private let vision = VisionOCREngine()
    private let recognitionModels: LiveCTCModels
    private let workers: [HebrewWorker]
    private let workerPool: HebrewWorkerLeasePool
    public var hebrewLaneCount: Int { workers.count }

    public init(models: LocalModels, nrtrHebrewOnlyGate: Bool = true) {
        self.init(
            models: models, nrtrHebrewOnlyGate: nrtrHebrewOnlyGate,
            recognitionModels: LiveCTCModels(cache: models.liveCTCCache))
    }

    init(models: LocalModels, nrtrHebrewOnlyGate: Bool = true, recognitionModels: LiveCTCModels) {
        self.recognitionModels = recognitionModels
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let lanes = min(4, max(2, cores / 4))
        workers = (0..<lanes).map { _ in
            HebrewWorker(models: models, gated: nrtrHebrewOnlyGate, recognitionModels: recognitionModels)
        }
        workerPool = HebrewWorkerLeasePool(laneCount: lanes)
    }

    public func warmUp() async { await vision.warmUp() }
    public func hasHebrewModel() async -> Bool { await workers[0].available }
    public func releaseMemory() async {
        for (idx, worker) in workers.enumerated() {
            await worker.unload()
            workerPool.markUnloaded(idx)
        }
        recognitionModels.live.unload()
    }

    /// Distinguishes genuine Hebrew text on screen (>= 1 word with >= 3 Hebrew letters, or
    /// >= 2 distinct Hebrew tokens) from isolated 2-letter UI/icon artifacts.
    public static func hasConfirmedHebrew(_ observation: Observation) -> Bool {
        var twoLetterTokens = 0
        for token in observation.text.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }) {
            let heCount = token.unicodeScalars.count(where: HebrewPostProcessor.isHebrewBlock)
            if heCount >= 3 { return true }
            if heCount >= 2 { twoLetterTokens += 1 }
        }
        return twoLetterTokens >= 2
    }

    public func recognizeVisionOnly(_ image: CGImage, maxWidth: Int) async -> VisionPassResult? {
        if Task.isCancelled { return nil }
        let prepared: CGImage =
            if image.width > maxWidth {
                (try? StillStore.resized(image, width: maxWidth, interpolation: .medium)) ?? image
            } else {
                image
            }
        guard let res = try? await vision.recognizeWithCoverage(prepared, maxWidth: maxWidth) else { return nil }
        if Task.isCancelled { return nil }
        return VisionPassResult(
            observation: res.observation, preparedImage: prepared,
            latinRegions: res.latinRegions, latinWords: res.latinWords, strictASCII: res.strictASCII)
    }

    public func recognizeHebrew(_ visionPass: VisionPassResult, forceFull: Bool) async -> Observation? {
        if Task.isCancelled { return nil }
        let idx = workerPool.acquire(preferWarm: EnergySwitches.current.warmHebrewWorker)
        let hebrew = workers[idx]
        var loaded = false
        defer { workerPool.release(idx, loaded: loaded) }
        guard let detection = try? await hebrew.detect(visionPass.preparedImage) else {
            loaded = await hebrew.isLoaded
            return nil
        }
        loaded = true
        if Task.isCancelled { return nil }
        return try? await hebrew.recognize(
            detection, latinRegions: visionPass.latinRegions, latinWords: visionPass.latinWords,
            strictASCII: visionPass.strictASCII, forceFull: forceFull
        ).observation
    }

    public func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
        // A structured child keeps indexing cancellation attached to the inference work.
        await withTaskGroup(of: OCRExtraction.self) { group in
            group.addTask(priority: .utility) { await extract(image, hints: hints) }
            return await group.next() ?? OCRExtraction([])
        }
    }

    private func extract(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
        if Task.isCancelled { return OCRExtraction([]) }
        let forceFull = hints.hebrewApp || hints.hebrewKeyboard || hints.hebrewScript
        let maxWidth = forceFull ? 2048 : 1920
        let reuse = hints.liveVision.flatMap { $0.matches(hints) ? $0 : nil }
        // A pixel-identical return can bypass both engines. Recheck the slot
        // after the worker hop in case capture retired it in the meantime.
        if let reuse, reuse.changedRows.isEmpty {
            let width = min(image.width, maxWidth)
            let size = CGSize(width: width, height: max(1, width * image.height / image.width))
            if let previous = reuse.exact(size: size, maxWidth: maxWidth) {
                var output = [previous.primary.observation]
                if hints.needsHebrew, let second = previous.hebrew, workers.indices.contains(second.worker),
                    await workers[second.worker].canReuse(second.generation),
                    reuse.exact(size: size, maxWidth: maxWidth)?.hebrew === second
                {
                    output.append(second.observation)
                }
                if Task.isCancelled { return OCRExtraction([]) }
                if !hints.needsHebrew || output.count == 2 {
                    EnergyCounters.shared.increment(\.liveVisionExact)
                    if hints.needsHebrew { EnergyCounters.shared.increment(\.liveBilingualExact) }
                    reuse.save(previous.primary, hebrew: previous.hebrew)
                    return OCRExtraction(output)
                }
            }
        }
        // Resize oversized Retina screenshots once so Vision and Rivok do not each pay for a
        // separate CoreGraphics resample pass or hold duplicate full-resolution buffers.
        let prepared: CGImage =
            if image.width > maxWidth {
                (try? StillStore.resized(image, width: maxWidth, interpolation: .medium)) ?? image
            } else {
                image
            }
        // Overlap single-threaded CPU FP32 detection with Vision ANE (~190ms hidden inside Vision).
        // Either tier can still succeed alone. Only lease a Hebrew worker when Hebrew OCR is needed.
        async let visionResult = try? vision.recognizeWithCoverage(
            prepared, maxWidth: maxWidth, reuse: reuse,
            includeLatinCoverage: hints.source != .liveRing || hints.needsHebrew)
        let leasedIndex: Int? =
            hints.needsHebrew
            ? workerPool.acquire(preferWarm: EnergySwitches.current.warmHebrewWorker)
            : nil
        var leasedLoaded = false
        defer {
            if let leasedIndex {
                workerPool.release(leasedIndex, loaded: leasedLoaded)
            }
        }
        let detection: RivokOCR.Detection?
        if let leasedIndex {
            let hebrew = workers[leasedIndex]
            detection = try? await hebrew.detect(prepared, source: hints.source)
            leasedLoaded = detection != nil ? true : await hebrew.isLoaded
        } else {
            detection = nil
        }
        let primary = await visionResult
        if Task.isCancelled { return OCRExtraction([]) }
        let mixed: HebrewWorker.Recognition?
        if let leasedIndex, let detection {
            let hebrew = workers[leasedIndex]
            mixed = try? await hebrew.recognize(
                detection, latinRegions: primary?.latinRegions ?? [], latinWords: primary?.latinWords ?? [],
                strictASCII: primary?.strictASCII ?? [], forceFull: forceFull, source: hints.source)
        } else {
            mixed = nil
        }
        if Task.isCancelled { return OCRExtraction([], failed: false) }
        let failed = primary == nil || (hints.needsHebrew && mixed == nil)
        if let reuse, let primary, !failed {
            var second: LiveVisionReuse.Hebrew?
            if let mixed, let generation = mixed.generation, let leasedIndex {
                second = .init(observation: mixed.observation, worker: leasedIndex, generation: generation)
            }
            reuse.save(primary, hebrew: second)
        }
        return OCRExtraction([primary?.observation, mixed?.observation].compactMap { $0 }, failed: failed)
    }

    final class HebrewWorkerLeasePool: Sendable {
        private struct State {
            var active: [Int]
            var loaded: [Bool]
            var roundRobin: Int = 0
        }

        private let state: Mutex<State>
        let laneCount: Int

        init(laneCount: Int) {
            let count = max(1, laneCount)
            self.laneCount = count
            self.state = Mutex(
                State(active: Array(repeating: 0, count: count), loaded: Array(repeating: false, count: count)))
        }

        /// Prefers an idle already-loaded worker for serial jobs to avoid cold-loading duplicate
        /// ~106 MiB ONNX sessions, while spilling cleanly to additional lanes on concurrent overlap.
        func acquire(preferWarm: Bool) -> Int {
            state.withLock { s in
                if !preferWarm {
                    let idx = s.roundRobin % laneCount
                    s.roundRobin &+= 1
                    s.active[idx] += 1
                    return idx
                }
                if let warmIdle = (0..<laneCount).first(where: { s.active[$0] == 0 && s.loaded[$0] }) {
                    s.active[warmIdle] += 1
                    EnergyCounters.shared.increment(\.hebrewWarmReuses)
                    return warmIdle
                }
                if let coldIdle = (0..<laneCount).first(where: { s.active[$0] == 0 }) {
                    if s.loaded.contains(true) {
                        EnergyCounters.shared.increment(\.hebrewColdSpills)
                    }
                    s.active[coldIdle] += 1
                    return coldIdle
                }
                // All lanes busy: pick the least-loaded lane (lowest index breaks ties).
                let chosen = (0..<laneCount).min(by: { s.active[$0] < s.active[$1] }) ?? 0
                s.active[chosen] += 1
                return chosen
            }
        }

        func release(_ index: Int, loaded: Bool) {
            state.withLock { s in
                guard index >= 0 && index < laneCount else { return }
                s.active[index] = max(0, s.active[index] - 1)
                s.loaded[index] = loaded
            }
        }

        func markUnloaded(_ index: Int) {
            state.withLock { s in
                guard index >= 0 && index < laneCount else { return }
                s.loaded[index] = false
            }
        }
    }

    private actor HebrewWorker {
        struct Recognition: Sendable {
            let observation: Observation
            let generation: UUID?
        }

        let models: LocalModels
        let gated: Bool
        let recognitionModels: LiveCTCModels
        var engine: RivokOCR?
        private var generation: UUID?
        private var revisions: [LiveCTCModels.Revision]?
        var isLoaded: Bool { engine != nil }
        var available: Bool { engine != nil || models.rivokReady }

        init(models: LocalModels, gated: Bool, recognitionModels: LiveCTCModels) {
            self.recognitionModels = recognitionModels
            self.models = models
            self.gated = gated
        }

        func unload() {
            engine = nil
            generation = nil
            revisions = nil
        }

        func canReuse(_ expected: UUID) -> Bool {
            guard expected == generation, let revisions, models.rivokReady else { return false }
            return revisions == models.rivokRevisions
        }

        func detect(_ image: CGImage, source: OCRHints.Source = .archive) throws -> RivokOCR.Detection {
            try Task.checkCancellation()
            if engine == nil {
                guard models.rivokReady else { throw ModelError.notProvisioned(models.rivok.lastPathComponent) }
                var config = RivokOCRConfiguration.word
                config.ctc = "server-svtrv2/ctc.int8.onnx"
                config.nrtrHebrewOnlyGate = gated
                // Round-2 Autoresearch-proven config:
                // - maxNRTRFallbacks = 0 keeps 99.6% HE recall while freeing 95 MB RAM/lane + ~200ms/frame.
                // - batchSize = 1 is 2.1× faster than batchSize = 4 on Apple Silicon CPU INT8 SVTRv2.
                // - hebrewProbeCount = 16 prioritizes Vision-uncovered crops so mixed EN/HE panes never miss.
                // - maxSide = 1280 preserves small 2-letter Hebrew words on 3456px Retina dark-mode chat UIs.
                config.maxNRTRFallbacks = 0
                config.hebrewProbeCount = 16
                config.maxSide = 1280
                config.maxWidth = 256
                config.batchSize = 1
                config.recognitionCacheBytes = 8 << 20
                config.concurrentBatches = min(3, max(2, ProcessInfo.processInfo.activeProcessorCount / 5))
                let before = models.rivokRevisions
                engine = try RivokOCR(
                    runtime: OrtRuntime(intraOpThreads: 1), modelsDirectory: models.rivok.path, configuration: config,
                    recognitionModels: recognitionModels, firstSource: source)
                if let before, before == models.rivokRevisions {
                    revisions = before
                    generation = UUID()
                }
                EnergyCounters.shared.increment(\.hebrewWorkerLoads)
            }
            guard let engine else { throw ModelError.inferenceFailed }
            return try engine.detect(BGRImage(image))
        }

        func recognize(
            _ detection: RivokOCR.Detection, latinRegions: [CGRect], latinWords: [CGRect],
            strictASCII: [CGRect], forceFull: Bool, source: OCRHints.Source = .archive
        ) throws -> Recognition {
            try Task.checkCancellation()
            guard let engine else { throw ModelError.inferenceFailed }
            let lines = try engine.read(
                detection, latinRegions: latinRegions, latinWords: latinWords,
                strictASCII: strictASCII, forceFull: forceFull, source: source
            ).lines
            return Recognition(
                observation: RivokOCR.observation(lines, width: detection.image.width, height: detection.image.height),
                generation: generation)
        }
    }
}

extension BGRImage {
    init(_ image: CGImage) throws {
        let width = image.width
        let height = image.height
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        var bgrx = [UInt8](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        try bgrx.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: space, bitmapInfo: bitmapInfo)
            else { throw ArchiveError.damaged }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var bgr = [UInt8](repeating: 0, count: width * height * 3)
        let error: vImage_Error = bgrx.withUnsafeMutableBytes { srcBytes in
            bgr.withUnsafeMutableBytes { dstBytes in
                var src = vImage_Buffer(
                    data: srcBytes.baseAddress, height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width * 4)
                var dst = vImage_Buffer(
                    data: dstBytes.baseAddress, height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width * 3)
                // Little-endian noneSkipFirst stores [B, G, R, X]; stripping byte 3 yields [B, G, R].
                return vImageConvert_RGBA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
            }
        }
        guard error == kvImageNoError else { throw ArchiveError.damaged }
        self.init(width: width, height: height, data: bgr)
    }
}

extension RivokOCR {
    static func observation(_ lines: [OCRLine], width: Int, height: Int) -> Observation {
        .lines(
            lines.map { line in
                let b = line.box
                return (
                    line.text,
                    CGRect(
                        x: Double(b.x1) / Double(width), y: Double(b.y1) / Double(height),
                        width: Double(b.x2 - b.x1) / Double(width), height: Double(b.y2 - b.y1) / Double(height))
                )
            }, source: .paddleOCRHe)
    }
}
