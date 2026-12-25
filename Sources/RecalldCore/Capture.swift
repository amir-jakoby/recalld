import Foundation

public enum TextSource: Int, Sendable, Codable, CaseIterable {
    case visionOCR, axLite, paddleOCRHe
    public var name: String { ["vision_ocr", "ax_lite", "paddleocr_he"][rawValue] }
}

public struct Display: Codable, Sendable {
    public var uuid: String
    public var width, height: Int
    public var scale: Double
    public init(uuid: String, width: Int, height: Int, scale: Double) {
        self.uuid = uuid
        self.width = width
        self.height = height
        self.scale = scale
    }
}

public struct Frame: Codable, Sendable {
    public var timeMS: Int64
    public var monotonicNS: Int64
    public var display: Display
    public var bundle, app, title, url: String
    public var window: Int
    public var still: String?
    public init(
        timeMS: Int64, monotonicNS: Int64, display: Display, bundle: String, app: String,
        title: String = "", url: String = "", window: Int = 1, still: String? = nil
    ) {
        self.timeMS = timeMS
        self.monotonicNS = monotonicNS
        self.display = display
        self.bundle = bundle
        self.app = app
        self.title = title
        self.url = url
        self.window = window
        self.still = still
    }
}

public struct Observation: Codable, Sendable {
    public var source: TextSource
    public var text: String
    public var lines: [LineBox]
    public init(_ source: TextSource, _ text: String, lines: [LineBox] = []) {
        self.source = source
        self.text = text
        self.lines = lines
    }
}

public struct AudioChunk: Codable, Sendable {
    public var startMS, endMS: Int64
    public var channel: String
    public var path: String
    public init(startMS: Int64, endMS: Int64, channel: String, path: String) {
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.path = path
    }
}

public struct Transcript: Codable, Sendable {
    public var text, language, speaker: String
    public var wordTimings: Data?
    public init(_ text: String, language: String, speaker: String, wordTimings: Data? = nil) {
        self.text = text
        self.language = language
        self.speaker = speaker
        self.wordTimings = wordTimings
    }
}

public protocol Transcriber: Sendable { func transcribe(_ chunk: AudioChunk) async throws -> Transcript }
public protocol Clock: Sendable {
    var nowMS: Int64 { get }
    var monotonicNS: Int64 { get }
}
public protocol PowerSource: Sendable {
    var batteryPercent: Int? { get }
    var thermalState: ProcessInfo.ThermalState { get }
}

public struct ScreenshotRequest: Sendable {
    public let file: URL
    public let frameIndex: Int
    public let ptsNS: Int64?
    public let crop: [Double]
    public let maxWidth: Int
    public let maxBytes: Int

    public init(
        file: URL, frameIndex: Int = 0, ptsNS: Int64? = nil, crop: [Double] = [0, 0, 1, 1],
        maxWidth: Int = 1280, maxBytes: Int = 524288
    ) {
        self.file = file
        self.frameIndex = frameIndex
        self.ptsNS = ptsNS
        self.crop = crop
        self.maxWidth = maxWidth
        self.maxBytes = maxBytes
    }
}
public protocol MediaReader: Sendable {
    func jpeg(_ request: ScreenshotRequest) throws -> Data
    func jpegAsync(_ request: ScreenshotRequest) async throws -> Data
}
extension MediaReader {
    public func jpegAsync(_ request: ScreenshotRequest) async throws -> Data { try jpeg(request) }
}
