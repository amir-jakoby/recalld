import AVFAudio
import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import GRDB
import ImageIO
import RecalldCore
import RecalldMedia
import RecalldReplay

/// Turns replay events into an archive the HUD can browse with no capture and no permission.
/// Replay fixtures carry text but rarely pictures or sound, so the installer supplies them:
/// a frame without an image is drawn from its text, an audio chunk without a file gets a
/// synthesized one, and a transcript without word timings gets evenly spread ones. Frames go
/// through the same `HEVCChunkWriter` live capture uses, so the scrubber reads real chunks.
public enum HUDFixture {
    public static func isEmpty(_ store: DatabaseStore) async throws -> Bool {
        try await store.pool.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT NOT EXISTS(SELECT 1 FROM frames) AND NOT EXISTS(SELECT 1 FROM meetings)") ?? true
        }
    }

    public static func install(_ events: [CaptureEvent], into store: DatabaseStore) async throws {
        // Observations name frames by their position in the stream.
        var texts: [Int: [Observation]] = [:]
        for case .observation(let index, let value) in events { texts[index, default: []].append(value) }
        let writer = HEVCChunkWriter(store: store)
        let driver = ReplayDriver(store: store)
        var frames = 0
        var rest: [CaptureEvent] = []
        for (position, event) in events.enumerated() {
            switch event {
            case .frame(var frame, let heic):
                let screen = try FixtureScreen(frame: frame, heic: heic, observations: texts[frames] ?? [])
                frames += 1
                frame.still = nil
                do {
                    let written = try await writer.append(frame: frame, pixels: screen.pixels)
                    for observation in screen.observations { try driver.publish(frameID: written.id, observation) }
                } catch ArchiveError.denied {
                    // The app is on the exclusion list. Nothing of it is stored.
                }
            case .observation:
                break
            case .meeting:
                rest.append(event)
            case .audio(let chunk):
                // The transcript that follows says when the synthesized voice is audible.
                var spoken: Transcript?
                for case .transcript(let value) in events[(position + 1)...].prefix(1) { spoken = value }
                let duration = chunk.endMS - chunk.startMS
                let file = try store.paths.mediaFile(chunk.path, audio: true)
                if !FileManager.default.fileExists(atPath: file.path), duration > 0 {
                    let words = spoken.map { timings($0, durationMS: duration) } ?? []
                    try writeTone(
                        file, durationMS: duration, bursts: words.map { $0.startMS...$0.endMS },
                        pitch: chunk.channel == "mic" ? 196 : 294)
                }
                rest.append(event)
                if var spoken, spoken.wordTimings == nil {
                    spoken.wordTimings = MeetingPlaybackController.encodeWordTimings(
                        timings(spoken, durationMS: duration))
                    rest.append(.transcript(value: spoken))
                } else if let spoken {
                    rest.append(.transcript(value: spoken))
                }
            case .transcript:
                // Appended with its audio chunk above. One without audio cannot be stored.
                break
            }
        }
        try await writer.seal()
        try driver.ingest(rest)
    }

    private static func timings(_ transcript: Transcript, durationMS: Int64) -> [WordTiming] {
        if let blob = transcript.wordTimings {
            return MeetingPlaybackController.decodeWordTimings(blob, text: transcript.text)
        }
        return spread(transcript.text, durationMS: durationMS)
    }

    /// Word timings proportional to word length, for transcripts that have none.
    public static func spread(_ text: String, durationMS: Int64) -> [WordTiming] {
        var tokens: [Range<Int>] = []
        var start: Int?
        for (index, byte) in text.utf8.enumerated() {
            // Splitting on ASCII whitespace bytes never cuts a UTF-8 scalar.
            if byte == 32 || byte == 10 || byte == 9 {
                if let from = start { tokens.append(from..<index) }
                start = nil
            } else if start == nil {
                start = index
            }
        }
        if let from = start { tokens.append(from..<text.utf8.count) }
        let weight = tokens.reduce(0) { $0 + $1.count + 2 }
        guard weight > 0, durationMS > 0 else { return [] }
        var elapsed = 0
        return tokens.map { token in
            let from = durationMS * Int64(elapsed) / Int64(weight)
            elapsed += token.count + 2
            let slot = durationMS * Int64(elapsed) / Int64(weight) - from
            return WordTiming(
                utf8Start: token.lowerBound, utf8Length: token.count, startMS: from, endMS: from + slot * 85 / 100)
        }
    }

    /// A soft tone while a word is spoken and silence between. It carries no content, only
    /// rhythm, which is enough to hear that audio, transcript and frames move together.
    static func writeTone(_ url: URL, durationMS: Int64, bursts: [ClosedRange<Int64>], pitch: Double) throws {
        let rate = 16_000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let total = Int(Double(durationMS) / 1000 * rate)
        let block = 16_000
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(block)),
            let samples = buffer.floatChannelData?[0]
        else { throw ArchiveError.invalid }
        var next = 0
        for start in stride(from: 0, to: total, by: block) {
            let count = min(block, total - start)
            for i in 0..<count {
                let ms = Double(start + i) / rate * 1000
                while next < bursts.count, Double(bursts[next].upperBound) < ms { next += 1 }
                var gain = 0.0
                if next < bursts.count, ms >= Double(bursts[next].lowerBound) {
                    // A 12 ms ramp at each edge removes clicks.
                    gain = min(1, min(ms - Double(bursts[next].lowerBound), Double(bursts[next].upperBound) - ms) / 12)
                }
                samples[i] = Float(0.16 * gain * sin(2 * Double.pi * pitch * Double(start + i) / rate))
            }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
        }
        file.close()
    }
}

/// One synthetic screenshot and the text observations that describe it.
struct FixtureScreen {
    let pixels: CVReadOnlyPixelBuffer
    /// The given observations. When none of them had line boxes, the OCR one is replaced by,
    /// or joined with, the layout this picture was drawn with.
    let observations: [Observation]

    init(frame: Frame, heic: Data?, observations given: [Observation]) throws {
        let width = frame.display.width
        let height = frame.display.height
        guard width > 0, height > 0 else { throw ArchiveError.invalid }
        var published = given
        if let heic, let source = CGImageSourceCreateWithData(heic as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        {
            // A fixture that brings its own picture keeps its own geometry.
            pixels = try Self.canvas(width: width, height: height) { context in
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        } else if let boxed = [TextSource.paddleOCRHe, .visionOCR].lazy.compactMap({ source in
            given.first { $0.source == source && !$0.lines.isEmpty }
        }).first {
            pixels = try Self.canvas(width: width, height: height) { context in
                _ = Self.draw(frame, text: boxed.text, boxes: boxed.lines, in: context)
            }
        } else {
            // Play the OCR engine for a picture drawn here: its line boxes are exact.
            let unboxed = given.first { $0.source != .axLite }
            let text = unboxed?.text ?? given.first?.text ?? ""
            var lines: [LineBox] = []
            pixels = try Self.canvas(width: width, height: height) { context in
                lines = Self.draw(frame, text: text, boxes: [], in: context)
            }
            if !lines.isEmpty {
                let hebrew = TextDirection.line(text) != .leftToRight
                let recognized = Observation(
                    unboxed?.source ?? (hebrew ? .paddleOCRHe : .visionOCR), text, lines: lines)
                published.removeAll { $0.source == recognized.source }
                published.append(recognized)
            }
        }
        observations = published
    }

    private static func canvas(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CVReadOnlyPixelBuffer {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: width, height: height), bytesPerRowAlignment: 64)
        attributes.backing = .memory
        var pixels = try CVMutablePixelBuffer(attributes)
        try pixels.accessUnsafeMutableRawPlaneBytes { planes in
            for plane in planes {
                // BGRA with opaque alpha, drawn straight into the buffer the encoder reads.
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                    let context = CGContext(
                        data: plane.bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: plane.properties.bytesPerRow, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                            | CGBitmapInfo.byteOrder32Little.rawValue)
                else { throw ArchiveError.invalid }
                draw(context)
                return
            }
            throw ArchiveError.invalid
        }
        return CVReadOnlyPixelBuffer(pixels)
    }

    private static func color(_ red: Double, _ green: Double, _ blue: Double) -> CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    private static func line(_ text: String, _ font: CTFont, _ color: CGColor) -> (
        CTLine, width: Double, ascent: Double, descent: Double
    ) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        return (line, width, ascent, descent)
    }

    /// Draws a plain window: title bar, optional address field, then the text. With `boxes`
    /// each line is fitted into its box. Without, lines flow from the top and their exact
    /// boxes are returned. Hebrew lines hang from the right margin, as in a real window.
    fileprivate static func draw(_ frame: Frame, text: String, boxes: [LineBox], in context: CGContext) -> [LineBox] {
        let width = Double(frame.display.width)
        let height = Double(frame.display.height)
        let scale = max(1, frame.display.scale)
        let name = (frame.bundle + " " + frame.app).lowercased()
        let mono = ["terminal", "ghostty", "iterm", "code", "xcode"].contains { name.contains($0) }
        let dark = mono || ["zoom", "meet"].contains { name.contains($0) }
        let ink = dark ? color(0.86, 0.88, 0.90) : color(0.13, 0.14, 0.16)
        let faint = dark ? color(0.52, 0.55, 0.60) : color(0.48, 0.50, 0.54)
        let ui = { (size: Double) in
            CTFontCreateUIFontForLanguage(.system, size * scale, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size * scale, nil)
        }
        let body = mono ? CTFontCreateWithName("Menlo-Regular" as CFString, 13 * scale, nil) : ui(14)

        func place(_ item: (CTLine, width: Double, ascent: Double, descent: Double), x: Double, top: Double) {
            context.textPosition = CGPoint(x: x, y: height - top - item.ascent)
            CTLineDraw(item.0, context)
        }
        func fill(_ color: CGColor, x: Double, top: Double, width: Double, height span: Double, radius: Double = 0) {
            context.setFillColor(color)
            let rect = CGRect(x: x, y: height - top - span, width: width, height: span)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }

        fill(dark ? color(0.09, 0.10, 0.12) : color(0.99, 0.99, 0.98), x: 0, top: 0, width: width, height: height)
        let bar = 30 * scale
        fill(dark ? color(0.15, 0.16, 0.19) : color(0.92, 0.92, 0.93), x: 0, top: 0, width: width, height: bar)
        for (index, light) in [color(0.99, 0.37, 0.34), color(0.99, 0.74, 0.18), color(0.16, 0.79, 0.25)].enumerated() {
            fill(
                light, x: (14 + 20 * Double(index)) * scale, top: 9 * scale, width: 12 * scale, height: 12 * scale,
                radius: 6 * scale)
        }
        let title = line(frame.title.isEmpty ? frame.app : frame.title, ui(13), faint)
        place(title, x: (width - title.width) / 2, top: (bar - title.ascent - title.descent) / 2)
        var top = bar
        if !frame.url.isEmpty {
            fill(
                dark ? color(0.13, 0.14, 0.17) : color(0.95, 0.95, 0.96), x: 80 * scale, top: bar + 6 * scale,
                width: max(0, width - 160 * scale), height: 24 * scale, radius: 12 * scale)
            let address = line(frame.url, ui(12), faint)
            place(address, x: 94 * scale, top: bar + 6 * scale + (24 * scale - address.ascent - address.descent) / 2)
            top = bar + 36 * scale
        }

        func tint(_ text: String) -> CGColor {
            let trimmed = text.drop(while: \.isWhitespace)
            if trimmed.hasPrefix("error") { return color(0.98, 0.42, 0.40) }
            if trimmed.hasPrefix("warning") || trimmed.hasPrefix("help") { return color(0.93, 0.74, 0.32) }
            if trimmed.hasPrefix("$ ") || trimmed.hasPrefix("✓") { return color(0.40, 0.80, 0.52) }
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") { return faint }
            return ink
        }

        if !boxes.isEmpty {
            for box in boxes {
                guard let string = text.utf8Slice(Int(box.start)..<(Int(box.start) + Int(box.length))),
                    !string.allSatisfy(\.isWhitespace)
                else { continue }
                let rect = FrameGeometry.rect(
                    for: box, in: CGRect(x: 0, y: 0, width: width, height: height), flipped: true)
                var size = max(8, rect.height * 0.72)
                var item = line(string, CTFontCreateCopyWithAttributes(body, size, nil, nil), tint(string))
                if item.width > rect.width, item.width > 0 {
                    size *= rect.width / item.width
                    item = line(string, CTFontCreateCopyWithAttributes(body, size, nil, nil), tint(string))
                }
                let rtl = TextDirection.paragraph(string) == .rightToLeft
                place(
                    item, x: rtl ? rect.maxX - item.width : rect.minX,
                    top: rect.minY + (rect.height - item.ascent - item.descent) / 2)
            }
            return boxes
        }

        let margin = 22 * scale
        let pitch = (CTFontGetSize(body) * 1.5).rounded()
        var y = top + 14 * scale
        var offset = 0
        var laid: [LineBox] = []
        for piece in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let count = piece.utf8.count
            defer {
                offset += count + 1
                y += pitch
            }
            guard y + pitch < height - margin / 2 else { break }
            guard !piece.allSatisfy(\.isWhitespace) else { continue }
            let string = String(piece)
            let item = line(string, body, tint(string))
            let x = TextDirection.paragraph(string) == .rightToLeft ? width - margin - item.width : margin
            place(item, x: x, top: y)
            laid.append(
                LineBox(
                    start: UInt32(offset), length: UInt32(count), minX: x / width, minY: y / height,
                    maxX: (x + item.width) / width, maxY: (y + item.ascent + item.descent) / height))
        }
        return laid
    }
}

// MARK: Demo

extension HUDFixture {
    private struct Scene {
        var app, bundle, title: String
        var url = ""
        /// Seconds before now at which the scene starts.
        var ago: Int64
        var step: Int64 = 2
        /// Lines revealed one frame at a time, like output arriving in a window.
        var lines: [String]
        var first = 1
    }

    private struct Utterance {
        var from, to: Int64
        var channel, language, text: String
    }

    private static let display = Display(uuid: "fixture-display", width: 1600, height: 1000, scale: 2)
    private static let meetingAgo: Int64 = 3600
    private static let meetingMS: Int64 = 66_000

    private static let scenes: [Scene] = [
        Scene(
            app: "Terminal", bundle: "com.apple.Terminal", title: "recalld — cargo build", ago: 9600,
            lines: [
                "$ cargo build --release", "   Compiling recalld-core v0.3.0", "   Compiling recalld-media v0.3.0",
                "error[E0382]: borrow of moved value: `claim`", "  --> src/token_claim.rs:42:18", "   |",
                "40 |     let claim = TokenClaim::parse(raw)?;",
                "   |         ----- move occurs because `claim` has type `TokenClaim`",
                "41 |     verify(claim);", "   |            ----- value moved here",
                "42 |     audit.record(&claim);", "   |                  ^^^^^^ value borrowed here after move",
                "   |", "help: consider borrowing instead", "   |", "41 |     verify(&claim);",
                "   |            +", "error: could not compile `recalld-core` due to 1 previous error", "$ ",
            ]),
        Scene(
            app: "Code", bundle: "com.microsoft.VSCode", title: "token_claim.rs — recalld", ago: 9540,
            lines: [
                "// src/token_claim.rs", "pub fn accept(raw: &str, audit: &mut Audit) -> Result<(), ClaimError> {",
                "    let claim = TokenClaim::parse(raw)?;",
                "    // verify borrows, so the audit below can still read it",
                "    verify(&claim)?;", "    audit.record(&claim);", "    Ok(())", "}", "",
                "#[test]", "fn accepts_a_valid_claim() {",
                "    assert!(accept(SAMPLE, &mut Audit::default()).is_ok());", "}",
            ], first: 3),
        Scene(
            app: "Terminal", bundle: "com.apple.Terminal", title: "recalld — cargo build", ago: 9500,
            lines: [
                "$ cargo build --release", "   Compiling recalld-core v0.3.0", "   Compiling recalld-media v0.3.0",
                "    Finished release [optimized] target(s) in 41.2s", "$ cargo test", "running 128 tests",
                "test token_claim::accepts_a_valid_claim ... ok", "test result: ok. 128 passed; 0 failed", "$ ",
            ]),
        Scene(
            app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "#release", ago: 6300, step: 4,
            lines: [
                "#release", "", "Dana  10:02", "האם ה-deploy מוכן? 🚀", "", "Omer  10:03", "כמעט. מחכים ל-build האחרון",
                "", "Dana  10:03", "שלום לכולם, מתחילים ב-11:00", "", "Alex  10:04",
                "Staging looks green. The token_claim fix is merged.", "", "Omer  10:05",
                "מעולה, מעדכנים את ה-deploy אחרי הפגישה",
            ], first: 4),
        Scene(
            app: "Safari", bundle: "com.apple.Safari", title: "Deploy checklist",
            url: "https://docs.example.test/deploy/checklist",
            ago: 6200, step: 3,
            lines: [
                "Deploy checklist", "", "1. Build is green on main", "2. Smoke checks pass on staging",
                "3. podIP ranges match the rollout plan", "4. Rollback command is tested",
                "5. Announce in #release before and after", "", "Owner: release sync, daily at 11:00",
            ], first: 3),
        Scene(
            app: "zoom.us", bundle: "us.zoom.xos", title: "Release sync", ago: meetingAgo, step: 3,
            lines: [
                "Release sync", "", "Dana (host)        Omer        Alex", "", "Shared screen: Deploy checklist", "",
                "✓ Build is green on main", "✓ token_claim fix merged", "✓ Smoke checks pass on staging",
                "✓ podIP ranges match the rollout plan", "✓ Rollback command is tested", "",
                "Next: update customers this afternoon", "", "Recording in progress", "Captions: Hebrew and English",
                "", "Chat", "Dana: סיכום יישלח אחרי הפגישה", "Alex: thanks all", "", "Meeting ends at 11:15",
            ], first: 1),
        Scene(
            app: "Terminal", bundle: "com.apple.Terminal", title: "recalld — smoke", ago: 900,
            lines: [
                "$ ./scripts/smoke.sh", "שלום עולם", "בדיקה token_claim 🚀", "smoke: 14 checks passed",
                "$ kubectl get pods -o wide", "NAME            READY   STATUS    podIP",
                "api-7d9f        1/1     Running   10.42.0.17", "worker-5c2b     1/1     Running   10.42.0.23", "$ ",
            ]),
        Scene(
            app: "Code", bundle: "com.microsoft.VSCode", title: "release-notes.md — recalld", ago: 120, step: 6,
            lines: [
                "# Release notes", "", "- Fixed error[E0382] in token_claim by borrowing the claim",
                "- Smoke checks pass on staging", "- ה-deploy יוצא היום אחר הצהריים", "",
                "Thanks to everyone who joined the release sync.",
            ], first: 2),
    ]

    private static let utterances: [Utterance] = [
        Utterance(
            from: 500, to: 6000, channel: "system", language: "en",
            text: "Good morning everyone, let's start the release sync."),
        Utterance(from: 6500, to: 10_500, channel: "mic", language: "he", text: "שלום לכולם, אני מוכן להתחיל"),
        Utterance(
            from: 11_000, to: 18_000, channel: "system", language: "en",
            text: "First item, the compiler error in token claim. Is the fix merged?"),
        Utterance(
            from: 18_500, to: 25_000, channel: "mic", language: "he-en", text: "כן, ה-fix נכנס אתמול וה-build ירוק"),
        Utterance(
            from: 25_500, to: 33_000, channel: "system", language: "he-en",
            text: "מעולה. מה הסטטוס של ה-deploy ל-staging?"),
        Utterance(
            from: 33_500, to: 41_000, channel: "mic", language: "en",
            text: "Staging is green. All smoke checks passed this morning."),
        Utterance(
            from: 41_500, to: 49_000, channel: "system", language: "he",
            text: "יופי, אז מעדכנים את הלקוחות אחרי הצהריים"),
        Utterance(
            from: 49_500, to: 57_000, channel: "mic", language: "he-en",
            text: "סגור. אני מעדכן את ה-checklist ושולח סיכום"),
        Utterance(
            from: 57_500, to: 64_000, channel: "system", language: "en",
            text: "Great, thanks everyone. Talk to you tomorrow."),
    ]

    /// A generated bilingual working morning that ends shortly before `nowMS`: a compiler
    /// error and its fix, a Hebrish chat, a web page, a meeting with two audio lanes and a
    /// word-timed transcript, and one stretch with capture paused. All of it is invented.
    public static func installDemo(into store: DatabaseStore, nowMS: Int64, includeCallWindow: Bool = true) async throws
    {
        let base = nowMS - (scenes.map(\.ago).max() ?? 0) * 1000
        var events: [CaptureEvent] = []
        var count = 0
        for scene in scenes {
            // What fits below the title bar. Older lines scroll away, as in a terminal.
            let window = scene.url.isEmpty ? 22 : 20
            for (step, shown) in (scene.first...scene.lines.count).enumerated() {
                let time = nowMS - scene.ago * 1000 + Int64(step) * scene.step * 1000
                let text = scene.lines[max(0, shown - window)..<shown].joined(separator: "\n")
                events.append(
                    .frame(
                        frame: Frame(
                            timeMS: time, monotonicNS: (time - base) * 1_000_000, display: display,
                            bundle: scene.bundle, app: scene.app, title: scene.title, url: scene.url)))
                events.append(.observation(frame: count, value: Observation(.axLite, text)))
                count += 1
            }
        }
        try await install(events, into: store)

        let start = nowMS - meetingAgo * 1000
        // Give the offline demo a genuine second source for the export chooser.
        // Its call content is generated separately from the synthetic desktop.
        if includeCallWindow {
            let windows = HEVCChunkWriter(store: store)
            let call = Display(uuid: "call_window-42", width: 1280, height: 720, scale: 2)
            for elapsed in stride(from: Int64(0), to: meetingMS, by: 6000) {
                let frame = Frame(
                    timeMS: start + elapsed, monotonicNS: (start + elapsed - base) * 1_000_000, display: call,
                    bundle: "us.zoom.xos", app: "zoom.us", title: "Release sync", window: 42)
                let lines = utterances.filter { $0.from <= elapsed }.suffix(3).map {
                    ($0.channel == "mic" ? "Me" : "Remote") + "\n" + $0.text
                }
                let text =
                    (["Release sync     ·     \(TimeRangeFilter.formatDuration(elapsed))", "Live captions"] + lines)
                    .joined(separator: "\n\n")
                let canvas = try StillStore.canvas(width: call.width, height: call.height)
                _ = FixtureScreen.draw(frame, text: text, boxes: [], in: canvas)
                guard let image = canvas.makeImage() else { throw ArchiveError.unavailable }
                _ = try await windows.appendBackgroundStill(frame: frame, image: image)
            }
        }
        // Mic and system audio are separate files that overlap in time, as live capture writes them.
        let tracks = [("mic", start, "fixture-mic.m4a", 196.0), ("system", start + 300, "fixture-system.m4a", 294.0)]
        var words: [Int: [WordTiming]] = [:]
        for (index, utterance) in utterances.enumerated() {
            words[index] = spread(utterance.text, durationMS: utterance.to - utterance.from)
        }
        var sizes: [String: Int] = [:]
        for track in tracks {
            let bursts = utterances.enumerated().filter { $0.element.channel == track.0 }.flatMap { index, utterance in
                (words[index] ?? []).map { word in
                    let origin = start + utterance.from - track.1
                    return (origin + word.startMS)...(origin + word.endMS)
                }
            }
            let file = try store.paths.mediaFile(track.2, audio: true)
            try writeTone(file, durationMS: start + meetingMS - track.1, bursts: bursts, pitch: track.3)
            sizes[track.0] = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        let spoken = utterances
        try await store.pool.write { [sizes, words] db in
            try db.execute(
                sql:
                    "INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason) VALUES(?,?,'all','user_paused')",
                arguments: [nowMS - 8_400_000, nowMS - 6_600_000])
            try db.execute(
                sql: "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,?,?)",
                arguments: [start, start + meetingMS, "Release sync", "us.zoom.xos"])
            let meeting = db.lastInsertedRowID
            var segments: [String: (id: Int64, start: Int64)] = [:]
            for track in tracks {
                try db.execute(
                    sql: """
                        INSERT INTO audio_segments(meeting_id,channel,file_rel_path,status,sample_rate_hz,
                          started_at_ms,ended_at_ms,monotonic_start_ns,byte_size,asr_status)
                        VALUES(?,?,?,'finalized',16000,?,?,?,?,'done')
                        """,
                    arguments: [
                        meeting, track.0, track.2, track.1, start + meetingMS, (track.1 - base) * 1_000_000,
                        sizes[track.0] ?? 0,
                    ])
                segments[track.0] = (db.lastInsertedRowID, track.1)
            }
            for (index, utterance) in spoken.enumerated() {
                guard let segment = segments[utterance.channel] else { continue }
                let begin = start + utterance.from
                try db.execute(
                    sql: """
                        INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,
                          ended_at_ms,published_seq,channel,speaker_label,language,engine,text,word_timings_blob)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                    arguments: [
                        meeting, segment.id, begin - segment.start, begin, start + utterance.to,
                        try ArchiveIngest.nextSequence(db), utterance.channel,
                        utterance.channel == "mic" ? "me" : "remote", utterance.language,
                        utterance.language == "en" ? "whisperkit_en_turbo" : "whisperkit_ivrit_turbo", utterance.text,
                        MeetingPlaybackController.encodeWordTimings(words[index] ?? []),
                    ])
            }
        }
    }
}
