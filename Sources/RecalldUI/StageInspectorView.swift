import AppKit
import RecalldCore

/// Lives beneath the captured screen frame when there is meeting context (slides, brief, visual
/// moments, participants) OR when the user toggles the selectable EN/HE text drawer ("Select text").
/// When browsing plain screenshots with the drawer closed, the HUD hides this view so the screen
/// capture gets full vertical canvas space.
@MainActor
final class StageInspectorView: NSView {
    var onSelectMoment: ((MeetingVisualMoment) -> Void)?
    var onSelectPerson: ((String) -> Void)?
    var onCopySelection: ((String) -> Void)?
    var onTextSelectionChange: ((Bool) -> Void)?
    var onCopyAllText: (() -> Void)?

    private var meeting: MeetingDetail?
    private var context: FrameContext?
    private var activeFrameID: Int64?
    private var playheadMS: Int64 = 0
    private var captureOff: String?
    private var visualSource: HUDMeetingVisualSource = .myScreen
    private var showTextDrawer = false
    private var matchedLines: [String] = []
    private var searchQuery = ""

    private let scroll = NSScrollView()
    private let document = InspectorDocumentView()
    private let textHeaderBar = FlippedView()
    private let textHeaderLabel = hudLabel(10, .semibold, color: HUDTheme.tertiaryText)
    private let textHintLabel = hudLabel(10.5, .regular, color: HUDTheme.tertiaryText)
    private let copySelectedBtn = HUDButton(title: "Copy selection", tip: "Copy selected text (⌘C)", look: .quiet)
    private let copyAllBtn = HUDButton(title: "Copy all", tip: "Copy all frame text", look: .bare)
    private let textScroll = NSScrollView()
    let selectableTextView = SelectableBilingualTextView()

    /// True when the selectable text view currently holds a non-empty user highlight.
    var hasTextSelection: Bool {
        !isHidden && !textScroll.isHidden && selectableTextView.selectedRange().length > 0
    }

    var textHasFocus: Bool {
        !isHidden && !textScroll.isHidden && window?.firstResponder === selectableTextView
    }

    func clearTextSelection() {
        let range = selectableTextView.selectedRange()
        if range.length > 0 { selectableTextView.setSelectedRange(NSRange(location: range.location, length: 0)) }
    }

    /// True when an active search query matched lines on the currently displayed frame.
    var hasSearchMatches: Bool { !matchedLines.isEmpty }

    /// Preferred compact height when showing only the search-hit strip beneath the screenshot.
    var searchStripHeight: CGFloat {
        let rows = min(3, matchedLines.count)
        return rows > 0 ? CGFloat(rows) * 24 + 34 : 0
    }

    /// True when there is meeting metadata (slides, brief, visual moments, participants) to show.
    var hasMeetingContent: Bool {
        guard let meeting else { return false }
        if !meeting.slideMoments.isEmpty { return true }
        if let brief = meeting.brief, !brief.searchableText.isEmpty { return true }
        let moments =
            visualSource == .callWindow && !meeting.callWindowMoments.isEmpty
            ? meeting.callWindowMoments : meeting.visualMoments
        if !moments.isEmpty { return true }
        if !meeting.participants.isEmpty,
            playheadMS >= meeting.startMS - 5000, playheadMS <= meeting.endMS + 5000
        {
            return true
        }
        return false
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        addSubview(scroll)

        textHeaderBar.wantsLayer = true
        textHeaderLabel.stringValue = "SELECTABLE TEXT · EN + HE"
        textHintLabel.stringValue = "Highlight any phrase and press ⌘C"
        copySelectedBtn.isHidden = true
        copySelectedBtn.onClick = { [weak self] in self?.copyCurrentSelection() }
        copyAllBtn.onClick = { [weak self] in self?.onCopyAllText?() }
        for sub: NSView in [textHeaderLabel, textHintLabel, copySelectedBtn, copyAllBtn] {
            textHeaderBar.addSubview(sub)
        }
        addSubview(textHeaderBar)

        selectableTextView.isEditable = false
        selectableTextView.isSelectable = true
        selectableTextView.isRichText = true
        selectableTextView.drawsBackground = false
        selectableTextView.textContainerInset = NSSize(width: 14, height: 8)
        selectableTextView.isVerticallyResizable = true
        selectableTextView.isHorizontallyResizable = false
        selectableTextView.autoresizingMask = [.width]
        selectableTextView.textContainer?.widthTracksTextView = true
        selectableTextView.textContainer?.lineFragmentPadding = 2
        selectableTextView.onSelectionChanged = { [weak self] hasSel in
            guard let self else { return }
            self.copySelectedBtn.isHidden = !hasSel
            self.onTextSelectionChange?(hasSel)
            self.needsLayout = true
        }
        selectableTextView.onCopyText = { [weak self] selected in
            self?.onCopySelection?(selected)
        }

        textScroll.documentView = selectableTextView
        textScroll.drawsBackground = false
        textScroll.hasVerticalScroller = true
        textScroll.scrollerStyle = .overlay
        textScroll.automaticallyAdjustsContentInsets = false
        addSubview(textScroll)

        document.onSelectMoment = { [weak self] in self?.onSelectMoment?($0) }
        document.onSelectPerson = { [weak self] in self?.onSelectPerson?($0) }
        document.onCopyBriefLine = { [weak self] in self?.onCopySelection?($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func copyCurrentSelection() {
        let range = selectableTextView.selectedRange()
        guard range.length > 0 else { return }
        let selected = (selectableTextView.string as NSString).substring(with: range)
        onCopySelection?(selected)
    }

    func update(
        meeting: MeetingDetail?, context: FrameContext?, activeFrameID: Int64?, playheadMS: Int64,
        captureOff: String? = nil, visualSource: HUDMeetingVisualSource = .myScreen,
        showTextDrawer: Bool = false, query: String = "", mode: SearchMode = .substring
    ) {
        if !showTextDrawer || self.activeFrameID != activeFrameID { clearTextSelection() }
        self.meeting = meeting
        self.context = context
        self.activeFrameID = activeFrameID
        self.playheadMS = playheadMS
        self.captureOff = captureOff
        self.visualSource = visualSource
        self.showTextDrawer = showTextDrawer
        self.searchQuery = query
        self.matchedLines = Self.extractMatchedLines(context: context, query: query, mode: mode)

        document.configure(
            meeting: meeting, activeFrameID: activeFrameID, playheadMS: playheadMS,
            visualSource: visualSource, matchedLines: matchedLines, searchQuery: query)
        updateSelectableText(context: context, captureOff: captureOff)
        needsLayout = true
    }

    private static func extractMatchedLines(context: FrameContext?, query: String, mode: SearchMode) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("@"), let context else { return [] }
        let matcher = QueryMatcher(trimmed, mode: mode)
        guard !matcher.isEmpty else { return [] }
        let sources: [FrameText] = [context.mergedOCRText, context.text(.axLite)].compactMap { $0 }
        var seen = Set<String>()
        var hits: [String] = []
        for source in sources {
            for raw in source.body.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !matcher.ranges(in: line).isEmpty else { continue }
                if seen.insert(line.lowercased()).inserted {
                    hits.append(line)
                    if hits.count >= 4 { return hits }
                }
            }
        }
        return hits
    }

    private func updateSelectableText(context: FrameContext?, captureOff: String?) {
        let body: String
        let isPlaceholder: Bool
        if let captureOff {
            body =
                captureOff == TimelineGap.removedLabel
                ? captureOff : "Capture was off during this interval (\(captureOff))"
            isPlaceholder = true
        } else if let merged = context?.mergedOCRText, !merged.body.isEmpty {
            body = merged.body
            isPlaceholder = false
        } else if let ax = context?.text(.axLite), !ax.body.isEmpty {
            body = ax.body
            isPlaceholder = false
        } else if context == nil {
            body = "No frame selected"
            isPlaceholder = true
        } else {
            body = "No on-screen text indexed for this frame yet — drag on the screenshot to run instant EN/HE OCR."
            isPlaceholder = true
        }

        // Only replace textStorage when the displayed text actually changed so active selections survive ticks.
        if selectableTextView.string == body { return }
        let attributed = NSMutableAttributedString()
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            let line = String(rawLine)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            style.paragraphSpacing = 3
            let dir = TextDirection.line(line)
            if dir == .rightToLeft {
                style.baseWritingDirection = .rightToLeft
                style.alignment = .right
            } else {
                style.baseWritingDirection = .natural
                style.alignment = .natural
            }
            let font = HUDTheme.font(12.5, .regular)
            let color = isPlaceholder ? HUDTheme.tertiaryText : HUDTheme.primaryText
            attributed.append(
                NSAttributedString(
                    string: idx + 1 < lines.count ? line + "\n" : line,
                    attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        selectableTextView.textStorage?.setAttributedString(attributed)
        copySelectedBtn.isHidden = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectableText(context: context, captureOff: captureOff)
        document.needsDisplay = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let showMeeting = hasMeetingContent
        let showMatches = hasSearchMatches

        if showTextDrawer {
            scroll.isHidden = true
            textHeaderBar.isHidden = false
            textScroll.isHidden = false
            let hdrH: CGFloat = 30
            textHeaderBar.frame = CGRect(x: 0, y: 0, width: w, height: hdrH)
            var right = w - 12
            let allW: CGFloat = 62
            copyAllBtn.frame = CGRect(x: right - allW, y: 4, width: allW, height: 22)
            right = copyAllBtn.frame.minX - 6
            if !copySelectedBtn.isHidden {
                let selW: CGFloat = 100
                copySelectedBtn.frame = CGRect(x: right - selW, y: 4, width: selW, height: 22)
                right = copySelectedBtn.frame.minX - 8
            }
            let titleW = textHeaderLabel.textWidth + 6
            textHeaderLabel.frame = CGRect(x: 16, y: 8, width: titleW, height: 14)
            let hintX = textHeaderLabel.frame.maxX + 10
            let hintW = max(0, right - hintX - 6)
            textHintLabel.isHidden = hintW < 100
            textHintLabel.frame = CGRect(x: hintX, y: 8, width: hintW, height: 14)

            textScroll.frame = CGRect(x: 0, y: hdrH, width: w, height: max(0, h - hdrH))
            selectableTextView.frame.size.width = max(120, w)
        } else if showMeeting || showMatches {
            scroll.isHidden = false
            textHeaderBar.isHidden = true
            textScroll.isHidden = true
            scroll.frame = bounds
            let contentWidth = max(120, w)
            let height = document.measureHeight(forWidth: contentWidth)
            document.frame = CGRect(x: 0, y: 0, width: contentWidth, height: max(h, height))
            document.needsDisplay = true
        } else {
            scroll.isHidden = true
            textHeaderBar.isHidden = true
            textScroll.isHidden = true
        }
    }
}

/// Native `NSTextView` supporting full character-level English + Hebrew (BiDi RTL/LTR) mouse
/// drag selection, double/triple-click word/paragraph selection, and local-host-only `⌘C`.
@MainActor
final class SelectableBilingualTextView: NSTextView {
    var onSelectionChanged: ((Bool) -> Void)?
    var onCopyText: ((String) -> Void)?
    var onFindEverywhere: ((String) -> Void)?
    private(set) var isTrackingSelection = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        let hadSelection = selectedRange().length > 0
        let wasTracking = isTrackingSelection
        isTrackingSelection = stillSelectingFlag
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        let hasSelection = selectedRange().length > 0
        // An empty range between mouse-down and the next drag is not a chance
        // to replace text under the pointer with a just-finished OCR result.
        if hadSelection != hasSelection || (wasTracking && !isTrackingSelection && !hasSelection) {
            onSelectionChanged?(hasSelection)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // NSTextView may select the word under the secondary click while
        // constructing its menu. Keep both Copy and Find on the original drag.
        let range = selectedRange()
        let native = super.menu(for: event)
        guard range.length > 0, onFindEverywhere != nil else { return native }
        if selectedRange() != range { setSelectedRange(range) }
        let menu = native?.copy() as? NSMenu ?? NSMenu(title: "Text")
        let item = NSMenuItem(title: "Find Everywhere", action: #selector(findEverywhere(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = (string as NSString).substring(with: range)
        item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
        return menu
    }

    @objc private func findEverywhere(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String { onFindEverywhere?(text) }
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0 else { return }
        let selected = (string as NSString).substring(with: range)
        if let onCopyText {
            onCopyText(selected)
        } else {
            super.copy(sender)
        }
    }
}

/// Custom-drawn flipped document for meeting slides, local meeting brief, Visual Moments, and
/// participant chips.
@MainActor
private final class InspectorDocumentView: NSView {
    var onSelectMoment: ((MeetingVisualMoment) -> Void)?
    var onSelectPerson: ((String) -> Void)?
    var onCopyBriefLine: ((String) -> Void)?

    private var meeting: MeetingDetail?
    private var activeFrameID: Int64?
    private var playheadMS: Int64 = 0
    private var visualSource: HUDMeetingVisualSource = .myScreen
    private var matchedLines: [String] = []
    private var searchQuery = ""

    private var momentHitRects: [(moment: MeetingVisualMoment, rect: CGRect)] = []
    private var personHitRects: [(name: String, rect: CGRect)] = []
    private var briefHitRects: [(line: String, rect: CGRect)] = []
    private var hoveredMomentID: Int64? { didSet { if hoveredMomentID != oldValue { needsDisplay = true } } }
    private var hoveredPerson: String? { didSet { if hoveredPerson != oldValue { needsDisplay = true } } }
    private var hoveredBriefIndex: Int? { didSet { if hoveredBriefIndex != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func configure(
        meeting: MeetingDetail?, activeFrameID: Int64?, playheadMS: Int64,
        visualSource: HUDMeetingVisualSource = .myScreen,
        matchedLines: [String] = [], searchQuery: String = ""
    ) {
        self.meeting = meeting
        self.activeFrameID = activeFrameID
        self.playheadMS = playheadMS
        self.visualSource = visualSource
        self.matchedLines = matchedLines
        self.searchQuery = searchQuery
        needsDisplay = true
    }

    private var visibleParticipants: [String]? {
        guard let meeting, !meeting.participants.isEmpty,
            playheadMS >= meeting.startMS - 5000, playheadMS <= meeting.endMS + 5000
        else { return nil }
        return meeting.participants
    }

    private var activeMoments: [MeetingVisualMoment] {
        guard let meeting else { return [] }
        return visualSource == .callWindow && !meeting.callWindowMoments.isEmpty
            ? meeting.callWindowMoments : meeting.visualMoments
    }

    private func activeMomentID(in moments: [MeetingVisualMoment]) -> Int64? {
        if let activeFrameID, moments.contains(where: { $0.id == activeFrameID }) {
            return activeFrameID
        }
        return moments.last { $0.timeMS <= playheadMS }?.id ?? moments.first?.id
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        let pad: CGFloat = 16
        let innerW = max(120, width - 2 * pad)
        var y: CGFloat = 12

        if !matchedLines.isEmpty {
            y += 20
            y += CGFloat(min(matchedLines.count, 4)) * 24 + 12
        }

        if let meeting, !meeting.slideMoments.isEmpty {
            y += 22
            let chipHeight: CGFloat = 26
            var cx: CGFloat = 0
            var rows = 1
            for (idx, slide) in meeting.slideMoments.prefix(8).enumerated() {
                let label = "Slide \(idx + 1) · \(HUDTheme.duration(max(0, slide.timeMS - meeting.startMS)))"
                let w =
                    (label as NSString).size(withAttributes: [.font: HUDTheme.digits(11, .medium)]).width.rounded(.up)
                    + 20
                if cx > 0 && cx + w > innerW {
                    rows += 1
                    cx = 0
                }
                cx += w + 6
            }
            y += CGFloat(rows) * (chipHeight + 6) + 14
        }

        if let brief = meeting?.brief, !brief.searchableText.isEmpty {
            y += 22
            y += CGFloat(briefLines(brief).count) * 20 + 16
        }

        if !activeMoments.isEmpty {
            y += 22
            y += CGFloat(min(activeMoments.count, 5)) * 27 + 14
        }

        if let participants = visibleParticipants {
            y += 22
            let chipHeight: CGFloat = 22
            var cx: CGFloat = 0
            var rows = 1
            for name in participants {
                let w =
                    (name as NSString).size(withAttributes: [.font: HUDTheme.font(11, .medium)]).width.rounded(.up)
                    + 18
                if cx > 0 && cx + w > innerW {
                    rows += 1
                    cx = 0
                }
                cx += w + 6
            }
            y += CGFloat(rows) * (chipHeight + 6) + 12
        }

        return y + 12
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        momentHitRects.removeAll(keepingCapacity: true)
        personHitRects.removeAll(keepingCapacity: true)
        briefHitRects.removeAll(keepingCapacity: true)

        let pad: CGFloat = 16
        let innerW = max(120, bounds.width - 2 * pad)
        var y: CGFloat = 12

        let sectionHeaderAttrs: [NSAttributedString.Key: Any] = [
            .font: HUDTheme.font(10, .semibold),
            .foregroundColor: HUDTheme.tertiaryText,
            .kern: 0.7,
        ]
        let countAttrs: [NSAttributedString.Key: Any] = [
            .font: HUDTheme.digits(10, .medium),
            .foregroundColor: HUDTheme.tertiaryText,
        ]

        // MARK: 0. MATCHED LINES STRIP (only shown while an active search query matched this frame)
        if !matchedLines.isEmpty {
            NSAttributedString(string: "MATCHED LINES · CLICK TO COPY", attributes: sectionHeaderAttrs)
                .draw(at: CGPoint(x: pad, y: y))
            let hitCount = NSAttributedString(
                string: "\(matchedLines.count) \(matchedLines.count == 1 ? "HIT" : "HITS")", attributes: countAttrs)
            hitCount.draw(at: CGPoint(x: pad + innerW - hitCount.size().width, y: y))
            y += 20
            let matcher = QueryMatcher(searchQuery)
            for (idx, line) in matchedLines.prefix(4).enumerated() {
                let rowRect = CGRect(x: pad, y: y, width: innerW, height: 22)
                briefHitRects.append((line, rowRect))
                if hoveredBriefIndex == idx {
                    ctx.addPath(HUDTheme.squircle(rowRect.insetBy(dx: -4, dy: 0), 5))
                    ctx.setFillColor(HUDTheme.rowHover.cgColor)
                    ctx.fillPath()
                }
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                style.baseWritingDirection = TextDirection.line(line) == .rightToLeft ? .rightToLeft : .natural
                style.alignment = TextDirection.line(line) == .rightToLeft ? .right : .natural
                let attr = NSMutableAttributedString(
                    string: line,
                    attributes: [
                        .font: HUDTheme.font(12, .regular),
                        .foregroundColor: HUDTheme.primaryText,
                        .paragraphStyle: style,
                    ])
                for utf8Range in matcher.ranges(in: line) {
                    guard let nsRange = line.utf16Range(forUTF8: utf8Range) else { continue }
                    attr.addAttributes(
                        [
                            .foregroundColor: HUDTheme.highlightEdge,
                            .font: HUDTheme.font(12, .semibold),
                        ], range: nsRange)
                }
                attr.draw(in: CGRect(x: rowRect.minX, y: rowRect.minY + 3, width: rowRect.width, height: 17))
                y += 24
            }
            if meeting != nil {
                y += 6
                ctx.setFillColor(HUDTheme.hairline.cgColor)
                ctx.fill([CGRect(x: pad, y: y, width: innerW, height: 1)])
                y += 8
            }
        }

        // MARK: 1. SLIDES / SHARED SCREENS STRIP
        if let meeting, !meeting.slideMoments.isEmpty {
            let slides = Array(meeting.slideMoments.prefix(8))
            NSAttributedString(string: "SLIDES · CALL WINDOW", attributes: sectionHeaderAttrs)
                .draw(at: CGPoint(x: pad, y: y))
            let slideCount = NSAttributedString(
                string: "\(slides.count) \(slides.count == 1 ? "SLIDE" : "SLIDES")", attributes: countAttrs)
            slideCount.draw(at: CGPoint(x: pad + innerW - slideCount.size().width, y: y))
            y += 22
            var cx = pad
            let chipHeight: CGFloat = 26
            for (idx, slide) in slides.enumerated() {
                let label = "Slide \(idx + 1) · \(HUDTheme.duration(max(0, slide.timeMS - meeting.startMS)))"
                let isActive = slide.id == activeFrameID
                let isHovered = slide.id == hoveredMomentID
                let attr = NSAttributedString(
                    string: label,
                    attributes: [
                        .font: HUDTheme.digits(11, isActive ? .semibold : .medium),
                        .foregroundColor: isActive ? HUDTheme.accent : HUDTheme.primaryText,
                    ])
                let chipW = min(innerW, attr.size().width.rounded(.up) + 20)
                if cx > pad && cx + chipW > pad + innerW {
                    cx = pad
                    y += chipHeight + 6
                }
                let chipRect = CGRect(x: cx, y: y, width: chipW, height: chipHeight)
                momentHitRects.append((slide, chipRect))
                let fill = isActive ? HUDTheme.accentWash : (isHovered ? HUDTheme.rowHover : HUDTheme.elevated)
                let rim = isActive ? HUDTheme.accent.withAlphaComponent(0.55) : HUDTheme.hairline
                HUDTheme.drawSurface(chipRect, radius: 6, fill: fill, rim: rim, in: ctx)
                attr.draw(at: CGPoint(x: chipRect.minX + 10, y: chipRect.midY - attr.size().height / 2))
                cx += chipW + 6
            }
            y += chipHeight + 10
            ctx.setFillColor(HUDTheme.hairline.cgColor)
            ctx.fill([CGRect(x: pad, y: y, width: innerW, height: 1)])
            y += 10
        }

        // MARK: 2. LOCAL MEETING BRIEF
        if let brief = meeting?.brief, !brief.searchableText.isEmpty {
            NSAttributedString(string: "LOCAL BRIEF · \(brief.engine.uppercased())", attributes: sectionHeaderAttrs)
                .draw(at: CGPoint(x: pad, y: y))
            y += 22
            for entry in briefLines(brief) {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                style.baseWritingDirection = .natural
                let lineAttr = NSAttributedString(
                    string: entry.text,
                    attributes: [
                        .font: HUDTheme.font(11.5, entry.isLead ? .medium : .regular),
                        .foregroundColor: entry.isLead ? HUDTheme.primaryText : HUDTheme.secondaryText,
                        .paragraphStyle: style,
                    ])
                let rect = CGRect(x: pad, y: y, width: innerW, height: 18)
                briefHitRects.append((entry.text, rect))
                lineAttr.draw(in: rect)
                y += 20
            }
            y += 8
            ctx.setFillColor(HUDTheme.hairline.cgColor)
            ctx.fill([CGRect(x: pad, y: y, width: innerW, height: 1)])
            y += 10
        }

        // MARK: 3. VISUAL MOMENTS
        let moments = activeMoments
        if !moments.isEmpty {
            let visible = Array(moments.prefix(5))
            let title = visualSource == .callWindow ? "VISUAL MOMENTS · CALL WINDOW" : "VISUAL MOMENTS"
            NSAttributedString(string: title, attributes: sectionHeaderAttrs).draw(at: CGPoint(x: pad, y: y))
            let count = NSAttributedString(
                string: "\(moments.count) \(moments.count == 1 ? "FRAME" : "FRAMES")", attributes: countAttrs)
            count.draw(at: CGPoint(x: pad + innerW - count.size().width, y: y))
            y += 22

            let selectedID = activeMomentID(in: visible)
            for moment in visible {
                let rowRect = CGRect(x: pad, y: y, width: innerW, height: 25)
                momentHitRects.append((moment, rowRect))
                let isSelected = moment.id == selectedID
                let isHovered = moment.id == hoveredMomentID

                if isSelected {
                    HUDTheme.drawSurface(
                        rowRect, radius: 6, fill: HUDTheme.rowSelected,
                        rim: HUDTheme.accent.withAlphaComponent(0.35), in: ctx)
                } else if isHovered {
                    ctx.addPath(HUDTheme.squircle(rowRect, 6))
                    ctx.setFillColor(HUDTheme.rowHover.cgColor)
                    ctx.fillPath()
                }

                let dotRect = CGRect(x: rowRect.minX + 8, y: rowRect.midY - 3, width: 6, height: 6)
                ctx.setFillColor((isSelected ? HUDTheme.accent : HUDTheme.tertiaryText).cgColor)
                ctx.fillEllipse(in: dotRect)

                let stamp = NSAttributedString(
                    string: HUDTheme.time(moment.timeMS),
                    attributes: [
                        .font: HUDTheme.digits(11, isSelected ? .semibold : .medium),
                        .foregroundColor: isSelected ? HUDTheme.accent : HUDTheme.secondaryText,
                    ])
                stamp.draw(at: CGPoint(x: rowRect.minX + 20, y: rowRect.midY - stamp.size().height / 2))

                let label =
                    moment.title.isEmpty
                    ? moment.appName
                    : "\(moment.appName)  ·  \(moment.title)"
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                style.baseWritingDirection = .natural
                let desc = NSAttributedString(
                    string: label,
                    attributes: [
                        .font: HUDTheme.font(11.5, isSelected ? .medium : .regular),
                        .foregroundColor: isSelected ? HUDTheme.primaryText : HUDTheme.secondaryText,
                        .paragraphStyle: style,
                    ])
                let descX = max(rowRect.minX + 78, rowRect.minX + 20 + ceil(stamp.size().width) + 10)
                desc.draw(
                    in: CGRect(x: descX, y: rowRect.midY - 8, width: max(0, rowRect.maxX - descX - 8), height: 16))
                y += 27
            }
            y += 10
            ctx.setFillColor(HUDTheme.hairline.cgColor)
            ctx.fill([CGRect(x: pad, y: y, width: innerW, height: 1)])
            y += 10
        }

        // MARK: 4. MEETING PARTICIPANTS
        if let participants = visibleParticipants {
            NSAttributedString(string: "MEETING PARTICIPANTS", attributes: sectionHeaderAttrs)
                .draw(at: CGPoint(x: pad, y: y))
            y += 22
            var cx = pad
            let chipHeight: CGFloat = 22
            for name in participants {
                let text = NSAttributedString(
                    string: name,
                    attributes: [
                        .font: HUDTheme.font(11, .medium),
                        .foregroundColor: HUDTheme.primaryText,
                    ])
                let textSize = text.size()
                let chipW = min(innerW, textSize.width.rounded(.up) + 18)
                if cx > pad && cx + chipW > pad + innerW {
                    cx = pad
                    y += chipHeight + 6
                }
                let chipRect = CGRect(x: cx, y: y, width: chipW, height: chipHeight)
                personHitRects.append((name, chipRect))
                let isHoverPerson = hoveredPerson == name
                HUDTheme.drawSurface(
                    chipRect, radius: 6, fill: isHoverPerson ? HUDTheme.accentWash : HUDTheme.elevated,
                    rim: isHoverPerson ? HUDTheme.accent.withAlphaComponent(0.5) : HUDTheme.hairline, in: ctx)
                text.draw(at: CGPoint(x: chipRect.minX + 9, y: chipRect.midY - textSize.height / 2))
                cx += chipW + 6
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let nextMoment = momentHitRects.first { $0.rect.contains(p) }?.moment.id
        let nextPerson = personHitRects.first { $0.rect.contains(p) }?.name
        let nextBrief = briefHitRects.firstIndex { $0.rect.contains(p) }
        hoveredMomentID = nextMoment
        hoveredPerson = nextPerson
        hoveredBriefIndex = nextBrief
        if nextMoment != nil || nextPerson != nil || nextBrief != nil {
            NSCursor.pointingHand.set()
            if nextMoment != nil {
                toolTip = "Jump to this visual moment"
            } else if let person = nextPerson {
                toolTip = "Show @\(person) unified timeline"
            } else {
                toolTip = "Click to copy this brief line locally"
            }
        } else {
            NSCursor.arrow.set()
            toolTip = nil
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredMomentID = nil
        hoveredPerson = nil
        hoveredBriefIndex = nil
        NSCursor.arrow.set()
        toolTip = nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let hit = momentHitRects.first(where: { $0.rect.contains(p) }) {
            onSelectMoment?(hit.moment)
            return
        }
        if let hit = personHitRects.first(where: { $0.rect.contains(p) }) {
            onSelectPerson?(hit.name)
            return
        }
        if let hit = briefHitRects.first(where: { $0.rect.contains(p) }) {
            onCopyBriefLine?(hit.line)
        }
    }

    private func briefLines(_ brief: MeetingBriefRecord) -> [(text: String, isLead: Bool)] {
        var rows: [(String, Bool)] = []
        if !brief.summary.isEmpty { rows.append((brief.summary, true)) }
        for item in brief.decisions.prefix(2) { rows.append(("Decision · \(item)", false)) }
        for item in brief.actionItems.prefix(3) { rows.append(("Action · \(item)", false)) }
        for item in brief.openQuestions.prefix(2) { rows.append(("Open · \(item)", false)) }
        if !brief.linksAndRefs.isEmpty {
            rows.append(("Refs · \(brief.linksAndRefs.prefix(3).joined(separator: "  "))", false))
        }
        return rows
    }
}
