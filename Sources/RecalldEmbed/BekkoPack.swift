import CryptoKit
import Foundation

public enum BekkoModelVariant: String, Codable, CaseIterable, Sendable {
    case a8m = "bekko_a8m_v1"
    case a25m = "bekko_a25m_v1"

    public var expectedWeightsBytes: Int {
        switch self {
        case .a8m: 130_012_736
        case .a25m: 199_049_792
        }
    }

    public var expectedLayerCount: Int {
        switch self {
        case .a8m: 4
        case .a25m: 13
        }
    }

    public var weightsFilename: String {
        switch self {
        case .a8m: "b8.weights"
        case .a25m: "b25.weights"
        }
    }

    public static let bpeFilename = "bekko.bpe"
    public static let expectedBPEBytes = 8_321_277
    public static let manifestFilename = "manifest.json"
    public static let receiptFilename = "verified-receipt.json"
}

public struct BekkoPackManifest: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let generation: String
    public let variant: BekkoModelVariant
    public let dimension: Int
    public let weightsFilename: String
    public let weightsBytes: Int
    public let weightsSHA256: String
    public let bpeFilename: String
    public let bpeBytes: Int
    public let bpeSHA256: String
    public let license: String

    public init(
        formatVersion: Int = 1,
        generation: String,
        variant: BekkoModelVariant,
        dimension: Int = 384,
        weightsFilename: String,
        weightsBytes: Int,
        weightsSHA256: String,
        bpeFilename: String = BekkoModelVariant.bpeFilename,
        bpeBytes: Int = BekkoModelVariant.expectedBPEBytes,
        bpeSHA256: String,
        license: String = "MIT"
    ) {
        self.formatVersion = formatVersion
        self.generation = generation
        self.variant = variant
        self.dimension = dimension
        self.weightsFilename = weightsFilename
        self.weightsBytes = weightsBytes
        self.weightsSHA256 = weightsSHA256
        self.bpeFilename = bpeFilename
        self.bpeBytes = bpeBytes
        self.bpeSHA256 = bpeSHA256
        self.license = license
    }
}

/// Verified file-descriptor identity receipt written ONLY after install-time or idle full SHA-256
/// verification succeeds. Enables fast launch validation (A11) without hashing 200 MB on every CLI invocation.
public struct BekkoPackReceipt: Codable, Equatable, Sendable {
    public let manifestSHA256: String
    public let generation: String
    public let weights: FileIdentityReceipt
    public let bpe: FileIdentityReceipt
    public let verifiedAtEpochSeconds: Int64

    public init(
        manifestSHA256: String,
        generation: String,
        weights: FileIdentityReceipt,
        bpe: FileIdentityReceipt,
        verifiedAtEpochSeconds: Int64
    ) {
        self.manifestSHA256 = manifestSHA256
        self.generation = generation
        self.weights = weights
        self.bpe = bpe
        self.verifiedAtEpochSeconds = verifiedAtEpochSeconds
    }
}

/// Verified pair of tokenizer + encoder loaded from one immutable pack directory.
public final class BekkoRuntime: Sendable {
    public let manifest: BekkoPackManifest
    public let tokenizer: BekkoTokenizer
    public let encoder: BekkoEncoder

    public init(manifest: BekkoPackManifest, tokenizer: BekkoTokenizer, encoder: BekkoEncoder) {
        self.manifest = manifest
        self.tokenizer = tokenizer
        self.encoder = encoder
    }

    public func embedText(_ text: String, tokenLimit: Int = 64) throws(EmbedError) -> [Float] {
        let tokenized = try tokenizer.encode(text, limit: tokenLimit)
        guard !tokenized.overflow else { throw .tokenOverflow }
        return try encoder.embed(tokenized.ids)
    }
}

/// Loads and verifies optional Bekko packs using A11 two-tier integrity:
/// 1. `verifyAndWriteReceipt(...)` runs full SHA-256 on both weights and BPE (at install time or
///    periodic idle AC verification) and atomically renames `verified-receipt.json` into place.
/// 2. `openFast(...)` verifies the small `manifest.json` against the release-pinned SHA-256,
///    checks `verified-receipt.json` against `O_NOFOLLOW` `fstat` identities (device/inode/ctime/size),
///    and maps the exact verified descriptors read-only.
public enum BekkoPackLoader {
    /// Performs full SHA-256 verification of `manifest.json`, weights, and BPE, writes an atomic
    /// receipt file, and returns the live runtime.
    public static func verifyAndWriteReceipt(
        in directory: URL,
        pinnedManifestSHA256: String? = nil,
        maxSequenceLength: Int = BekkoEncoder.supportedMaxSequenceLength,
        exactGELU: Bool = true
    ) throws(EmbedError) -> BekkoRuntime {
        let (manifest, manifestDigest) = try loadManifest(in: directory, pinnedSHA256: pinnedManifestSHA256)
        let weightsURL = try safeChildURL(directory: directory, filename: manifest.weightsFilename)
        let bpeURL = try safeChildURL(directory: directory, filename: manifest.bpeFilename)

        let tokenizer = try BekkoTokenizer(
            url: bpeURL,
            expectedByteCount: manifest.bpeBytes,
            expectedSHA256: manifest.bpeSHA256)
        let encoder = try BekkoEncoder(
            url: weightsURL,
            maxSequenceLength: maxSequenceLength,
            exactGELU: exactGELU,
            expectedByteCount: manifest.weightsBytes,
            expectedSHA256: manifest.weightsSHA256)
        guard encoder.geometry.hiddenDim == manifest.dimension,
            encoder.geometry.layerCount == manifest.variant.expectedLayerCount
        else {
            throw .invalidGeometry
        }

        let receipt = BekkoPackReceipt(
            manifestSHA256: manifestDigest,
            generation: manifest.generation,
            weights: encoder.receipt,
            bpe: tokenizer.receipt,
            verifiedAtEpochSeconds: Int64(Date().timeIntervalSince1970))
        try writeReceiptAtomically(receipt, to: directory.appending(path: BekkoModelVariant.receiptFilename))
        return BekkoRuntime(manifest: manifest, tokenizer: tokenizer, encoder: encoder)
    }

    /// Fast launch open: validates the small `manifest.json` against `pinnedManifestSHA256` and
    /// checks the `fstat` receipt (`O_NOFOLLOW`) on both mapped descriptors without rehashing 200 MB.
    public static func openFast(
        in directory: URL,
        pinnedManifestSHA256: String? = nil,
        maxSequenceLength: Int = BekkoEncoder.supportedMaxSequenceLength,
        exactGELU: Bool = true
    ) throws(EmbedError) -> BekkoRuntime {
        let (manifest, manifestDigest) = try loadManifest(in: directory, pinnedSHA256: pinnedManifestSHA256)
        let receiptURL = directory.appending(path: BekkoModelVariant.receiptFilename)
        let receiptFile = try ReadOnlyMappedFile(path: receiptURL.path)
        let receiptData = try receiptFile.copyData(at: 0, count: receiptFile.byteCount)
        let receipt: BekkoPackReceipt
        do {
            receipt = try JSONDecoder().decode(BekkoPackReceipt.self, from: receiptData)
        } catch {
            throw .receiptMismatch
        }
        guard receipt.manifestSHA256.caseInsensitiveCompare(manifestDigest) == .orderedSame,
            receipt.generation == manifest.generation
        else {
            throw .receiptMismatch
        }

        let weightsURL = try safeChildURL(directory: directory, filename: manifest.weightsFilename)
        let bpeURL = try safeChildURL(directory: directory, filename: manifest.bpeFilename)

        let tokenizer = try BekkoTokenizer(
            url: bpeURL,
            expectedByteCount: manifest.bpeBytes,
            expectedReceipt: receipt.bpe,
            validateAllTableEntries: false)
        let encoder = try BekkoEncoder(
            url: weightsURL,
            maxSequenceLength: maxSequenceLength,
            exactGELU: exactGELU,
            expectedByteCount: manifest.weightsBytes,
            expectedReceipt: receipt.weights)
        guard encoder.geometry.hiddenDim == manifest.dimension,
            encoder.geometry.layerCount == manifest.variant.expectedLayerCount
        else {
            throw .invalidGeometry
        }
        return BekkoRuntime(manifest: manifest, tokenizer: tokenizer, encoder: encoder)
    }

    /// Reads `manifest.json` without mapping weights so daemons can check for an installed opt-in pack lazily.
    public static func readManifest(in directory: URL) -> BekkoPackManifest? {
        try? loadManifest(in: directory, pinnedSHA256: nil).0
    }

    /// Opens a verified opt-in pack via receipt-checked `openFast`, returning `nil` cleanly when absent or unverified.
    public static func discoverVerifiedPack(
        in directory: URL, pinnedManifestSHA256: String? = nil, maxSequenceLength: Int = 128
    ) -> BekkoRuntime? {
        try? openFast(
            in: directory, pinnedManifestSHA256: pinnedManifestSHA256, maxSequenceLength: maxSequenceLength)
    }

    private static func loadManifest(
        in directory: URL, pinnedSHA256: String?
    ) throws(EmbedError) -> (BekkoPackManifest, String) {
        let manifestURL = directory.appending(path: BekkoModelVariant.manifestFilename)
        let file = try ReadOnlyMappedFile(path: manifestURL.path, expectedSHA256: pinnedSHA256)
        let digest = file.sha256Hex()
        let data = try file.copyData(at: 0, count: file.byteCount)
        let manifest: BekkoPackManifest
        do {
            manifest = try JSONDecoder().decode(BekkoPackManifest.self, from: data)
        } catch {
            throw .invalidHeader
        }
        guard manifest.formatVersion == 1,
            !manifest.generation.isEmpty,
            manifest.dimension == 384,
            manifest.weightsBytes == manifest.variant.expectedWeightsBytes,
            manifest.bpeBytes == BekkoModelVariant.expectedBPEBytes
        else {
            throw .invalidHeader
        }
        return (manifest, digest)
    }

    private static func safeChildURL(directory: URL, filename: String) throws(EmbedError) -> URL {
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("\\"),
            filename != ".", filename != "..", !filename.utf8.contains(0)
        else {
            throw .invalidHeader
        }
        return directory.appending(path: filename)
    }

    private static func writeReceiptAtomically(_ receipt: BekkoPackReceipt, to destination: URL) throws(EmbedError) {
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            data = try encoder.encode(receipt)
        } catch {
            throw .invalidHeader
        }
        let tmp = destination.deletingLastPathComponent().appending(path: ".receipt-\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: .withoutOverwriting)
            guard unsafe rename(tmp.path, destination.path) == 0 else {
                try? FileManager.default.removeItem(at: tmp)
                throw EmbedError.openFailed(errno)
            }
        } catch let err as EmbedError {
            throw err
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw .openFailed(EIO)
        }
    }
}
