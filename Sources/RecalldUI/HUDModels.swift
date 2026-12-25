import CoreGraphics
import Foundation
import RecalldCore
import RecalldMedia

public enum SearchMode: String, Sendable, CaseIterable {
    case substring, words, semantic
    public var title: String {
        switch self {
        case .substring: "Substring"
        case .words: "Words"
        case .semantic: "Meaning"
        }
    }
}

public enum SourceFilter: String, Sendable, CaseIterable {
    case all, screen, meetings
    public var title: String { ["all": "All", "screen": "Screen", "meetings": "Meetings"][rawValue] ?? rawValue }
}

public enum LanguageFilter: String, Sendable, CaseIterable {
    case all, he, en
    public var title: String { self == .all ? "All" : rawValue.uppercased() }
}

public enum HUDLayoutMode: String, Sendable, CaseIterable {
    case split, transcript, screen
    public var title: String {
        switch self {
        case .split: "Split"
        case .transcript: "Transcript"
        case .screen: "Screen"
        }
    }
}

public enum HUDMeetingVisualSource: String, Sendable, CaseIterable {
    case both, myScreen, callWindow
    public var title: String {
        switch self {
        case .both: "Both"
        case .myScreen: "My Screen"
        case .callWindow: "Call Window"
        }
    }
}

/// One distinct captured screen frame that occurred during a meeting, shown in Visual Moments.
public struct MeetingVisualMoment: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let timeMS: Int64
    public let appName: String
    public let title: String
    public let bundleID: String
    public let isSlideKeyframe: Bool
    public let slideChangeScore: Double
    public init(
        id: Int64, timeMS: Int64, appName: String, title: String, bundleID: String = "",
        isSlideKeyframe: Bool = false, slideChangeScore: Double = 0
    ) {
        self.id = id
        self.timeMS = timeMS
        self.appName = appName
        self.title = title
        self.bundleID = bundleID
        self.isSlideKeyframe = isSlideKeyframe
        self.slideChangeScore = slideChangeScore
    }
}

/// The sync sample that starts the GOP of a frame. `frameID` keys `media/thumbs.db`.
public struct SyncRef: Sendable, Equatable {
    public let frameID: Int64
    public let index: Int
    public let ptsNS: Int64
    public init(frameID: Int64, index: Int, ptsNS: Int64) {
        self.frameID = frameID
        self.index = index
        self.ptsNS = ptsNS
    }
}

public struct MediaRef: Sendable, Equatable {
    public let chunkID: Int64
    public let file: URL
    public let isMovie: Bool
    public let frameIndex: Int
    public let ptsNS: Int64?
    public let sync: SyncRef?
    /// False while the writer still owns the chunk. The tail may not be readable yet.
    public let sealed: Bool

    public init(
        chunkID: Int64, file: URL, isMovie: Bool, frameIndex: Int, ptsNS: Int64? = nil, sync: SyncRef? = nil,
        sealed: Bool = true
    ) {
        self.chunkID = chunkID
        self.file = file
        self.isMovie = isMovie
        self.frameIndex = frameIndex
        self.ptsNS = ptsNS
        self.sync = sync
        self.sealed = sealed
    }

    var syncPoint: HEVCDecoder.SyncPoint? {
        guard let sync, sync.index <= frameIndex, sync.ptsNS >= 0 else { return nil }
        return HEVCDecoder.SyncPoint(index: sync.index, ptsNS: sync.ptsNS)
    }
}

/// One captured frame with everything the scrubber needs, so a scrub tick never reads the database.
public struct Moment: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let timeMS: Int64
    public let segmentID: Int64
    public let media: MediaRef?
    public init(id: Int64, timeMS: Int64, segmentID: Int64 = 0, media: MediaRef? = nil) {
        self.id = id
        self.timeMS = timeMS
        self.segmentID = segmentID
        self.media = media
    }
}

public enum FrameFidelity: Sendable, Equatable {
    /// A different frame (the preceding sync thumbnail). Always drawn dimmed, never with boxes.
    case approximate
    /// The requested frame at reduced resolution.
    case preview
    /// The requested frame at capture resolution.
    case exact
}

public struct FrameDisplay: Sendable {
    public enum Note: Sendable, Equatable { case seeking, recording, unavailable }
    public let frameID: Int64
    public let image: CGImage?
    public let fidelity: FrameFidelity
    public let note: Note?
    public init(frameID: Int64, image: CGImage?, fidelity: FrameFidelity, note: Note? = nil) {
        self.frameID = frameID
        self.image = image
        self.fidelity = fidelity
        self.note = note
    }
}

public struct FrameText: Sendable, Equatable {
    public let source: TextSource
    public let body: String
    public let lines: [LineBox]
    public init(source: TextSource, body: String, lines: [LineBox] = []) {
        self.source = source
        self.body = body
        self.lines = lines
    }

    public func text(of line: LineBox) -> String? {
        body.utf8Slice(Int(line.start)..<(Int(line.start) + Int(line.length)))
    }
}

public struct FrameContext: Sendable, Equatable {
    public let frameID: Int64
    public let timeMS: Int64
    public let appName, bundleID, title, url, filePath: String
    public let pixelWidth, pixelHeight: Int
    public let texts: [FrameText]

    public init(
        frameID: Int64, timeMS: Int64, appName: String = "", bundleID: String = "", title: String = "",
        url: String = "", filePath: String = "", pixelWidth: Int = 0, pixelHeight: Int = 0, texts: [FrameText] = []
    ) {
        self.frameID = frameID
        self.timeMS = timeMS
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.url = url
        self.filePath = filePath
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.texts = texts
    }

    public func text(_ source: TextSource) -> FrameText? { texts.first { $0.source == source && !$0.body.isEmpty } }

    /// Merges Vision Latin lines with non-overlapping Hebrew/mixed lines from `paddleOCRHe`
    /// into a single reading-order `FrameText` so partial Hebrew overlays (e.g. a WhatsApp
    /// toast on an English app) never erase the rest of the page's selectable boxes or text.
    public var geometry: FrameText? {
        let vision = texts.first { $0.source == .visionOCR && !$0.lines.isEmpty }
        let hebrew = texts.first { $0.source == .paddleOCRHe && !$0.lines.isEmpty }
        guard let vision, let hebrew else { return hebrew ?? vision }
        return Self.mergeBilingualGeometry(vision: vision, hebrew: hebrew)
    }

    /// Clean merged OCR text combining Vision English/Latin with genuine Hebrew lines from
    /// `paddleOCRHe` (falling back gracefully when only one OCR source exists).
    public var mergedOCRText: FrameText? {
        if let geom = geometry { return geom }
        let vision = text(.visionOCR)
        let hebrew = text(.paddleOCRHe)
        guard let vision, let hebrew else { return hebrew ?? vision }
        let heLines = hebrew.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { Self.containsHebrew($0) }
        let visionLines = vision.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let allHeLines = hebrew.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // If Hebrew has zero Hebrew letters AND Vision has substantially more lines, Vision owns the page.
        if heLines.isEmpty {
            return visionLines.count > allHeLines.count * 2 ? vision : hebrew
        }
        // If Hebrew dominates (e.g. WhatsApp/Telegram), keep full Hebrew text.
        if heLines.count >= max(3, visionLines.count / 2) { return hebrew }
        let combined = (visionLines + heLines).joined(separator: "\n")
        return FrameText(source: .paddleOCRHe, body: combined)
    }

    private static func mergeBilingualGeometry(vision: FrameText, hebrew: FrameText) -> FrameText {
        struct Entry {
            let text: String
            let rect: CGRect
            let isHebrew: Bool
        }
        func rect(of box: LineBox) -> CGRect {
            CGRect(
                x: Double(box.minX) / 65535.0, y: Double(box.minY) / 65535.0,
                width: max(0, Double(box.maxX) - Double(box.minX)) / 65535.0,
                height: max(0, Double(box.maxY) - Double(box.minY)) / 65535.0)
        }
        func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
            let inter = a.intersection(b)
            guard !inter.isNull, !inter.isEmpty else { return false }
            let minArea = min(a.width * a.height, b.width * b.height)
            guard minArea > 0 else { return false }
            return (inter.width * inter.height) / minArea >= 0.35
        }

        let heEntries: [Entry] = hebrew.lines.compactMap { box in
            guard let t = hebrew.text(of: box)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return nil
            }
            let hasHe = Self.containsHebrew(t)
            return Entry(text: t, rect: rect(of: box), isHebrew: hasHe)
        }
        let visEntries: [Entry] = vision.lines.compactMap { box in
            guard let t = vision.text(of: box)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return nil
            }
            return Entry(text: t, rect: rect(of: box), isHebrew: false)
        }

        // Keep genuine Hebrew lines from Rivok (winning over garbled Vision boxes at the same spot),
        // plus all Vision lines not covered by a Hebrew line, plus any Rivok non-Hebrew lines in areas
        // Vision didn't cover at all (e.g. mixed-script chat lines).
        let realHe = heEntries.filter(\.isHebrew)
        var merged: [Entry] = realHe
        for v in visEntries {
            if realHe.contains(where: { overlaps($0.rect, v.rect) }) { continue }
            merged.append(v)
        }
        for h in heEntries where !h.isHebrew {
            // Only keep non-Hebrew Rivok fragments if they are substantive (>= 3 alnum chars) and
            // completely uncovered by Vision (avoids noisy 2-char artifacts like "C o 7" or "2w").
            let alnum = h.text.unicodeScalars.count(where: {
                $0.properties.isAlphabetic || CharacterSet.decimalDigits.contains($0)
            })
            guard alnum >= 3 else { continue }
            if merged.contains(where: { overlaps($0.rect, h.rect) }) { continue }
            merged.append(h)
        }

        merged.sort { a, b in
            if abs(a.rect.minY - b.rect.minY) > 0.008 { return a.rect.minY < b.rect.minY }
            return a.rect.minX < b.rect.minX
        }
        var body = ""
        var boxes: [LineBox] = []
        var offset: UInt32 = 0
        for item in merged {
            if !boxes.isEmpty {
                body.append("\n")
                offset += 1
            }
            let len = UInt32(item.text.utf8.count)
            boxes.append(
                LineBox(
                    start: offset, length: len,
                    minX: item.rect.minX, minY: item.rect.minY,
                    maxX: item.rect.maxX, maxY: item.rect.maxY))
            body.append(item.text)
            offset += len
        }
        let source: TextSource = realHe.isEmpty ? .visionOCR : .paddleOCRHe
        return FrameText(source: source, body: body, lines: boxes)
    }

    private static func containsHebrew(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0590...0x05FF).contains($0.value) }
    }
}

public struct HUDResult: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case screen(frameID: Int64)
        case meeting(meetingID: Int64, chunkID: Int64?)
    }
    public let id: String
    public let kind: Kind
    public let appName: String
    public let bundleID: String
    public let title: String
    public let timeMS: Int64
    public let snippet: String
    /// UTF-16 ranges of `snippet` to emphasize.
    public let emphasis: [Range<Int>]
    public let badge: String
    public let durationMS: Int64?
    public let participantCount: Int

    public init(
        id: String, kind: Kind, appName: String, bundleID: String = "", title: String = "", timeMS: Int64,
        snippet: String = "", emphasis: [Range<Int>] = [], badge: String = "", durationMS: Int64? = nil,
        participantCount: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.timeMS = timeMS
        self.snippet = snippet
        self.emphasis = emphasis
        self.badge = badge
        self.durationMS = durationMS
        self.participantCount = participantCount
    }
}

public struct SearchRequest: Sendable, Equatable {
    public var query: String
    public var mode: SearchMode
    public var source: SourceFilter
    public var language: LanguageFilter
    public init(
        query: String, mode: SearchMode = .substring, source: SourceFilter = .all, language: LanguageFilter = .all
    ) {
        self.query = query
        self.mode = mode
        self.source = source
        self.language = language
    }
}

public struct SearchPage: Sendable {
    public var results: [HUDResult]
    public var nextCursor: String?
    public var deadlineReached: Bool
    public init(results: [HUDResult] = [], nextCursor: String? = nil, deadlineReached: Bool = false) {
        self.results = results
        self.nextCursor = nextCursor
        self.deadlineReached = deadlineReached
    }
}

public struct TimelineSegment: Sendable, Equatable {
    public let id: Int64
    public let startMS, endMS: Int64
    public let bundleID, appName: String
    public init(id: Int64, startMS: Int64, endMS: Int64, bundleID: String, appName: String) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.bundleID = bundleID
        self.appName = appName
    }
}

public struct TimelineGap: Sendable, Equatable {
    public let startMS: Int64
    /// Nil while the gap is still open.
    public let endMS: Int64?
    public let pipeline, reason: String
    public init(startMS: Int64, endMS: Int64?, pipeline: String = "all", reason: String) {
        self.startMS = startMS
        self.endMS = endMS
        self.pipeline = pipeline
        self.reason = reason
    }
}

public struct TimelineMeeting: Sendable, Equatable {
    public let id: Int64
    public let startMS: Int64
    public let endMS: Int64?
    public let title: String
    public init(id: Int64, startMS: Int64, endMS: Int64?, title: String) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.title = title
    }
}

public struct TimelineData: Sendable, Equatable {
    /// The loaded window. Rows outside it are not in memory.
    public var range: ClosedRange<Int64>
    /// First and last captured instant of the whole archive.
    public var bounds: ClosedRange<Int64>?
    public var segments: [TimelineSegment]
    public var gaps: [TimelineGap]
    public var meetings: [TimelineMeeting]
    public init(
        range: ClosedRange<Int64>, bounds: ClosedRange<Int64>? = nil, segments: [TimelineSegment] = [],
        gaps: [TimelineGap] = [], meetings: [TimelineMeeting] = []
    ) {
        self.range = range
        self.bounds = bounds
        self.segments = segments
        self.gaps = gaps
        self.meetings = meetings
    }

    public func gap(at timeMS: Int64, nowMS: Int64) -> TimelineGap? {
        gaps.first { $0.startMS <= timeMS && timeMS < ($0.endMS ?? nowMS) }
    }

    public func meeting(at timeMS: Int64, nowMS: Int64) -> TimelineMeeting? {
        meetings.first { $0.startMS <= timeMS && timeMS <= ($0.endMS ?? nowMS) }
    }
}

public struct AudioTrack: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let channel: String
    /// Nil once retention removed the file.
    public let file: URL?
    public let startMS, endMS: Int64
    public init(id: Int64, channel: String, file: URL?, startMS: Int64, endMS: Int64) {
        self.id = id
        self.channel = channel
        self.file = file
        self.startMS = startMS
        self.endMS = endMS
    }
}

/// One packed `word_timings_blob` record. Times are relative to the transcript chunk.
public struct WordTiming: Sendable, Equatable {
    public let utf8Start, utf8Length: Int
    public let startMS, endMS: Int64
    public init(utf8Start: Int, utf8Length: Int, startMS: Int64, endMS: Int64) {
        self.utf8Start = utf8Start
        self.utf8Length = utf8Length
        self.startMS = startMS
        self.endMS = endMS
    }
    public var utf8Range: Range<Int> { utf8Start..<(utf8Start + utf8Length) }
}

public struct TranscriptChunk: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let audioSegmentID: Int64?
    public let audioOffsetMS: Int64
    public let startMS, endMS: Int64
    public let channel, speaker, language, engine, text: String
    public let words: [WordTiming]

    public init(
        id: Int64, audioSegmentID: Int64?, audioOffsetMS: Int64 = 0, startMS: Int64, endMS: Int64,
        channel: String, speaker: String = "", language: String, engine: String = "", text: String,
        words: [WordTiming] = []
    ) {
        self.id = id
        self.audioSegmentID = audioSegmentID
        self.audioOffsetMS = audioOffsetMS
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.speaker = speaker
        self.language = language
        self.engine = engine
        self.text = text
        self.words = words
    }

    /// Hebrew and mixed Hebrew chunks lay out right to left. Unknown languages follow the first strong character.
    public var direction: TextDirection {
        switch language {
        case "he", "he-en": .rightToLeft
        case "en": .leftToRight
        default: TextDirection.paragraph(text)
        }
    }
    public var channelBadge: String {
        if channel == "mic" {
            return speaker.isEmpty || speaker == "me" ? "Me" : speaker
        }
        return speaker.isEmpty || speaker == "remote" ? "System" : speaker
    }
    public var languageBadge: String {
        ["he": "HE", "en": "EN", "he-en": "HE·EN"][language] ?? language.uppercased()
    }
    public var engineBadge: String {
        [
            "whisperkit_ivrit_turbo": "ivrit-ai turbo", "whisperkit_en_turbo": "whisper turbo",
            "speech_analyzer": "Apple Speech",
        ][engine] ?? engine
    }
}

public struct MeetingDetail: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let title: String
    public let startMS, endMS: Int64
    public let languageMode: MeetingLanguageMode
    public let sourceBundleID: String
    public let tracks: [AudioTrack]
    public let chunks: [TranscriptChunk]
    public let participants: [String]
    public let visualMoments: [MeetingVisualMoment]
    public let callWindowMoments: [MeetingVisualMoment]
    public let brief: MeetingBriefRecord?
    public init(
        id: Int64, title: String, startMS: Int64, endMS: Int64, languageMode: MeetingLanguageMode = .auto,
        sourceBundleID: String = "", tracks: [AudioTrack] = [], chunks: [TranscriptChunk] = [],
        participants: [String] = [], visualMoments: [MeetingVisualMoment] = [],
        callWindowMoments: [MeetingVisualMoment] = [], brief: MeetingBriefRecord? = nil
    ) {
        self.id = id
        self.title = title
        self.startMS = startMS
        self.endMS = endMS
        self.languageMode = languageMode
        self.sourceBundleID = sourceBundleID
        self.tracks = tracks
        self.chunks = chunks
        self.participants = participants
        self.visualMoments = visualMoments
        self.callWindowMoments = callWindowMoments
        self.brief = brief
    }

    /// Slide / screen-share transitions detected in the background call window stream.
    public var slideMoments: [MeetingVisualMoment] {
        let keyframes = callWindowMoments.filter(\.isSlideKeyframe)
        return keyframes.isEmpty ? callWindowMoments : keyframes
    }
}
