import AppKit
import RecalldMedia
import SwiftUI

extension NSAttributedString.Key {
    /// Marks a clickable remote speaker name in the transcript stream.
    static let renameableSpeaker = NSAttributedString.Key("RecalldRenameableSpeaker")
}

/// The whole transcript as one attributed string, plus the map from a character back to the
/// utterance and word it belongs to. Hebrew and Hebrish utterances are right-to-left
/// paragraphs with mirrored right-aligned headers; English utterances are left-to-right.
///
/// Zero nested card boxes: each turn is defined by clean typography and a 1.5px hairline
/// vertical indicator along its reading edge (left for English, right for Hebrew).
@MainActor
public struct TranscriptLayout {
    public let text: NSAttributedString
    /// UTF-16 range of each utterance's spoken text inside `text`.
    public let ranges: [NSRange]
    /// UTF-16 range of each utterance with its header line.
    public let cards: [NSRange]
    /// UTF-16 range of each utterance's speaker label inside `text`.
    public let speakerPills: [NSRange]
    static let sideInset: CGFloat = 24
    static let turnGap: CGFloat = 18
    private let chunks: [TranscriptChunk]
    private let meetingStartMS: Int64

    /// `width` is the text width.
    public init(_ chunks: [TranscriptChunk], meetingStartMS: Int64? = nil, width: CGFloat = 340) {
        self.chunks = chunks
        self.meetingStartMS = meetingStartMS ?? chunks.first?.startMS ?? 0
        let out = NSMutableAttributedString()
        var ranges: [NSRange] = []
        var cards: [NSRange] = []
        var speakerPills: [NSRange] = []

        for (idx, chunk) in chunks.enumerated() {
            let rtl = chunk.direction == .rightToLeft
            let head = NSMutableParagraphStyle()
            // Keep baseWritingDirection LTR for the header so we control exact visual placement:
            // LTR turns:  "Speaker 3   3:45" (flush left beside left hairline)
            // RTL turns:  "4:08   Alex Rivera" (flush right beside right hairline)
            head.baseWritingDirection = .leftToRight
            head.alignment = rtl ? .right : .left
            head.paragraphSpacingBefore = idx == 0 ? 4 : Self.turnGap
            head.paragraphSpacing = 5
            head.firstLineHeadIndent = Self.sideInset
            head.headIndent = Self.sideInset
            head.tailIndent = -Self.sideInset
            head.lineBreakMode = .byTruncatingTail

            let body = NSMutableParagraphStyle()
            body.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
            body.alignment = rtl ? .right : .left
            body.lineSpacing = 3
            body.firstLineHeadIndent = Self.sideInset
            body.headIndent = Self.sideInset
            body.tailIndent = -Self.sideInset

            let speakerLabel = chunk.channelBadge
            let elapsedMS = max(0, chunk.startMS - self.meetingStartMS)
            let timeText = meetingStartMS != nil ? HUDTheme.duration(elapsedMS) : HUDTheme.time(chunk.startMS)

            let isRemote = chunk.channel == "system"
            let isUnnamedRemote =
                isRemote
                && (speakerLabel.hasPrefix("Speaker ") || speakerLabel == "System" || speakerLabel == "remote")
            var speakerAttrs: [NSAttributedString.Key: Any] = [
                .font: HUDTheme.font(11.5, .medium),
                .foregroundColor: chunk.channel == "mic" ? HUDTheme.primaryText : HUDTheme.secondaryText,
                .paragraphStyle: head,
            ]
            if isRemote {
                speakerAttrs[.renameableSpeaker] = isUnnamedRemote
            }
            let timeAttrs: [NSAttributedString.Key: Any] = [
                .font: HUDTheme.digits(10.5, .regular),
                .foregroundColor: HUDTheme.tertiaryText,
                .paragraphStyle: head,
            ]

            let top = out.length
            let speakerRange: NSRange
            if rtl {
                out.append(NSAttributedString(string: timeText + "   ", attributes: timeAttrs))
                let sLoc = out.length
                out.append(NSAttributedString(string: HUDTheme.isolate(speakerLabel), attributes: speakerAttrs))
                speakerRange = NSRange(location: sLoc, length: out.length - sLoc)
                out.append(NSAttributedString(string: "\n", attributes: timeAttrs))
            } else {
                let sLoc = out.length
                out.append(NSAttributedString(string: HUDTheme.isolate(speakerLabel), attributes: speakerAttrs))
                speakerRange = NSRange(location: sLoc, length: out.length - sLoc)
                out.append(NSAttributedString(string: "   " + timeText + "\n", attributes: timeAttrs))
            }
            speakerPills.append(speakerRange)

            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: HUDTheme.font(13.5, .regular),
                .foregroundColor: HUDTheme.primaryText,
                .paragraphStyle: body,
            ]
            let start = out.length
            out.append(NSAttributedString(string: chunk.text, attributes: bodyAttrs))
            ranges.append(NSRange(location: start, length: out.length - start))
            cards.append(NSRange(location: top, length: out.length - top))
            out.append(NSAttributedString(string: "\n", attributes: bodyAttrs))
        }
        text = out
        self.ranges = ranges
        self.cards = cards
        self.speakerPills = speakerPills
    }

    func isRightToLeft(_ chunk: Int) -> Bool { chunks[chunk].direction == .rightToLeft }

    func isMic(_ chunk: Int) -> Bool { chunks[chunk].channel == "mic" }

    /// Returns the renameable remote speaker label for `chunk`, or nil for the user's own mic track.
    public func remoteSpeakerLabel(at chunk: Int) -> String? {
        guard chunks.indices.contains(chunk), chunks[chunk].channel == "system" else { return nil }
        let label = chunks[chunk].speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? chunks[chunk].channelBadge : label
    }

    /// The utterance under a character, and the word when the utterance has timings. A
    /// character between two words belongs to the word before it.
    public func hit(utf16 index: Int) -> (chunk: Int, word: Int?)? {
        guard let chunk = ranges.firstIndex(where: { NSLocationInRange(index, $0) }) else { return nil }
        let text = chunks[chunk].text
        let offset = index - ranges[chunk].location
        guard let utf8 = text.utf8Offset(forUTF16: offset) ?? text.utf8Offset(forUTF16: offset - 1) else {
            return (chunk, nil)
        }
        let words = chunks[chunk].words
        return (chunk, words.firstIndex { $0.utf8Range.contains(utf8) } ?? words.lastIndex { $0.utf8Start <= utf8 })
    }

    public func range(of ref: WordRef) -> NSRange? {
        guard chunks.indices.contains(ref.chunk), chunks[ref.chunk].words.indices.contains(ref.word),
            let local = chunks[ref.chunk].text.utf16Range(forUTF8: chunks[ref.chunk].words[ref.word].utf8Range)
        else { return nil }
        // Speech engines hand out words with the space around them.
        let word = (chunks[ref.chunk].text as NSString).substring(with: local)
        let lead = word.prefix { $0.isWhitespace }.utf16.count
        let length = word.trimmingCharacters(in: .whitespaces).utf16.count
        return NSRange(location: ranges[ref.chunk].location + local.location + lead, length: length)
    }
}

/// Never first responder: typing keeps going to the search field while a meeting is open.
private final class TranscriptTextView: NSTextView {
    /// The character under a click, and whether the click landed on its glyph.
    var onClick: ((Int, Bool) -> Void)?
    /// Fired when the user clicks a remote speaker label: `(currentLabel, rectInView)`.
    var onSpeakerClick: ((String, CGRect) -> Void)?
    var transcript = TranscriptLayout([]) {
        didSet {
            hoveredSpeakerChunk = nil
            needsDisplay = true
        }
    }
    /// The utterance being heard or selected, and the word at the playback position.
    var active: Int? { didSet { if active != oldValue { needsDisplay = true } } }
    var word: NSRange? { didSet { if word != oldValue { needsDisplay = true } } }
    private var hoveredSpeakerChunk: Int? { didSet { if hoveredSpeakerChunk != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func speakerRect(for chunk: Int) -> CGRect? {
        guard transcript.speakerPills.indices.contains(chunk), let rect = box(transcript.speakerPills[chunk]) else {
            return nil
        }
        return rect.insetBy(dx: -4, dy: -2)
    }

    private func speakerHit(at point: CGPoint) -> (chunk: Int, label: String, rect: CGRect)? {
        for index in visibleCards(in: CGRect(x: 0, y: point.y - 28, width: max(1, bounds.width), height: 56)) {
            guard let label = transcript.remoteSpeakerLabel(at: index),
                let rect = speakerRect(for: index),
                rect.insetBy(dx: -3, dy: -3).contains(point)
            else { continue }
            return (index, label, rect)
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let hit = speakerHit(at: point) {
            hoveredSpeakerChunk = hit.chunk
            NSCursor.pointingHand.set()
            toolTip = "Click to rename \(hit.label)"
        } else if hoveredSpeakerChunk != nil {
            hoveredSpeakerChunk = nil
            NSCursor.arrow.set()
            toolTip = nil
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredSpeakerChunk != nil {
            hoveredSpeakerChunk = nil
            NSCursor.arrow.set()
            toolTip = nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let hit = speakerHit(at: point) {
            onSpeakerClick?(hit.label, hit.rect)
            return
        }
        let origin = textContainerOrigin
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        let line = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        guard local.y >= line.minY, local.y <= line.maxY else { return }
        let box = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        onClick?(layoutManager.characterIndexForGlyph(at: glyph), box.insetBy(dx: -2, dy: -2).contains(local))
    }

    /// Where characters are drawn, in view coordinates.
    private func box(_ range: NSRange) -> CGRect? {
        guard let layoutManager, let textContainer else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        return layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// The vertical bounds of an utterance (header + body) for drawing its hairline bar & active wash.
    func card(_ index: Int) -> CGRect? {
        guard transcript.cards.indices.contains(index),
            let text = box(transcript.ranges[index]), let layoutManager
        else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: transcript.cards[index].location)
        let head = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            .offsetBy(dx: 0, dy: textContainerOrigin.y)
        let top = min(head.minY, text.minY - 18) - 4
        return CGRect(x: 6, y: top, width: max(0, bounds.width - 12), height: text.maxY + 6 - top)
    }

    /// Only the utterances that touch `rect`, so a long meeting draws as fast as a short one.
    private func visibleCards(in rect: CGRect) -> Range<Int> {
        guard let layoutManager, let textContainer, !transcript.cards.isEmpty else { return 0..<0 }
        let glyphs = layoutManager.glyphRange(
            forBoundingRect: rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y).insetBy(
                dx: 0, dy: -40),
            in: textContainer)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        func first(where passed: (NSRange) -> Bool) -> Int {
            var low = 0
            var high = transcript.cards.count
            while low < high {
                let middle = (low + high) / 2
                if passed(transcript.cards[middle]) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        let lower = first { NSMaxRange($0) >= characters.location }
        return lower..<max(lower, first { $0.location > NSMaxRange(characters) })
    }

    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext {
            for index in visibleCards(in: dirtyRect) { drawTurn(index, in: context) }
        }
        super.draw(dirtyRect)
    }

    /// Serene turn styling: NO card boxes — only a quiet hairline vertical bar along the
    /// reading edge (left for LTR, right for RTL), subtle wash for the active turn, dotted cue on
    /// renameable remote speakers, and clean blue word highlight.
    private func drawTurn(_ index: Int, in context: CGContext) {
        guard let turn = card(index), let textStorage else { return }
        let isActive = index == active
        let rtl = transcript.isRightToLeft(index)

        if isActive {
            context.addPath(HUDTheme.squircle(turn, 7))
            context.setFillColor(HUDTheme.accentWash.withAlphaComponent(0.08).cgColor)
            context.fillPath()
        }

        // Hairline vertical speaker indicator on the reading edge of the header line.
        if let spRect = speakerRect(for: index) {
            let barX = rtl ? bounds.width - 15.5 : 14
            let barColor: NSColor =
                isActive ? HUDTheme.accent : (transcript.isMic(index) ? HUDTheme.secondaryText : HUDTheme.tertiaryText)
            let barRect = CGRect(
                x: barX, y: spRect.minY + 3, width: isActive ? 2 : 1.5, height: max(10, spRect.height - 6))
            context.addPath(HUDTheme.squircle(barRect, 0.75))
            context.setFillColor(barColor.withAlphaComponent(isActive ? 1 : 0.72).cgColor)
            context.fillPath()

            // Subtle rename affordance for remote speakers: hover highlight or faint dotted underline for unnamed.
            let isUnnamed =
                (textStorage.attribute(
                    .renameableSpeaker, at: transcript.speakerPills[index].location, effectiveRange: nil)
                    as? Bool) == true
            if index == hoveredSpeakerChunk {
                context.addPath(HUDTheme.squircle(spRect, 4))
                context.setFillColor(HUDTheme.rowHover.cgColor)
                context.fillPath()
            } else if isUnnamed {
                context.saveGState()
                context.setStrokeColor(HUDTheme.tertiaryText.withAlphaComponent(0.55).cgColor)
                context.setLineWidth(1)
                context.setLineDash(phase: 0, lengths: [2, 2])
                context.move(to: CGPoint(x: spRect.minX + 4, y: spRect.maxY - 1.5))
                context.addLine(to: CGPoint(x: spRect.maxX - 4, y: spRect.maxY - 1.5))
                context.strokePath()
                context.restoreGState()
            }
        }

        if let word, NSLocationInRange(word.location, transcript.ranges[index]), let text = box(word) {
            context.addPath(HUDTheme.squircle(text.insetBy(dx: -2, dy: -0.5), 4))
            context.setFillColor(HUDTheme.accent.withAlphaComponent(0.24).cgColor)
            context.fillPath()
        }
    }
}

/// Dual-axis monochrome waveform: `Me` grows UP from the center axis in bright neutral,
/// `System` grows DOWN in softer neutral, with a crisp blue playhead needle.
final class TrackLanesView: NSView {
    static let height: CGFloat = 34
    var onSeek: ((Int64) -> Void)?
    var meeting: MeetingDetail? {
        didSet {
            envelopes.removeAll()
            needsDisplay = true
        }
    }
    var positionMS: Int64 = 0 { didSet { if positionMS != oldValue { needsDisplay = true } } }
    private let gutter: CGFloat = 46
    private let pitch: CGFloat = 3.0
    private var envelopes: [String: [Float]] = [:]

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        envelopes.removeAll()
    }

    private var span: CGFloat { max(0, bounds.width - gutter - 6) }

    private func x(_ time: Int64, _ meeting: MeetingDetail) -> CGFloat {
        let length = Double(max(1, meeting.endMS - meeting.startMS))
        return gutter + span * min(1, max(0, Double(time - meeting.startMS) / length))
    }

    private func envelope(_ channel: String, _ meeting: MeetingDetail) -> [Float] {
        if let known = envelopes[channel] { return known }
        let levels = SpeechEnvelope.levels(
            meeting.chunks, channel: channel, startMS: meeting.startMS, endMS: meeting.endMS,
            count: Int(span / pitch))
        envelopes[channel] = levels
        return levels
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let meeting, let context = NSGraphicsContext.current?.cgContext, span > 0 else { return }
        let midY = (bounds.height / 2).rounded()

        // Left channel labels (Me above axis, System below axis)
        let meLabel = NSAttributedString(
            string: "Me", attributes: [.font: HUDTheme.font(9.5, .medium), .foregroundColor: HUDTheme.secondaryText])
        let sysLabel = NSAttributedString(
            string: "System",
            attributes: [.font: HUDTheme.font(9.5, .regular), .foregroundColor: HUDTheme.tertiaryText])
        meLabel.draw(at: CGPoint(x: max(0, gutter - 8 - meLabel.size().width), y: midY - meLabel.size().height - 1))
        sysLabel.draw(at: CGPoint(x: max(0, gutter - 8 - sysLabel.size().width), y: midY + 1))

        // Center 1px baseline hairline
        context.setFillColor(HUDTheme.hairline.cgColor)
        context.fill([CGRect(x: gutter, y: midY, width: span, height: 1)])

        let played = x(positionMS, meeting)
        let maxBar = max(4, midY - 3)

        for (channel, growsUp, color) in [
            ("mic", true, HUDTheme.waveformMe),
            ("system", false, HUDTheme.waveformSystem),
        ] {
            let tracks = meeting.tracks.filter { $0.channel == channel }
            let levels = envelope(channel, meeting)
            for (slot, level) in levels.enumerated() {
                let left = gutter + CGFloat(slot) * pitch
                let center = left + 0.75
                let time =
                    meeting.startMS + Int64(Double(center - gutter) / span * Double(meeting.endMS - meeting.startMS))
                guard let track = tracks.first(where: { $0.startMS <= time && time < $0.endMS }) else { continue }
                let height: CGFloat = level < 0.02 ? 1.5 : max(2.5, CGFloat(level) * maxBar)
                var alpha: CGFloat = level < 0.02 ? 0.25 : (center <= played ? 0.92 : 0.42)
                if track.file == nil { alpha *= 0.35 }
                context.setFillColor(color.withAlphaComponent(alpha).cgColor)
                let rect =
                    growsUp
                    ? CGRect(x: left, y: midY - height, width: 1.5, height: height)
                    : CGRect(x: left, y: midY + 1, width: 1.5, height: height)
                context.fill([rect])
            }
        }

        // Crisp blue playhead needle (no glow bloom)
        context.setFillColor(HUDTheme.accent.cgColor)
        context.fill([CGRect(x: played - 0.75, y: 2, width: 1.5, height: bounds.height - 4)])
    }

    private func seek(_ event: NSEvent) {
        guard let meeting, span > 0 else { return }
        let fraction = (convert(event.locationInWindow, from: nil).x - gutter) / span
        let length = Double(meeting.endMS - meeting.startMS)
        onSeek?(meeting.startMS + Int64(length * Double(min(1, max(0, fraction)))))
    }

    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event) }
}

/// Unified meeting header + transport bar spanning BOTH workspace panes above Split /
/// Transcript / Screen. Replaces the narrow stacked right-pane header and clunky chip bar.
final class MeetingBarView: NSView {
    static let preferredHeight: CGFloat = 86

    var onToggle: (() -> Void)?
    var onSkip: ((Int64) -> Void)?
    var onRate: ((Float) -> Void)?
    var onSeek: ((Int64) -> Void)?
    var onLanguage: ((MeetingLanguageMode) -> Void)?
    var onCopyTranscript: (() -> Void)?
    var onLayoutMode: ((HUDLayoutMode) -> Void)?
    var onVisualSource: ((HUDMeetingVisualSource) -> Void)?

    private static let modes: [MeetingLanguageMode] = [.auto, .he, .en]
    private let titleLabel = hudLabel(15, .semibold, color: HUDTheme.primaryText)
    private let metaLabel = hudLabel(11.5, .regular, color: HUDTheme.secondaryText, digits: true)
    private let visualSourceChips = ChipGroup(
        titles: HUDMeetingVisualSource.allCases.map(\.title), label: "Meeting visual source", height: 24, padding: 8)
    private let layoutSplit = HUDButton(symbol: "rectangle.split.2x1", tip: "Split view", look: .bare, pointSize: 12.5)
    private let layoutTranscript = HUDButton(
        symbol: "text.alignleft", tip: "Transcript focus", look: .bare, pointSize: 12.5)
    private let layoutScreen = HUDButton(
        symbol: "rectangle.inset.filled", tip: "Screen focus", look: .bare, pointSize: 12.5)
    private let back = HUDButton(title: "-10s", tip: "Back 10 seconds", look: .bare)
    private let play = HUDButton(symbol: "play.fill", tip: "Play or pause (Space)", look: .quiet, pointSize: 12)
    private let forward = HUDButton(title: "+10s", tip: "Forward 10 seconds", look: .bare)
    private let clock = hudLabel(12.5, .semibold, color: HUDTheme.primaryText, digits: true)
    private let length = hudLabel(11.5, .regular, color: HUDTheme.tertiaryText, digits: true)
    private let lanes = TrackLanesView()
    private let speed = HUDButton(title: "1×", tip: "Playback speed", look: .bare)
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let copyBtn = HUDButton(title: "Copy", tip: "Copy full transcript locally", look: .bare)
    private let bottomRule = NSView()

    private var meeting: MeetingDetail?
    private var rate: Float = 1
    private var layoutMode: HUDLayoutMode = .split

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        bottomRule.wantsLayer = true

        languagePopup.isBordered = false
        languagePopup.refusesFirstResponder = true
        languagePopup.font = HUDTheme.font(11.5, .medium)
        languagePopup.contentTintColor = HUDTheme.secondaryText
        for mode in Self.modes {
            languagePopup.addItem(withTitle: HUDViewModel.languageTitles[mode] ?? mode.rawValue)
        }
        languagePopup.target = self
        languagePopup.action = #selector(languagePicked)
        languagePopup.toolTip = "Transcription language for meetings"

        copyBtn.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy transcript")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        copyBtn.imagePosition = .imageLeading
        copyBtn.contentTintColor = HUDTheme.secondaryText

        let views: [NSView] = [
            titleLabel, metaLabel, visualSourceChips, layoutSplit, layoutTranscript, layoutScreen,
            back, play, forward, clock, length, lanes, speed, languagePopup, copyBtn, bottomRule,
        ]
        visualSourceChips.isHidden = true
        visualSourceChips.onSelect = { [weak self] idx in
            if HUDMeetingVisualSource.allCases.indices.contains(idx) {
                self?.onVisualSource?(HUDMeetingVisualSource.allCases[idx])
            }
        }
        for v in views { addSubview(v) }

        play.onClick = { [weak self] in self?.onToggle?() }
        back.onClick = { [weak self] in self?.onSkip?(-MeetingPlaybackController.skipMS) }
        forward.onClick = { [weak self] in self?.onSkip?(MeetingPlaybackController.skipMS) }
        speed.onClick = { [weak self] in
            guard let self else { return }
            let rates = MeetingPlaybackController.rates
            self.onRate?(rates[((rates.firstIndex(of: self.rate) ?? 0) + 1) % rates.count])
        }
        lanes.onSeek = { [weak self] in self?.onSeek?($0) }
        copyBtn.onClick = { [weak self] in self?.onCopyTranscript?() }
        layoutSplit.onClick = { [weak self] in self?.onLayoutMode?(.split) }
        layoutTranscript.onClick = { [weak self] in self?.onLayoutMode?(.transcript) }
        layoutScreen.onClick = { [weak self] in self?.onLayoutMode?(.screen) }

        setLayoutMode(.split)
        viewDidChangeEffectiveAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    @objc private func languagePicked() {
        let idx = languagePopup.indexOfSelectedItem
        if Self.modes.indices.contains(idx) { onLanguage?(Self.modes[idx]) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HUDTheme.canvas.cgColor
            bottomRule.layer?.backgroundColor = HUDTheme.hairline.cgColor
        }
    }

    func show(_ meeting: MeetingDetail?) {
        self.meeting = meeting
        lanes.meeting = meeting
        guard let meeting else { return }
        let cleanTitle = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = cleanTitle.isEmpty ? "Recorded Call" : HUDTheme.isolate(cleanTitle)

        var parts = [HUDTheme.meetingTimeRange(startMS: meeting.startMS, endMS: meeting.endMS)]
        let lower = meeting.sourceBundleID.lowercased()
        if lower.hasPrefix("us.zoom.") {
            parts.append("Zoom")
        } else if lower.hasPrefix("com.tinyspeck.slack") {
            parts.append("Slack")
        } else if lower.hasPrefix("com.microsoft.teams") {
            parts.append("Teams")
        } else if lower.hasPrefix("com.google.chrome") || lower.hasPrefix("company.thebrowser.")
            || lower.hasPrefix("com.apple.safari") || lower.hasPrefix("com.brave.browser")
        {
            parts.append("Google Meet")
        }
        if !meeting.participants.isEmpty {
            let total = meeting.participants.count + 1
            parts.append("\(total) people")
        }
        metaLabel.stringValue = parts.joined(separator: " · ")
        visualSourceChips.isHidden = meeting.callWindowMoments.isEmpty
        needsLayout = true
    }

    func setHasCompanionWindow(_ available: Bool) {
        let shouldHide = !(available || !(meeting?.callWindowMoments.isEmpty ?? true))
        if visualSourceChips.isHidden != shouldHide {
            visualSourceChips.isHidden = shouldHide
            needsLayout = true
        }
    }

    func setVisualSource(_ source: HUDMeetingVisualSource) {
        visualSourceChips.selected = HUDMeetingVisualSource.allCases.firstIndex(of: source) ?? 0
    }

    func setLanguage(_ mode: MeetingLanguageMode) {
        let idx = Self.modes.firstIndex(of: mode) ?? 0
        languagePopup.selectItem(at: idx)
    }

    func setLayoutMode(_ mode: HUDLayoutMode) {
        layoutMode = mode
        for (button, target) in [
            (layoutSplit, HUDLayoutMode.split),
            (layoutTranscript, .transcript),
            (layoutScreen, .screen),
        ] {
            button.contentTintColor = target == mode ? HUDTheme.accent : HUDTheme.secondaryText
        }
    }

    func update(positionMS: Int64, playing: Bool, rate: Float, hasAudio: Bool) {
        guard let meeting else { return }
        self.rate = rate
        play.setSymbol(playing ? "pause.fill" : "play.fill")
        play.dimmed = !hasAudio
        let label = rate == rate.rounded() ? String(format: "%.0f×", rate) : "\(rate)×"
        if speed.attributedTitle.string != label { speed.setTitle(label) }
        let time = HUDTheme.duration(max(0, positionMS - meeting.startMS))
        if clock.stringValue != time {
            let grew = clock.stringValue.count != time.count
            clock.stringValue = time
            if grew { needsLayout = true }
        }
        let total = "/ " + HUDTheme.duration(max(0, meeting.endMS - meeting.startMS))
        if length.stringValue != total { length.stringValue = total }
        lanes.positionMS = positionMS
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 18

        // Row 1: Title + inline metadata on left, optional My Screen | Call Window + layout icons on right
        let btnSize: CGFloat = 26
        var rx = w - pad
        for btn in [layoutScreen, layoutTranscript, layoutSplit] {
            btn.frame = CGRect(x: rx - btnSize, y: 10, width: btnSize, height: btnSize)
            rx -= btnSize + 4
        }
        if !visualSourceChips.isHidden {
            let cw = visualSourceChips.fittingWidth
            visualSourceChips.frame = CGRect(x: rx - cw - 6, y: 11, width: cw, height: 24)
            rx = visualSourceChips.frame.minX - 10
        }
        let maxTitleW = max(120, min(titleLabel.textWidth, (rx - pad - 16) * 0.52))
        titleLabel.frame = CGRect(x: pad, y: 13, width: maxTitleW, height: 20)
        let metaX = titleLabel.frame.maxX + 12
        metaLabel.frame = CGRect(x: metaX, y: 15, width: max(0, rx - metaX - 10), height: 17)

        // Row 2: Transport + dual-axis waveform + speed + language menu + Copy
        let rowY: CGFloat = 46
        back.frame = CGRect(x: pad - 4, y: rowY + 3, width: 38, height: 26)
        play.frame = CGRect(x: back.frame.maxX + 4, y: rowY + 1, width: 30, height: 30)
        forward.frame = CGRect(x: play.frame.maxX + 4, y: rowY + 3, width: 38, height: 26)
        let clockW = max(32, clock.textWidth + 2)
        clock.frame = CGRect(x: forward.frame.maxX + 10, y: rowY + 8, width: clockW, height: 17)
        let lenW = max(36, length.textWidth + 2)
        length.frame = CGRect(x: clock.frame.maxX + 2, y: rowY + 9, width: lenW, height: 16)

        var rightX = w - pad
        let copyW: CGFloat = 62
        copyBtn.frame = CGRect(x: rightX - copyW, y: rowY + 3, width: copyW, height: 26)
        rightX = copyBtn.frame.minX - 6

        let popW: CGFloat = 104
        languagePopup.frame = CGRect(x: rightX - popW, y: rowY + 4, width: popW, height: 24)
        rightX = languagePopup.frame.minX - 6

        let speedW: CGFloat = 32
        speed.frame = CGRect(x: rightX - speedW, y: rowY + 3, width: speedW, height: 26)
        rightX = speed.frame.minX - 10

        let laneX = length.frame.maxX + 12
        lanes.frame = CGRect(x: laneX, y: rowY - 1, width: max(0, rightX - laneX), height: TrackLanesView.height)
        bottomRule.frame = CGRect(x: 0, y: bounds.height - 1, width: w, height: 1)
    }
}

/// The serene right-hand meeting transcript pane (flat industrial surface, mirrored bilingual
/// turns, 1-click Rename Speaker popover, and dignified Low Power / Transcribe Now empty state).
public final class MeetingPlayerView: NSView {
    public var onToggle: (() -> Void)?
    public var onSkip: ((Int64) -> Void)?
    public var onRate: ((Float) -> Void)?
    public var onSeek: ((Int64) -> Void)?
    public var onWord: ((Int, Int) -> Void)?
    public var onChunk: ((Int) -> Void)?
    public var onLanguage: ((MeetingLanguageMode) -> Void)?
    public var onRenameSpeaker: ((String, String) -> Void)?
    public var onTranscribeNow: (() -> Void)?
    public var loadKnownSpeakers: (() async -> [String])?
    public private(set) var transcript = TranscriptLayout([])
    private var renamePopover: NSPopover?

    private let scroll = NSScrollView()
    private let storage = NSTextStorage()
    private let text: TranscriptTextView
    private let emptyContainer = FlippedView()
    private let emptyIcon = NSImageView()
    private let emptyTitle = hudLabel(13.5, .medium, color: HUDTheme.primaryText)
    private let emptySubtitle = NSTextField(wrappingLabelWithString: "")
    private let transcribeButton = HUDButton(
        title: "Transcribe now", tip: "Run local Whisper transcription immediately", look: .primary)
    private var meeting: MeetingDetail?
    private var transcribing = false
    private var shownChunk: Int?
    private var measured: CGFloat = 0

    public override init(frame: NSRect) {
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        text = TranscriptTextView(frame: .zero, textContainer: container)
        super.init(frame: frame)
        wantsLayer = true

        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        container.lineFragmentPadding = 0
        text.textContainerInset = NSSize(width: 4, height: 14)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.setAccessibilityLabel("Meeting transcript")

        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay

        emptyIcon.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .light))
        emptyIcon.contentTintColor = HUDTheme.tertiaryText
        emptyTitle.alignment = .center
        emptySubtitle.font = HUDTheme.font(12, .regular)
        emptySubtitle.textColor = HUDTheme.secondaryText
        emptySubtitle.alignment = .center
        emptySubtitle.maximumNumberOfLines = 3
        emptySubtitle.refusesFirstResponder = true
        transcribeButton.setAccessibilityIdentifier("recalld.hud.meeting.transcribe-now")
        transcribeButton.onClick = { [weak self] in self?.onTranscribeNow?() }

        for v in [emptyIcon, emptyTitle, emptySubtitle, transcribeButton] { emptyContainer.addSubview(v) }
        emptyContainer.isHidden = true

        addSubview(scroll)
        addSubview(emptyContainer)

        text.onClick = { [weak self] index, exact in
            guard let self, let hit = self.transcript.hit(utf16: index) else { return }
            if exact, let word = hit.word { self.onWord?(hit.chunk, word) } else { self.onChunk?(hit.chunk) }
        }
        text.onSpeakerClick = { [weak self] label, rect in
            self?.presentRenamePopover(for: label, at: rect)
        }
        viewDidChangeEffectiveAppearance()
    }

    private func presentRenamePopover(for label: String, at rect: CGRect) {
        renamePopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let view = RenameSpeakerPopoverView(
            currentLabel: label,
            loadSuggestions: loadKnownSpeakers ?? { [] },
            onSave: { [weak self, weak popover] newName in
                popover?.close()
                self?.onRenameSpeaker?(label, newName)
            },
            onCancel: { [weak popover] in popover?.close() }
        )
        let host = NSHostingController(rootView: view)
        popover.contentViewController = host
        popover.show(relativeTo: rect, of: text, preferredEdge: .maxY)
        renamePopover = popover
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HUDTheme.canvas.cgColor
        }
        if meeting != nil, !(meeting?.chunks.isEmpty ?? true) {
            layoutTranscript()
        }
    }

    public override func layout() {
        super.layout()
        scroll.frame = bounds
        let emptyW = min(320, max(200, bounds.width - 48))
        let emptyH: CGFloat = 156
        emptyContainer.frame = CGRect(
            x: ((bounds.width - emptyW) / 2).rounded(),
            y: max(28, ((bounds.height - emptyH) * 0.42).rounded()),
            width: emptyW, height: emptyH)
        emptyIcon.frame = CGRect(x: (emptyW - 28) / 2, y: 0, width: 28, height: 28)
        emptyTitle.frame = CGRect(x: 0, y: 38, width: emptyW, height: 19)
        emptySubtitle.frame = CGRect(x: 8, y: 62, width: emptyW - 16, height: 38)
        let btnW: CGFloat = transcribing ? 168 : 138
        transcribeButton.frame = CGRect(x: (emptyW - btnW) / 2, y: 112, width: btnW, height: 30)
        if measured != textWidth { layoutTranscript() }
    }

    private var textWidth: CGFloat { max(0, bounds.width - 8) }

    private func layoutTranscript() {
        measured = textWidth
        guard let meeting, !meeting.chunks.isEmpty else { return }
        transcript = TranscriptLayout(meeting.chunks, meetingStartMS: meeting.startMS, width: textWidth)
        storage.setAttributedString(transcript.text)
        text.transcript = transcript
    }

    public func show(_ meeting: MeetingDetail?, transcribing: Bool = false) {
        renamePopover?.close()
        self.meeting = meeting
        self.transcribing = transcribing
        shownChunk = nil
        text.active = nil
        text.word = nil
        transcript = TranscriptLayout([])
        text.transcript = transcript
        guard let meeting else {
            emptyContainer.isHidden = true
            storage.setAttributedString(NSAttributedString())
            return
        }
        if meeting.chunks.isEmpty {
            storage.setAttributedString(NSAttributedString())
            scroll.isHidden = true
            emptyContainer.isHidden = false
            let hasSavedAudio = meeting.tracks.contains { $0.file != nil } || !meeting.tracks.isEmpty
            if hasSavedAudio {
                emptyTitle.stringValue = transcribing ? "Transcribing locally…" : "Audio saved locally"
                emptySubtitle.stringValue =
                    transcribing
                    ? "Running Whisper on-device. The transcript will appear here as soon as it finishes."
                    : "Transcription is queued — paused while Low Power Mode is active or waiting in line."
                transcribeButton.isHidden = false
                transcribeButton.dimmed = transcribing
                transcribeButton.setTitle(transcribing ? "Transcribing…" : "Transcribe now")
                transcribeButton.attributedTitle = NSAttributedString(
                    string: transcribing ? "Transcribing…" : "Transcribe now",
                    attributes: [
                        .font: HUDTheme.font(12, .semibold),
                        .foregroundColor: transcribing ? HUDTheme.secondaryText : HUDTheme.onAccent,
                    ])
            } else {
                emptyTitle.stringValue = "No transcript yet"
                emptySubtitle.stringValue = "No audio tracks were captured for this meeting."
                transcribeButton.isHidden = true
            }
        } else {
            emptyContainer.isHidden = true
            scroll.isHidden = false
            layoutTranscript()
            text.scroll(.zero)
        }
        needsLayout = true
    }

    public func setLanguage(_ mode: MeetingLanguageMode) {}

    /// Runs at up to 30 Hz during playback. Only what changed is touched.
    public func update(
        positionMS: Int64, playing: Bool, rate: Float, hasAudio: Bool, activeWord: WordRef?, selectedChunk: Int?
    ) {
        guard meeting != nil else { return }
        let chunk = activeWord?.chunk ?? selectedChunk
        text.word = activeWord.flatMap(transcript.range(of:))
        text.active = chunk
        if chunk != shownChunk, let chunk {
            shownChunk = chunk
            layoutSubtreeIfNeeded()
            if let card = text.card(chunk) { text.scrollToVisible(card.insetBy(dx: 0, dy: -16)) }
        }
    }
}

/// 1-click popover anchored to any remote speaker label in the HUD transcript.
/// Renaming teaches the local `speakers` voiceprint library for future calls.
private struct RenameSpeakerPopoverView: View {
    let currentLabel: String
    let loadSuggestions: () async -> [String]
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var suggestions: [String] = []
    @FocusState private var focused: Bool

    init(
        currentLabel: String, loadSuggestions: @escaping () async -> [String],
        onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void
    ) {
        self.currentLabel = currentLabel
        self.loadSuggestions = loadSuggestions
        self.onSave = onSave
        self.onCancel = onCancel
        let isGeneric = currentLabel.hasPrefix("Speaker ") || currentLabel == "System" || currentLabel == "remote"
        _name = State(initialValue: isGeneric ? "" : currentLabel)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmed.isEmpty && trimmed != currentLabel }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Rename \(currentLabel)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Ink.primary)
                Text("Updates every turn in this meeting and remembers their voice locally.")
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Speaker name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if canSave { onSave(trimmed) } }
                .accessibilityIdentifier("recalld.hud.rename-speaker.field")

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Known voices")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Ink.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(suggestions, id: \.self) { person in
                                Button {
                                    onSave(person)
                                } label: {
                                    Text(verbatim: person)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Ink.primary)
                                        .padding(.horizontal, 9).padding(.vertical, 4)
                                        .background(Ink.elevated, in: Capsule())
                                        .overlay { Capsule().stroke(Ink.hairline, lineWidth: 1) }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { if canSave { onSave(trimmed) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("recalld.hud.rename-speaker.save")
            }
        }
        .padding(14)
        .frame(width: 280)
        .task {
            focused = true
            let loaded = await loadSuggestions()
            suggestions = loaded.filter { $0 != currentLabel }
        }
    }
}
