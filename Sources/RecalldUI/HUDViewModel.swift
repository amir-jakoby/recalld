import AppKit
import ImageIO
import RecalldCapture
import RecalldCore
import RecalldMedia
import UniformTypeIdentifiers

/// What the HUD needs from live capture. The app passes its coordinator.
public protocol HUDCaptureControlling: Sendable {
    var liveFrames: LiveFrameRing { get }
    func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws
    func transcribeMeetingNow(_ meetingID: Int64) async throws
}
public extension HUDCaptureControlling {
    func transcribeMeetingNow(_ meetingID: Int64) async throws {}
}
extension CaptureCoordinator: HUDCaptureControlling {}

/// Fixture mode and tests have no capture: an empty ring and a language switch that does nothing.
public struct DetachedCapture: HUDCaptureControlling {
    public let liveFrames = LiveFrameRing()
    public init() {}
    public func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {}
}

/// Every key the panel routes to the model instead of the search field.
public enum HUDKey: Equatable, Sendable {
    case up, down, left, right, tab, space, enter, escape
    case copy, open, actions, cycleLanguage, toggleSidebar, toggleFullScreen
    case openTimeRange, openGoToTime
    case source(SourceFilter)
}

public enum HUDTimePanelMode: Equatable, Sendable {
    case range, jump
}

public enum HUDAction: Sendable, Equatable, CaseIterable {
    case copyAX, copyOCR, copyImage, open, timeline, exportClip, selectMeetingRange
}

extension MeetingDetail {
    // The range bar includes its right edge. Don't select the next call's first millisecond.
    var clipRange: ClosedRange<Int64>? {
        guard startMS < endMS else { return nil }
        return startMS...(endMS - 1)
    }
}

public struct HUDActionItem: Sendable, Equatable {
    public let action: HUDAction
    public let title: String
    public let enabled: Bool
}

public struct HUDChange: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let query = HUDChange(rawValue: 1 << 0)
    public static let filters = HUDChange(rawValue: 1 << 1)
    public static let results = HUDChange(rawValue: 1 << 2)
    public static let selection = HUDChange(rawValue: 1 << 3)
    public static let frame = HUDChange(rawValue: 1 << 4)
    public static let context = HUDChange(rawValue: 1 << 5)
    public static let timeline = HUDChange(rawValue: 1 << 6)
    public static let playhead = HUDChange(rawValue: 1 << 7)
    public static let meeting = HUDChange(rawValue: 1 << 8)
    public static let playback = HUDChange(rawValue: 1 << 9)
    public static let toast = HUDChange(rawValue: 1 << 10)
    public static let actions = HUDChange(rawValue: 1 << 11)
    public static let skim = HUDChange(rawValue: 1 << 12)
    public static let layout = HUDChange(rawValue: 1 << 13)
    public static let timePanel = HUDChange(rawValue: 1 << 14)
    static let speakerPreviews = HUDChange(rawValue: 1 << 15)
    public static let all = HUDChange(rawValue: (1 << 16) - 1)
}

/// What the pointer hovers over on the timeline. It describes the moment a click would open.
public struct SkimPreview: Sendable {
    public let timeMS: Int64
    public var appName = ""
    public var title = ""
    public var image: CGImage?
    /// The picture is the keyframe before the moment, not the moment itself.
    public var approximate = false
    /// The pointer is inside a recorded capture gap.
    public var captureOff = false
    var momentID: Int64?
}

public struct WordRef: Sendable, Equatable {
    public let chunk, word: Int
}

/// All HUD state and behavior, with no view code. Async work never writes state directly: each
/// request takes a ticket from one monotonic `generation`, and a completion applies only while
/// its ticket is still the newest of its kind. Search results can therefore never replace a
/// newer query, and a decode can never replace a newer selection.
@MainActor
public final class HUDViewModel {
    static let radius = 90
    static let languageTitles: [MeetingLanguageMode: String] = [
        .auto: "Auto EN/HE", .he: "Hebrew / Hebrish", .en: "English",
    ]

    // MARK: Dependencies

    private let data: any HUDDataSource
    private let capture: any HUDCaptureControlling
    private let engine: ScrubEngine
    private let companionEngine: ScrubEngine
    public var pasteboard = NSPasteboard.general
    public var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    public var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    public var makePlayer: (@MainActor (URL) throws -> any AudioTrackPlayer)?
    public var now: () -> Int64 = { Int64(Date.now.timeIntervalSince1970 * 1000) }
    public var onChange: ((HUDChange) -> Void)?
    /// The flag says whether the app that was in front should get focus back.
    public var onDismiss: ((Bool) -> Void)?
    public var onMeetingLanguage: ((MeetingLanguageMode) -> Void)?
    var onExportClip: (() -> Void)?

    // MARK: State

    public private(set) var query = ""
    private var fromSelection = false
    public private(set) var mode = SearchMode.substring
    public private(set) var source = SourceFilter.all
    public private(set) var language = LanguageFilter.all
    public private(set) var timeRange = TimeRangeFilter.any
    public private(set) var timeRangeBounds: ClosedRange<Int64>?
    public private(set) var timeRangeSummary: TimeRangeSummary?
    public private(set) var timePanelMode: HUDTimePanelMode?
    public private(set) var results: [HUDResult] = []
    public private(set) var selectedResult: Int?
    public private(set) var isSearching = false
    public private(set) var searchFailed = false
    public private(set) var deadlineReached = false
    /// True once ↑/↓ or the timeline moved the selection. ←/→ and Space then drive the
    /// viewer instead of the text caret, until the next edit.
    public private(set) var browsing = false

    public private(set) var moments: [Moment] = []
    public private(set) var momentIndex: Int?
    public private(set) var currentMoment: Moment? {
        didSet {
            if currentMoment?.id != oldValue?.id { resetScreenText(viewport: textDetail.viewport) }
        }
    }
    public private(set) var display: FrameDisplay?
    public private(set) var context: FrameContext?
    public private(set) var companionMoment: Moment?
    public private(set) var companionDisplay: FrameDisplay?
    public private(set) var companionContext: FrameContext?
    private var lastPrimaryDisplay: FrameDisplay?
    private var lastPrimaryContext: FrameContext?
    public private(set) var overlay = HistoricalFrameView.Overlay()
    public private(set) var selectedLine: Int?
    public private(set) var selectedLines: [Int] = []
    /// Optional on-demand selectable bilingual text panel (hidden by default so the screenshot gets full height).
    public private(set) var showTextInspector = false
    /// Set while the playhead rests inside a recorded capture gap.
    public private(set) var captureOff: String?
    var insideScreenRemoval: Bool { captureOff == TimelineGap.removedLabel }

    public private(set) var timeline: TimelineData?
    public private(set) var playheadMS: Int64 = 0
    /// False when the playhead follows playback, where gliding would lag behind the audio.
    public private(set) var playheadAnimated = true
    /// Seconds of history the strip should show. Set by "Jump to Surrounding Timeline".
    public private(set) var timelineSpan: Double?

    public private(set) var meeting: MeetingDetail? {
        didSet { loadSpeakerPreviews() }
    }
    private(set) var speakerPreviews: [Int64: ZoomSpeakerPreview] = [:]
    private var speakerPreviewTask: Task<Void, Never>?
    public private(set) var playback: MeetingPlaybackController?
    public private(set) var isScreenPlaying = false
    public private(set) var screenPlaybackRate: Float = 1.0
    public private(set) var activeWord: WordRef?
    public private(set) var selectedChunk: Int?
    public private(set) var lastSync: SyncTarget?
    public var meetingLanguage = MeetingLanguageMode.auto
    public private(set) var transcribingMeetingID: Int64?
    public private(set) var layoutMode = HUDLayoutMode.split
    public private(set) var meetingVisualSource = HUDMeetingVisualSource.both
    public private(set) var sidebarCollapsed = false
    public private(set) var isFullScreen = false
    public private(set) var hideShortClips = true

    public private(set) var toast: String?
    /// The toast reports something that worked. Refusals and dead ends are false.
    public private(set) var toastSucceeded = false
    public private(set) var skimPreview: SkimPreview?
    public private(set) var actions: [HUDActionItem]?
    public private(set) var selectedAction = 0
    public private(set) var lastCopy: CopyOutcome?

    // MARK: Generations

    /// Bumped by every keystroke, filter change, selection and scrub event.
    public private(set) var generation: UInt64 = 0
    private var searchTicket: UInt64 = 0
    private var navigationTicket: UInt64 = 0
    private var linkNavigationTicket: UInt64?
    private var frameTicket: UInt64 = 0
    private var companionTicket: UInt64 = 0
    private var meetingTicket: UInt64 = 0

    private var matcher = QueryMatcher("")
    private var nextCursor: String?
    private var reachedStart = true
    private var reachedEnd = true
    private var wanted: (anchor: MomentAnchor, direction: Int, ticket: UInt64)?
    private var contexts: [Int64: FrameContext] = [:]
    private var contextOrder: [Int64] = []
    private var inspectedCrops: [Int64: Set<CGRect>] = [:]
    private var timelineWanted: ClosedRange<Int64>?
    private var timelineStale = false
    private var following = true
    private var skimWanted: Int64?

    // Internal so tests can await exactly the work they started.
    var searchTask, moreTask, windowTask, extendTask, contextTask, timelineTask: Task<Void, Never>?
    var meetingTask, languageTask, copyTask, toastTask, staleTask, skimTask, transcribeTask: Task<Void, Never>?
    var screenPlayTask: Task<Void, Never>?
    var screenPlayProbeTask: Task<Void, Never>?
    var liveOCRTask: Task<Void, Never>?
    private var textDetail = ScreenTextDetail()
    var isSelectingScreenText: () -> Bool = { false }
    var companionTask: Task<Void, Never>?
    var rangeSummaryTask: Task<Void, Never>?

    public init(data: any HUDDataSource, capture: any HUDCaptureControlling, engine: ScrubEngine? = nil) {
        self.data = data
        self.capture = capture
        let sources = ScrubEngine.Sources(data: data, frames: capture.liveFrames)
        self.engine = engine ?? ScrubEngine(sources: sources)
        self.companionEngine = ScrubEngine(sources: sources, settle: .milliseconds(30))
        self.engine.onDisplay = { [weak self] display, generation in self?.receive(display, generation) }
        self.companionEngine.onDisplay = { [weak self] display, generation in
            self?.receiveCompanion(display, generation)
        }
    }

    private func bump() -> UInt64 {
        generation &+= 1
        return generation
    }

    private func notify(_ change: HUDChange) { onChange?(change) }

    // MARK: Lifecycle

    /// Runs on every show. The live edge appears before any query or decode.
    public func activate() {
        closeMeeting()
        actions = nil
        timePanelMode = nil
        timeRange = .any
        timeRangeBounds = nil
        timeRangeSummary = nil
        rangeSummaryTask?.cancel()
        rangeSummaryTask = nil
        browsing = false
        isFullScreen = false
        query = ""
        fromSelection = false
        timelineSpan = nil
        timelineStale = true
        contexts.removeAll()
        contextOrder.removeAll()
        inspectedCrops.removeAll()
        showLiveEdge()
        runSearch()
        notify(.all)
    }

    public func deactivate() {
        let ticket = bump()
        (searchTicket, navigationTicket, frameTicket) = (ticket, ticket, ticket)
        for task in [
            searchTask, moreTask, windowTask, extendTask, contextTask, timelineTask, meetingTask, languageTask,
            copyTask, staleTask, transcribeTask, companionTask, rangeSummaryTask,
        ] {
            task?.cancel()
        }
        (windowTask, extendTask, contextTask, timelineTask, meetingTask, languageTask, transcribeTask, companionTask) =
            (nil, nil, nil, nil, nil, nil, nil, nil)
        rangeSummaryTask = nil
        companionEngine.cancel()
        clearCompanion()
        transcribingMeetingID = nil
        wanted = nil
        timelineWanted = nil
        skim(to: nil)
        engine.cancel()
        stopScreenPlayback()
        resetScreenText()
        Task { [data] in await data.releaseLiveOCR() }
        closeMeeting()
        toastTask?.cancel()
        toast = nil
        actions = nil
        timePanelMode = nil
        isFullScreen = false
    }

    func prepareForScreenRemoval() {
        stopScreenPlayback()
        playback?.pause()
        copyTask?.cancel()
        resetScreenText()
        engine.cancel()
        companionEngine.cancel()
        skim(to: nil)
    }

    /// A cut can also replace files and segment IDs on either side. Invalidate
    /// every loaded window, not just the selected frame. Keep the user's query.
    func screensRemoved(_ range: Range<Int64>, reload: Bool) {
        deactivate()
        engine.purgeDecodedScreens()
        companionEngine.purgeDecodedScreens()
        currentMoment = nil
        momentIndex = nil
        display = nil
        context = nil
        lastPrimaryDisplay = nil
        lastPrimaryContext = nil
        captureOff = nil
        moments.removeAll()
        contexts.removeAll()
        contextOrder.removeAll()
        inspectedCrops.removeAll()
        selectedLine = nil
        selectedLines = []
        overlay = HistoricalFrameView.Overlay()
        lastCopy = nil
        timeline = nil
        timelineStale = true
        timeRange = .any
        timeRangeBounds = nil
        timeRangeSummary = nil
        timelineSpan = nil
        results = []
        selectedResult = nil
        nextCursor = nil
        isSearching = false
        playheadAnimated = false
        playheadMS = range.upperBound
        notify(reload ? .all : HUDChange.all.subtracting(.playhead))
        if reload {
            runSearch()
            jump(toTime: range.upperBound)
        }
    }

    private func showLiveEdge() {
        guard let live = capture.liveFrames.latest, let image = try? live.pixels.cgImage() else { return }
        frameTicket = bump()
        let moment = Moment(id: live.id, timeMS: live.frame.timeMS)
        moments = [moment]
        momentIndex = 0
        // Only the ring is known yet. The window load that follows fills in history.
        (reachedStart, reachedEnd) = (false, false)
        currentMoment = moment
        captureOff = nil
        context = nil
        selectedLine = nil
        selectedLines = []
        display = FrameDisplay(frameID: live.id, image: image, fidelity: .exact)
        playheadMS = moment.timeMS
        refreshOverlay()
        loadCompanion(at: moment.timeMS)
    }

    // MARK: Query and filters

    var isLinkQuery: Bool {
        guard !fromSelection else { return false }
        let prefix = query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(14).lowercased()
        return prefix.hasPrefix("recalld://") || prefix.hasPrefix("recalld-dev://")
    }

    public func setQuery(_ text: String) {
        guard text != query || fromSelection else { return }
        fromSelection = false
        query = text
        browsing = false
        runSearch()
        notify(.query)
    }

    /// Reveal the results in a single search and keep the inspected frame in place
    /// until the user chooses another occurrence.
    func findEverywhere(_ selection: String) -> Bool {
        let terms = selection.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return false }
        let text = terms.joined(separator: " ")
        guard terms.count <= 64, text.utf8.count <= 8192 else {
            showToast("Select a shorter phrase (up to 64 words and 8 KB)")
            return false
        }
        stopScreenPlayback()
        playback?.pause()
        isFullScreen = false
        sidebarCollapsed = false
        browsing = false
        mode = .substring
        source = .all
        language = .all
        timePanelMode = nil
        if timeRange != .any { timelineSpan = nil }
        timeRange = .any
        timeRangeBounds = nil
        rangeSummaryTask?.cancel()
        rangeSummaryTask = nil
        timeRangeSummary = nil
        query = text
        fromSelection = true
        runSearch()
        navigationTicket = searchTicket
        notify([.query, .filters, .layout, .timeline, .timePanel])
        return true
    }

    public func setMode(_ next: SearchMode) {
        guard next != mode else { return }
        mode = next
        runSearch()
        notify(.filters)
    }

    public func setSource(_ next: SourceFilter) {
        guard next != source else { return }
        source = next
        let preserveTime = currentMoment != nil || captureOff != nil || playheadMS > 0
        let preservedMS = playheadMS
        if next == .screen {
            let wasCallOnly = meetingVisualSource == .callWindow
            closeMeeting()
            if preserveTime && wasCallOnly {
                jump(to: .time(preservedMS))
            }
        }
        runSearch()
        if preserveTime {
            // Keep the time point the user chose instead of jumping to the newest list item.
            navigationTicket = bump()
            if next == .meetings, meeting == nil, let hit = timeline?.meeting(at: preservedMS, nowMS: now()) {
                openMeeting(hit.id, chunkID: nil, timeMS: preservedMS)
            }
        }
        notify(.filters)
    }

    public func setLanguage(_ next: LanguageFilter) {
        guard next != language else { return }
        language = next
        runSearch()
        notify(.filters)
    }

    public var resolvedTimeRange: ClosedRange<Int64>? {
        timeRangeBounds ?? timeRange.resolvedBounds(nowMS: now())
    }

    public var canStepTimeRangeForward: Bool {
        guard let bounds = resolvedTimeRange else { return false }
        return bounds.upperBound < now() - 5_000
    }

    public func fetchRangeSummary(_ range: ClosedRange<Int64>) async -> TimeRangeSummary {
        (try? await data.rangeSummary(range)) ?? TimeRangeSummary()
    }

    public func applyTimeCommand(_ command: TimeCommand) {
        switch command {
        case .range(let filter): setTimeRange(filter)
        case .instant(let timeMS): jumpToSpecificTime(timeMS)
        }
    }

    /// Shifts the active narrowed duration backward (`-1`) or forward (`+1`) by one full window.
    public func stepTimeRange(_ delta: Int) {
        guard timeRange.isActive, delta != 0 else { return }
        let shifted = timeRange.shifted(byWindows: delta, nowMS: now())
        setTimeRange(shifted)
    }

    /// Doubles the active duration symmetrically around its center (Grafana-style 2× zoom out).
    public func zoomOutTimeRange() {
        guard timeRange.isActive else { return }
        setTimeRange(timeRange.zoomedOut(nowMS: now()))
    }

    public func openTimePanel(_ mode: HUDTimePanelMode) {
        if actions != nil {
            actions = nil
            notify(.actions)
        }
        guard timePanelMode != mode else { return }
        timePanelMode = mode
        notify(.timePanel)
    }

    public func closeTimePanel() {
        guard timePanelMode != nil else { return }
        timePanelMode = nil
        notify(.timePanel)
    }

    public func toggleTimePanel(_ mode: HUDTimePanelMode) {
        if timePanelMode == mode {
            closeTimePanel()
        } else {
            openTimePanel(mode)
        }
    }

    /// Narrows (or resets) the duration window for search results, recent clips, and timeline framing.
    func selectTimelineRange(_ range: ClosedRange<Int64>) {
        stopScreenPlayback()
        playback?.pause()
        if sidebarCollapsed { toggleSidebar() }
        setTimeRange(.custom(startMS: range.lowerBound, endMS: range.upperBound))
    }

    public func setTimeRange(_ next: TimeRangeFilter) {
        let wasPanelOpen = timePanelMode != nil
        timePanelMode = nil
        let currentNow = now()
        let nextBounds = next.resolvedBounds(nowMS: currentNow)
        // Re-applying a relative preset like `.last30Minutes` refreshes its bounds to the current instant.
        if next == .any && timeRange == .any {
            if wasPanelOpen { notify(.timePanel) }
            return
        }
        timeRange = next
        timeRangeBounds = nextBounds
        rangeSummaryTask?.cancel()
        rangeSummaryTask = nil
        timeRangeSummary = nil

        if let bounds = nextBounds {
            let durationSeconds = Double(max(60_000, bounds.upperBound - bounds.lowerBound)) / 1000.0
            // Playhead sits at center of the strip; 2.15× duration guarantees the ENTIRE narrowed
            // window [start, end] fits visibly on screen even when playhead is at `end` (now).
            timelineSpan = min(90 * 86_400, max(60, durationSeconds * 2.15))
            // Proactively load timeline metadata covering the narrowed range.
            let pad = max(60_000, (bounds.upperBound - bounds.lowerBound) / 4)
            timelineVisible((bounds.lowerBound - pad)...(bounds.upperBound + pad))
            let ticket = bump()
            rangeSummaryTask = Task { [weak self, data] in
                let summary = (try? await data.rangeSummary(bounds)) ?? TimeRangeSummary()
                guard let self, !Task.isCancelled, self.timeRangeBounds == bounds else { return }
                self.timeRangeSummary = summary
                self.rangeSummaryTask = nil
                _ = ticket
                self.notify(.filters)
            }
            let spanLabel = TimeRangeFilter.compactSpanLabel(
                startMS: bounds.lowerBound, endMS: bounds.upperBound, nowMS: currentNow)
            let prefix = next.presetTitle == "Custom" ? spanLabel : "\(next.presetTitle) · \(spanLabel)"
            showToast("Filtered to \(prefix)", succeeded: true)
        } else {
            timelineSpan = nil
            showToast("Showing all time", succeeded: true)
        }
        runSearch()
        var changes: HUDChange = [.filters, .timeline]
        if wasPanelOpen { changes.insert(.timePanel) }
        notify(changes)
    }

    /// Jumps the playhead and viewer directly to a specific historical date/time.
    public func jumpToSpecificTime(_ rawTimeMS: Int64) {
        let currentNow = now()
        var timeMS = min(currentNow, rawTimeMS)
        if let archiveBounds = timeline?.bounds {
            timeMS = min(archiveBounds.upperBound, max(archiveBounds.lowerBound, timeMS))
        }
        let wasPanelOpen = timePanelMode != nil
        timePanelMode = nil
        stopScreenPlayback()
        var changes: HUDChange = [.playhead]
        if wasPanelOpen { changes.insert(.timePanel) }
        // If the target time lies outside an active narrowed duration, lift the duration filter
        // so the sidebar and timeline stay coherent with where the user asked to look.
        if let bounds = resolvedTimeRange, !bounds.contains(timeMS) {
            timeRange = .any
            timeRangeBounds = nil
            timeRangeSummary = nil
            rangeSummaryTask?.cancel()
            rangeSummaryTask = nil
            timelineSpan = nil
            runSearch()
            changes.formUnion([.filters, .timeline])
        }
        if let open = meeting, !(open.startMS...open.endMS).contains(timeMS) {
            closeMeeting()
        }
        jump(toTime: timeMS)
        if meeting == nil, source != .screen, let hit = timeline?.meeting(at: timeMS, nowMS: currentNow) {
            openMeeting(hit.id, chunkID: nil, timeMS: timeMS)
        }
        let nowDate = Date(timeIntervalSince1970: Double(currentNow) / 1000)
        showToast("Jumped to \(HUDTheme.stamp(timeMS, now: nowDate))", succeeded: true)
        notify(changes)
    }

    /// Returns true for recent meeting clips shorter than 30 seconds when short-clip hiding is enabled.
    private func isShortClip(_ result: HUDResult) -> Bool {
        guard query.isEmpty, case .meeting = result.kind, let duration = result.durationMS else { return false }
        return duration > 0 && duration < 30_000
    }

    /// Indices into `results` currently shown in the left rail.
    public var visibleResultIndices: [Int] {
        guard hideShortClips, query.isEmpty else { return Array(results.indices) }
        return results.indices.filter { !isShortClip(results[$0]) }
    }

    /// How many short (<30s) meeting clips are hidden by the left-rail toggle.
    public var hiddenShortClipCount: Int {
        guard query.isEmpty else { return 0 }
        return results.count(where: isShortClip)
    }

    public func setHideShortClips(_ hide: Bool) {
        guard hide != hideShortClips else { return }
        hideShortClips = hide
        notify([.results, .selection])
    }

    public func setLayoutMode(_ next: HUDLayoutMode) {
        guard next != layoutMode else { return }
        layoutMode = next
        notify(.layout)
    }

    public func setMeetingVisualSource(_ next: HUDMeetingVisualSource) {
        guard next != meetingVisualSource else { return }
        if next == .callWindow, !hasCompanionWindow { return }
        let wasCallWindow = meetingVisualSource == .callWindow
        if !wasCallWindow, next == .callWindow {
            lastPrimaryDisplay = display
            lastPrimaryContext = context
        }
        meetingVisualSource = next
        if next == .callWindow {
            if let moment = callWindowMoment(at: playheadMS) {
                jump(to: .frame(moment.id))
            } else if let companion = companionMoment {
                jump(to: .frame(companion.id))
            }
        } else {
            if wasCallWindow {
                // `moments` currently holds `call_window` frames; clear it so `.time(playheadMS)`
                // reloads the foreground `display` frame window instead of reusing the call still.
                moments = []
                momentIndex = nil
            }
            jump(to: .time(playheadMS))
            loadCompanion(at: playheadMS)
        }
        notify([.layout, .meeting, .frame, .context])
    }

    private func callWindowMoment(at timeMS: Int64) -> MeetingVisualMoment? {
        guard let list = meeting?.callWindowMoments, !list.isEmpty else { return nil }
        return list.last { $0.timeMS <= timeMS } ?? list.first
    }

    private static func canonicalBundle(_ bundle: String) -> String {
        KnownApps.canonicalBundle(bundle)
    }

    private var companionMatchesForegroundWindow: Bool {
        guard let fg = context, let bg = companionContext,
            !fg.bundleID.isEmpty, !bg.bundleID.isEmpty,
            Self.canonicalBundle(fg.bundleID) == Self.canonicalBundle(bg.bundleID)
        else { return false }
        let fgTitle = fg.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bgTitle = bg.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return !fgTitle.isEmpty && fgTitle.caseInsensitiveCompare(bgTitle) == .orderedSame
    }

    /// True when a background meeting window exists at the current moment and is distinct from
    /// the foreground window, so the HUD can show the Both / My Screen / Call Window selector.
    public var hasCompanionWindow: Bool {
        if let meeting, !meeting.callWindowMoments.isEmpty { return true }
        guard let companion = companionMoment else { return false }
        if meetingVisualSource == .callWindow { return true }
        guard companion.id != currentMoment?.id else { return false }
        return !companionMatchesForegroundWindow
    }

    /// True when the HUD stage should render BOTH the foreground screen and the background
    /// meeting window side-by-side (or stacked in narrow split panes).
    public var showsDualWindows: Bool {
        guard captureOff == nil || insideScreenRemoval, meetingVisualSource == .both, let companion = companionMoment,
            companion.id != currentMoment?.id
        else { return false }
        return !companionMatchesForegroundWindow
    }

    public var companionPixelSize: CGSize {
        if let ctx = companionContext, ctx.frameID == companionMoment?.id, ctx.pixelWidth > 0, ctx.pixelHeight > 0 {
            return CGSize(width: ctx.pixelWidth, height: ctx.pixelHeight)
        }
        return companionDisplay?.image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
    }

    /// Preview metadata for the floating Picture-in-Picture switcher card shown when focusing a
    /// single window (`My Screen` or `Call Window`) while the other window is also available.
    public var otherPanePreview: (image: CGImage?, label: String, target: HUDMeetingVisualSource)? {
        guard captureOff == nil, hasCompanionWindow, !showsDualWindows else { return nil }
        switch meetingVisualSource {
        case .both:
            return nil
        case .myScreen:
            guard let img = companionDisplay?.image else { return nil }
            let app = companionContext?.appName ?? "Call Window"
            return (img, app.isEmpty ? "Call Window" : app, .callWindow)
        case .callWindow:
            let img = lastPrimaryDisplay?.image
            let app = lastPrimaryContext?.appName ?? "My Screen"
            return (img, app.isEmpty ? "My Screen" : "My Screen · \(app)", .myScreen)
        }
    }

    private func clearCompanion() {
        companionTicket = bump()
        companionTask?.cancel()
        companionTask = nil
        companionEngine.cancel()
        let hadAny = companionMoment != nil || companionDisplay != nil || companionContext != nil
        companionMoment = nil
        companionDisplay = nil
        companionContext = nil
        lastPrimaryDisplay = nil
        lastPrimaryContext = nil
        if hadAny { notify([.frame, .context, .layout]) }
    }

    private func loadCompanion(at timeMS: Int64) {
        guard captureOff == nil || insideScreenRemoval else {
            clearCompanion()
            return
        }
        let ticket = bump()
        companionTicket = ticket
        companionTask?.cancel()
        let maxAge: Int64 =
            if let meeting, (meeting.startMS...meeting.endMS).contains(timeMS) {
                max(300_000, timeMS - meeting.startMS + 30_000)
            } else {
                120_000
            }
        companionTask = Task { [weak self, data] in
            let found = try? await data.companionBackgroundMoment(at: timeMS, maxAgeMS: maxAge)
            guard let self, !Task.isCancelled, self.companionTicket == ticket else { return }
            guard let found else {
                self.companionTask = nil
                self.companionEngine.cancel()
                if self.companionMoment != nil || self.companionDisplay != nil || self.companionContext != nil {
                    self.companionMoment = nil
                    self.companionDisplay = nil
                    self.companionContext = nil
                    self.notify([.frame, .context, .layout])
                }
                return
            }
            let sameMoment = self.companionMoment?.id == found.id
            self.companionMoment = found
            if !sameMoment || self.companionDisplay?.frameID != found.id {
                self.companionEngine.show(found, generation: ticket, direction: 0)
            }
            if let cached = self.contexts[found.id] {
                self.companionContext = cached
            } else {
                let loaded = try? await data.context(frameID: found.id)
                guard !Task.isCancelled, self.companionTicket == ticket else { return }
                if let loaded, !loaded.texts.isEmpty { self.remember(loaded) }
                self.companionContext = loaded
            }
            self.companionTask = nil
            self.notify([.frame, .context, .layout])
        }
    }

    private func receiveCompanion(_ next: FrameDisplay, _ generation: UInt64) {
        guard generation == companionTicket, next.frameID == companionMoment?.id else { return }
        if next.image == nil, let shown = companionDisplay, shown.frameID == next.frameID, shown.image != nil {
            return
        }
        companionDisplay = next
        notify([.frame, .layout])
    }

    public func toggleSidebar() {
        sidebarCollapsed.toggle()
        notify(.layout)
    }

    public func setFullScreen(_ value: Bool) {
        guard value != isFullScreen else { return }
        isFullScreen = value
        notify(.layout)
    }

    public func toggleFullScreen() {
        setFullScreen(!isFullScreen)
    }

    public func toggleTextInspector() {
        setTextInspector(!showTextInspector)
    }

    public func setTextInspector(_ visible: Bool) {
        guard visible != showTextInspector else { return }
        showTextInspector = visible
        notify(.layout)
        inspectViewport(textDetail.viewport)
    }

    private var searchRequest: SearchRequest {
        var request = SearchRequest(
            query: query, mode: mode, source: source, language: language, timeRange: resolvedTimeRange)
        request.fromSelection = fromSelection
        return request
    }

    private func runSearch() {
        let ticket = bump()
        searchTicket = ticket
        searchTask?.cancel()
        moreTask?.cancel()
        moreTask = nil
        if isLinkQuery {
            // A pasted local link is an explicit navigation command on Return. Never let a
            // substring search move the player before the user accepts it.
            navigationTicket = ticket
            finishSearch(.success(SearchPage()), ticket: ticket)
            return
        }
        let request = searchRequest
        matcher = QueryMatcher(query, mode: mode)
        // Highlights on the frame already showing follow the query at once.
        refreshOverlay()
        isSearching = true
        searchTask = Task { [weak self, data] in
            let outcome: Result<SearchPage, any Error>
            do {
                if request.query.allSatisfy(\.isWhitespace) {
                    let recentLimit = request.timeRange != nil ? 250 : 40
                    outcome = .success(
                        SearchPage(
                            results: try await data.recent(
                                source: request.source, timeRange: request.timeRange, limit: recentLimit)))
                } else {
                    outcome = .success(try await data.search(request, cursor: nil))
                }
            } catch { outcome = .failure(error) }
            self?.finishSearch(outcome, ticket: ticket)
        }
    }

    private func finishSearch(_ outcome: Result<SearchPage, any Error>, ticket: UInt64) {
        // A newer keystroke owns the list.
        guard ticket == searchTicket else { return }
        isSearching = false
        let page = (try? outcome.get()) ?? SearchPage()
        if case .failure = outcome { searchFailed = true } else { searchFailed = false }
        results = page.results
        nextCursor = page.nextCursor
        deadlineReached = page.deadlineReached
        selectedResult = nil
        // A scrub or selection made after this search began is newer than its answer:
        // the list fills in, the viewer stays where the user put it.
        if navigationTicket < ticket, !results.isEmpty {
            select(visibleResultIndices.first ?? 0)
        } else if navigationTicket < ticket, results.isEmpty, let bounds = resolvedTimeRange,
            !bounds.contains(playheadMS)
        {
            // Even when a narrowed duration has no matching rail items, center the timeline on it.
            playheadAnimated = true
            playheadMS = bounds.upperBound
            notify(.playhead)
        } else if !results.isEmpty {
            selectedResult = matchingResultIndex(
                for: playheadMS, momentID: currentMoment?.id, meetingID: meeting?.id)
            if source == .meetings, navigationTicket != linkNavigationTicket, meeting == nil, let idx = selectedResult,
                case .meeting(let id, _) = results[idx].kind
            {
                openMeeting(id, chunkID: nil, timeMS: playheadMS)
            }
        }
        notify([.results, .selection, .frame])
    }

    private func matchingResultIndex(for timeMS: Int64, momentID: Int64?, meetingID: Int64?) -> Int? {
        for idx in visibleResultIndices {
            let result = results[idx]
            switch result.kind {
            case .meeting(let id, _):
                if let meetingID, id == meetingID { return idx }
                if let duration = result.durationMS, (result.timeMS...(result.timeMS + duration)).contains(timeMS) {
                    return idx
                }
            case .screen(let frameID):
                if let momentID, frameID == momentID { return idx }
                if let duration = result.durationMS,
                    ((result.timeMS - duration)...result.timeMS).contains(timeMS)
                {
                    return idx
                }
            }
        }
        return nil
    }

    private func loadMore() {
        guard let cursor = nextCursor, moreTask == nil else { return }
        let ticket = searchTicket
        let request = searchRequest
        moreTask = Task { [weak self, data] in
            let page = try? await data.search(request, cursor: cursor)
            guard let self, ticket == self.searchTicket else { return }
            self.moreTask = nil
            guard let page else { return }
            let known = Set(self.results.map(\.id))
            self.results += page.results.filter { !known.contains($0.id) }
            self.nextCursor = page.nextCursor
            self.notify(.results)
        }
    }

    // MARK: Selection

    /// A click on a result row.
    public func selectResult(_ index: Int) {
        guard results.indices.contains(index) else { return }
        navigationTicket = bump()
        browsing = true
        select(index)
        notify([.selection, .frame])
    }

    private func moveSelection(_ delta: Int) {
        let visible = visibleResultIndices
        guard !visible.isEmpty else { return }
        let position = selectedResult.flatMap { visible.firstIndex(of: $0) } ?? (delta > 0 ? -1 : visible.count)
        let nextPos = min(visible.count - 1, max(0, position + delta))
        let next = visible[nextPos]
        guard next != selectedResult else { return }
        navigationTicket = bump()
        browsing = true
        select(next)
        notify([.selection, .frame])
    }

    private func select(_ index: Int) {
        selectedResult = index
        let result = results[index]
        switch result.kind {
        case .screen(let frameID):
            closeMeeting()
            jump(to: .frame(frameID))
            if let hit = timeline?.meeting(at: result.timeMS, nowMS: now()) {
                openMeeting(hit.id, chunkID: nil, timeMS: result.timeMS)
            }
        case .meeting(let meetingID, let chunkID):
            openMeeting(meetingID, chunkID: chunkID, timeMS: result.timeMS)
        }
        if index >= results.count - 8 { loadMore() }
    }

    // MARK: Moments

    private func jump(to anchor: MomentAnchor, direction: Int = 0) {
        frameTicket = bump()
        playheadAnimated = true
        // A moment inside the loaded window is shown at once, with no read.
        var loaded: (index: Int, instant: Int64?)?
        switch anchor {
        case .frame(let id): loaded = moments.firstIndex { $0.id == id }.map { ($0, nil) }
        case .time(let time): loaded = index(at: time).map { ($0, time) }
        case .latest: break
        }
        guard let loaded else { return request(anchor, direction: direction) }
        present(loaded.index, direction: direction, instant: loaded.instant)
        notify([.frame, .context, .playhead])
    }

    /// One window read at a time. Anything asked for meanwhile replaces what is waiting, so a
    /// fast scrub across days issues a handful of reads, not one per display refresh.
    private func request(_ anchor: MomentAnchor, direction: Int) {
        wanted = (anchor, direction, frameTicket)
        withdraw()
        if windowTask == nil { pumpWindow() }
    }

    /// The moment asked for is not loaded yet, so what is on screen belongs to another
    /// instant. Its text and actions are withdrawn at once. Its picture may stay for a short
    /// grace, which avoids a strobe, and is then marked as a stand-in.
    private func withdraw() {
        guard currentMoment != nil || context != nil else { return }
        currentMoment = nil
        context = nil
        selectedLine = nil
        refreshOverlay()
        staleTask?.cancel()
        staleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self, !Task.isCancelled, self.currentMoment == nil, let shown = self.display,
                shown.image != nil, shown.fidelity != .approximate
            else { return }
            self.display = FrameDisplay(
                frameID: shown.frameID, image: shown.image, fidelity: .approximate, note: .seeking)
            self.notify(.frame)
        }
        notify([.frame, .context])
    }

    private func pumpWindow() {
        guard let next = wanted else { return }
        wanted = nil
        // Something newer was shown without a read. The waiting request is void.
        guard next.ticket == frameTicket else { return }
        windowTask = Task { [weak self, data] in
            let window = (try? await data.moments(around: next.anchor, radius: Self.radius)) ?? MomentWindow()
            guard let self, !Task.isCancelled else { return }
            self.windowTask = nil
            if next.ticket == self.frameTicket {
                self.adopt(window, anchor: next.anchor, direction: next.direction)
            }
            self.pumpWindow()
        }
    }

    private func adopt(_ window: MomentWindow, anchor: MomentAnchor, direction: Int) {
        moments = window.moments
        (reachedStart, reachedEnd) = (window.reachedStart, window.reachedEnd)
        guard !moments.isEmpty else {
            momentIndex = nil
            currentMoment = nil
            context = nil
            captureOff = nil
            display = nil
            engine.cancel()
            if case .time(let time) = anchor {
                playheadMS = time
                if let gap = timeline?.gap(at: time, nowMS: now()), gap.screensRemoved {
                    captureOff = gap.displayReason
                    loadCompanion(at: time)
                }
            }
            refreshOverlay()
            return notify([.frame, .context])
        }
        var instant: Int64?
        if case .time(let time) = anchor { instant = time }
        present(window.anchorIndex ?? 0, direction: direction, instant: instant)
        notify([.frame, .context, .playhead])
    }

    /// The loaded moment on screen at an instant: the last one captured at or before it.
    /// Nil when the window does not cover the instant and must be reloaded.
    func index(at timeMS: Int64) -> Int? {
        guard let first = moments.first, let last = moments.last else { return nil }
        if timeMS < first.timeMS { return reachedStart ? 0 : nil }
        if timeMS >= last.timeMS { return reachedEnd ? moments.count - 1 : nil }
        var low = 0
        var high = moments.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if moments[middle].timeMS <= timeMS { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// Shows the frame for an instant. Inside the loaded window this reads no database.
    private func showFrame(at timeMS: Int64, direction: Int) {
        guard let index = index(at: timeMS) else {
            frameTicket = bump()
            return request(.time(timeMS), direction: direction)
        }
        let moment = moments[index]
        let off = gapReason(at: timeMS, after: moment)
        // Still inside the same frame's interval: in-flight decodes for it stay valid.
        guard moment.id != currentMoment?.id || off != captureOff else { return }
        frameTicket = bump()
        present(index, direction: direction, instant: timeMS)
        notify([.frame, .context])
    }

    private func gapReason(at timeMS: Int64, after moment: Moment) -> String? {
        guard let gap = timeline?.gap(at: timeMS, nowMS: now()) else { return nil }
        if gap.screensRemoved {
            // The meeting camera is an independent recording. Never blank its
            // retained slides while crossing a gap in the display track.
            if meetingVisualSource == .callWindow { return nil }
            return gap.displayReason
        }
        return timeMS > moment.timeMS ? gap.displayReason : nil
    }

    /// Gaps arrive with the timeline, which can load after the frame under the playhead was
    /// chosen. A gap that turns out to cover the playhead takes that frame down.
    private func recheckGap() {
        if moments.isEmpty, windowTask == nil, !insideScreenRemoval,
            let gap = timeline?.gap(at: playheadMS, nowMS: now()), gap.screensRemoved
        {
            captureOff = gap.displayReason
            loadCompanion(at: playheadMS)
            notify([.frame, .context])
            return
        }
        guard let index = index(at: playheadMS), gapReason(at: playheadMS, after: moments[index]) != captureOff
        else { return }
        frameTicket = bump()
        present(index, direction: 0, instant: playheadMS)
        notify([.frame, .context])
    }

    private func present(_ index: Int, direction: Int, instant: Int64? = nil) {
        let moment = moments[index]
        momentIndex = index
        playheadMS = instant ?? moment.timeMS
        selectedLine = nil
        selectedLines = []
        staleTask?.cancel()
        if let instant, let off = gapReason(at: instant, after: moment) {
            // A gap in the display track cannot inherit a neighboring image.
            captureOff = off
            currentMoment = nil
            context = nil
            display = nil
            engine.cancel()
            if insideScreenRemoval { loadCompanion(at: playheadMS) } else { clearCompanion() }
            return refreshOverlay()
        }
        captureOff = nil
        currentMoment = moment
        if display?.frameID != moment.id {
            // The previous frame may stay up briefly while the new one resolves, which avoids a
            // strobe on cached steps. Past a short grace it is marked as not the exact frame.
            staleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, !Task.isCancelled, self.currentMoment?.id == moment.id,
                    let shown = self.display, shown.frameID != moment.id, shown.image != nil
                else { return }
                self.display = FrameDisplay(
                    frameID: shown.frameID, image: shown.image, fidelity: .approximate, note: .seeking)
                self.refreshOverlay()
                self.notify(.frame)
            }
        }
        engine.show(moment, generation: frameTicket, direction: direction)
        loadContext(moment.id)
        if meetingVisualSource != .callWindow {
            loadCompanion(at: playheadMS)
        }
        extendWindow(around: index)
    }

    private func receive(_ next: FrameDisplay, _ generation: UInt64) {
        // A delivery for anything but the newest request is a stale decode.
        guard generation == frameTicket, next.frameID == currentMoment?.id else { return }
        // A failed full decode must not take away a preview that is already up.
        if next.image == nil, let shown = display, shown.frameID == next.frameID, shown.image != nil { return }
        staleTask?.cancel()
        display = next
        refreshOverlay()
        maybeRunOnDemandLiveOCR()
        notify(.frame)
    }

    /// Keeps frames loaded on both sides, so holding ←/→ or scrubbing rarely leaves the window.
    private func extendWindow(around index: Int) {
        let low = index < 24 && !reachedStart
        let high = index >= moments.count - 24 && !reachedEnd
        guard low || high, extendTask == nil, let id = currentMoment?.id else { return }
        extendTask = Task { [weak self, data] in
            let window = try? await data.moments(around: .frame(id), radius: Self.radius)
            guard let self, !Task.isCancelled else { return }
            self.extendTask = nil
            // Only swap in a window that still holds the frame being shown.
            guard let window, let current = self.currentMoment?.id,
                let position = window.moments.firstIndex(where: { $0.id == current })
            else { return }
            self.moments = window.moments
            self.momentIndex = position
            (self.reachedStart, self.reachedEnd) = (window.reachedStart, window.reachedEnd)
        }
    }

    /// ←/→: the previous or next captured frame.
    public func step(_ delta: Int) {
        stopScreenPlayback()
        guard let index = momentIndex, delta != 0 else { return }
        // Inside a gap nothing is shown: ← returns to the last frame before it.
        let target = captureOff == nil ? index + delta : (delta < 0 ? index : index + 1)
        guard moments.indices.contains(target) else { return }
        navigationTicket = bump()
        frameTicket = navigationTicket
        browsing = true
        playheadAnimated = true
        present(target, direction: delta.signum())
        seekPlayback(playheadMS)
        notify([.frame, .context, .playhead])
    }

    /// One call per display refresh while the timeline moves under the playhead.
    public func scrub(to timeMS: Int64, direction: Int) {
        stopScreenPlayback()
        navigationTicket = bump()
        browsing = true
        playheadMS = timeMS
        seekPlayback(timeMS)
        showFrame(at: timeMS, direction: direction)
    }

    /// A click on the timeline, or any jump to an instant. Unlike a scrub, which the strip
    /// itself drives, this moves the strip as well.
    public func jump(toTime timeMS: Int64) {
        playheadAnimated = true
        scrub(to: timeMS, direction: 0)
        notify(.playhead)
    }

    // MARK: Frame text

    private func loadContext(_ id: Int64) {
        if let cached = contexts[id] {
            context = cached
            refreshOverlay()
            maybeRunOnDemandLiveOCR()
            return
        }
        context = nil
        refreshOverlay()
        guard contextTask == nil else { return }
        contextTask = Task { [weak self, data] in
            let loaded = try? await data.context(frameID: id)
            guard let self, !Task.isCancelled else { return }
            self.contextTask = nil
            // OCR of the newest frames lands later, so only text-bearing contexts are kept.
            if let loaded, !loaded.texts.isEmpty { self.remember(loaded) }
            guard let current = self.currentMoment?.id else { return }
            if current == id {
                self.context = loaded
                self.refreshOverlay()
                self.maybeRunOnDemandLiveOCR()
                self.notify(.context)
            } else if self.contexts[current] == nil {
                self.loadContext(current)
            }
        }
    }

    private func resetScreenText(viewport: CGRect? = nil) {
        liveOCRTask?.cancel()
        liveOCRTask = nil
        textDetail = ScreenTextDetail(viewport: viewport)
        if let id = currentMoment?.id, let completed = inspectedCrops[id] {
            textDetail.completed = completed
        }
    }

    /// Keep inspecting while the drawer or zoom stays open across manual frame steps.
    func inspectViewport(_ viewport: CGRect?) {
        textDetail.viewport = viewport
        if showTextInspector || viewport != nil {
            maybeRunOnDemandLiveOCR()
        } else if !textDetail.inFlight.isEmpty {
            liveOCRTask?.cancel()
            textDetail.inFlight = []
        }
    }

    private func readSmallText(_ crops: [CGRect], image: CGImage, context: FrameContext) {
        let remaining = crops.filter { !textDetail.completed.contains($0) }
        guard remaining != textDetail.inFlight else { return }
        liveOCRTask?.cancel()
        textDetail.inFlight = remaining
        guard !remaining.isEmpty else { return }
        liveOCRTask = Task { [weak self, data] in
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.textDetail.inFlight = [] } }
            let hebrew = ScreenTextDetail.hebrewRegions(in: context)
            // Locate words across the entire viewport before loading the second
            // model. Bound the work by region count so a cold start can't drop rows.
            for source in [TextSource.visionOCR, .paddleOCRHe] {
                var observations: [Observation] = []
                for crop in remaining {
                    guard self.canInspect(context.frameID) else { return }
                    let region = CGRect(
                        x: crop.minX / CGFloat(image.width), y: crop.minY / CGFloat(image.height),
                        width: crop.width / CGFloat(image.width), height: crop.height / CGFloat(image.height))
                    if source == .paddleOCRHe && !hebrew.contains(where: { $0.intersects(region) }) { continue }
                    guard let tile = image.cropping(to: crop) else { continue }
                    let texts = await data.recognizeTextDetail(tile, source: source)
                    guard self.canInspect(context.frameID) else { return }
                    for text in texts where !text.lines.isEmpty {
                        let local = Observation(text.source, text.body, lines: text.lines)
                        observations.append(.mergingROI(local, roiRect: region, into: nil))
                    }
                }
                guard !observations.isEmpty, let latest = self.textDetail.pending ?? self.context else { continue }
                let updated = await ScreenTextDetail.adding(observations, to: latest)
                guard self.canInspect(context.frameID) else { return }
                for text in updated.texts where !text.lines.isEmpty && !text.isBorrowed {
                    guard observations.contains(where: { $0.source == text.source }),
                        !latest.texts.contains(text)
                    else { continue }
                    await self.indexInspectedText(text, in: context)
                    guard self.canInspect(context.frameID) else { return }
                }
                self.textDetail.pending = updated
                self.applyPendingScreenText()
            }
            if self.canInspect(context.frameID) {
                self.textDetail.completed.formUnion(remaining)
                if self.textDetail.pending == nil, self.contexts[context.frameID] != nil {
                    self.inspectedCrops[context.frameID] = self.textDetail.completed
                }
            }
        }
    }

    private func indexInspectedText(_ reading: FrameText, in context: FrameContext) async {
        do {
            _ = try await data.indexScreenText(reading, frameID: context.frameID, timeMS: context.timeMS)
        } catch {
            if canInspect(context.frameID) { showToast("Text is selectable, but indexing failed") }
        }
    }

    private func canInspect(_ id: Int64) -> Bool {
        !Task.isCancelled && !isScreenPlaying && playback?.isPlaying != true && currentMoment?.id == id
            && context?.frameID == id && display?.frameID == id && display?.fidelity == .exact
    }

    func applyPendingScreenText() {
        guard let ready = textDetail.pending, canInspect(ready.frameID), !isSelectingScreenText() else { return }
        textDetail.pending = nil
        if context != ready {
            context = ready
            remember(ready)
            refreshOverlay()
            notify(.context)
        }
        if !textDetail.completed.isEmpty, contexts[ready.frameID] != nil {
            inspectedCrops[ready.frameID] = textDetail.completed
        }
    }

    /// If the user is viewing a live/unindexed exact frame (e.g. captured 1s ago before
    /// `ArchiveIndexer` ran), automatically run a fast background bilingual OCR pass via the data
    /// source's cached OCR seam so Preview-style Live Text selection works immediately.
    private func maybeRunOnDemandLiveOCR() {
        guard !isScreenPlaying,
            let current = currentMoment,
            let shown = display, shown.frameID == current.id, shown.fidelity == .exact,
            let image = shown.image,
            let ctx = context, ctx.frameID == current.id
        else { return }
        if showTextInspector || textDetail.viewport != nil, playback?.isPlaying != true {
            let crops = ScreenTextDetail.crops(
                size: CGSize(width: image.width, height: image.height),
                viewport: showTextInspector ? nil : textDetail.viewport)
            if !crops.isEmpty {
                readSmallText(crops, image: image, context: ctx)
                return
            }
        }
        guard ctx.geometry == nil else { return }
        let frameID = current.id
        liveOCRTask?.cancel()
        liveOCRTask = Task { [weak self, data] in
            // Short debounce so fast arrow-key scrubbing doesn't trigger OCR on intermediate frames.
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled, self.currentMoment?.id == frameID else { return }
            let extraTexts = await data.recognizeLiveImage(image)
            guard !Task.isCancelled, self.currentMoment?.id == frameID, !extraTexts.isEmpty,
                let latestCtx = self.context, latestCtx.frameID == frameID, latestCtx.geometry == nil
            else { return }
            // Passive previews stay read-only. Explicit inspection can also recover
            // text on ordinary displays whose original OCR had no locations.
            if self.showTextInspector || self.textDetail.viewport != nil {
                for text in extraTexts where !text.lines.isEmpty && text.source != .axLite {
                    guard self.canInspect(frameID) else { return }
                    await self.indexInspectedText(text, in: latestCtx)
                    guard self.canInspect(frameID) else { return }
                }
            }
            // Older entries may have the OCR string but no character locations. Keep
            // that original body and allow the located reading to supply geometry.
            let existing = Set(latestCtx.texts.map(\.source))
            let mergedTexts = latestCtx.texts + extraTexts.filter { !$0.lines.isEmpty || !existing.contains($0.source) }
            let enriched = FrameContext(
                frameID: latestCtx.frameID, timeMS: latestCtx.timeMS, appName: latestCtx.appName,
                bundleID: latestCtx.bundleID, title: latestCtx.title, url: latestCtx.url,
                filePath: latestCtx.filePath, pixelWidth: latestCtx.pixelWidth, pixelHeight: latestCtx.pixelHeight,
                texts: mergedTexts)
            self.textDetail.pending = enriched
            self.applyPendingScreenText()
        }
    }

    private func remember(_ loaded: FrameContext) {
        if contexts.updateValue(loaded, forKey: loaded.frameID) == nil { contextOrder.append(loaded.frameID) }
        if contextOrder.count > 96 {
            let evicted = contextOrder.removeFirst()
            contexts[evicted] = nil
            inspectedCrops[evicted] = nil
        }
    }

    /// Boxes are drawn only over the frame they were recognized on, never over a stand-in.
    private func refreshOverlay() {
        var next = HistoricalFrameView.Overlay()
        if let context, context.frameID == currentMoment?.id, let shown = display, shown.frameID == context.frameID,
            shown.image != nil, shown.fidelity != .approximate, let geometry = context.geometry
        {
            let lines = geometry.lines
            next.lines = lines
            next.selected = selectedLine.flatMap { lines.indices.contains($0) ? $0 : nil }
            next.selectedLines = selectedLines.filter { lines.indices.contains($0) }
            let order = lines.indices.sorted { lines[$0].start < lines[$1].start }
            var seen = Set<Int>()
            for hit in matcher.ranges(in: geometry.body).prefix(400) {
                // First line that ends after the hit begins.
                var low = 0
                var high = order.count
                while low < high {
                    let middle = (low + high) / 2
                    let line = lines[order[middle]]
                    if Int(line.start) + Int(line.length) <= hit.lowerBound { low = middle + 1 } else { high = middle }
                }
                while low < order.count, Int(lines[order[low]].start) < hit.upperBound {
                    let index = order[low]
                    if seen.insert(index).inserted { next.matched.append(index) }
                    if let text = geometry.text(of: lines[index]),
                        let span = FrameGeometry.span(of: hit, in: lines[index], text: text)
                    {
                        next.spans.append(span)
                    }
                    low += 1
                }
            }
        }
        overlay = next
    }

    /// Capture size of the current frame, so a smaller preview occupies the same rectangle.
    public var framePixelSize: CGSize {
        if let context, context.frameID == currentMoment?.id, context.pixelWidth > 0, context.pixelHeight > 0 {
            return CGSize(width: context.pixelWidth, height: context.pixelHeight)
        }
        return display?.image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
    }

    public var frameNote: String? {
        if insideScreenRemoval { return TimelineGap.removedLabel }
        if let captureOff { return "Capture was off · \(captureOff)" }
        if moments.isEmpty, windowTask == nil { return results.isEmpty && !isSearching ? "Nothing captured yet" : nil }
        switch display?.note {
        case .seeking: return "Seeking exact frame…"
        case .recording: return "Still being written…"
        case .unavailable: return "Screenshot no longer stored"
        case nil: return nil
        }
    }

    // MARK: Copy

    private func write(_ outcome: CopyOutcome) {
        // Captured text can hold secrets. Keep it off Universal Clipboard.
        pasteboard.prepareForNewContents(with: [.currentHostOnly])
        pasteboard.setString(outcome.text, forType: .string)
        lastCopy = outcome
        showToast(outcome.label, succeeded: true)
    }

    /// Runs `body` with the text of the frame on screen, loading it first when needed. The
    /// frame must still be selected when the text arrives.
    private func withContext(_ body: @escaping @MainActor (FrameContext) -> Void) {
        guard let id = currentMoment?.id else { return showToast("Nothing to copy here") }
        if let context, context.frameID == id { return body(context) }
        copyTask?.cancel()
        copyTask = Task { [weak self, data] in
            let loaded = try? await data.context(frameID: id)
            guard let self, !Task.isCancelled, self.currentMoment?.id == id else { return }
            guard let loaded else { return self.showToast("Nothing to copy here") }
            body(loaded)
        }
    }

    /// ⌘C. The dragged multi-line selection, else the clicked line, else the line holding the
    /// match, else the whole frame. Each prefers the verbatim AX text of this frame over OCR.
    public func copy() {
        if let meeting, case .meeting = selectedResult.map({ results[$0].kind }),
            let index = selectedChunk ?? activeWord?.chunk, meeting.chunks.indices.contains(index)
        {
            return write(CopyOutcome(text: meeting.chunks[index].text, source: nil, kind: .transcript))
        }
        let line = selectedLine
        let multi = selectedLines
        let matcher = matcher
        withContext { [weak self] context in
            var outcome: CopyOutcome?
            if !multi.isEmpty, let geometry = context.geometry {
                let texts = multi.compactMap { idx -> String? in
                    guard geometry.lines.indices.contains(idx) else { return nil }
                    return CopyResolver.line(geometry.lines[idx], of: geometry, in: context)?.text
                }
                if !texts.isEmpty {
                    outcome = CopyOutcome(text: texts.joined(separator: "\n"), source: geometry.source, kind: .line)
                }
            }
            if outcome == nil, let line, let geometry = context.geometry, geometry.lines.indices.contains(line) {
                outcome = CopyResolver.line(geometry.lines[line], of: geometry, in: context)
            }
            outcome = outcome ?? CopyResolver.match(context, matcher: matcher) ?? CopyResolver.frameText(context)
            guard let outcome else { return self?.showToast("No text captured for this moment") ?? () }
            self?.write(outcome)
        }
    }

    /// A click on a line box selects it and copies it verbatim.
    public func selectLine(_ index: Int) {
        guard overlay.lines.indices.contains(index) else { return }
        selectedLine = index
        selectedLines = []
        refreshOverlay()
        notify(.frame)
        copy()
    }

    /// Dragging across multiple lines on the screenshot selects them in reading order and copies
    /// the combined English + Hebrew text immediately (preserving selection for ⌘C).
    public func selectLines(_ indices: [Int]) {
        let valid = indices.filter { overlay.lines.indices.contains($0) }
        guard !valid.isEmpty else { return }
        selectedLine = valid.count == 1 ? valid[0] : nil
        selectedLines = valid
        refreshOverlay()
        notify(.frame)
        copy()
    }

    /// Clears any active single- or multi-line highlight on the screenshot.
    public func clearLineSelection() {
        guard selectedLine != nil || !selectedLines.isEmpty else { return }
        selectedLine = nil
        selectedLines = []
        refreshOverlay()
        notify(.frame)
    }

    /// Copies arbitrary user-selected text (for example from the selectable EN/HE text drawer)
    /// to the local host pasteboard.
    public func copyCustomText(_ text: String, label: String = "Copied selection") {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        pasteboard.prepareForNewContents(with: [.currentHostOnly])
        pasteboard.setString(clean, forType: .string)
        lastCopy = CopyOutcome(text: clean, source: context?.mergedOCRText?.source, kind: .line)
        showToast(label, succeeded: true)
    }

    /// A double click copies the best text of the whole frame.
    public func copyFrameText() {
        withContext { [weak self] context in
            guard let outcome = CopyResolver.frameText(context) else {
                return self?.showToast("No text captured for this moment") ?? ()
            }
            self?.write(outcome)
        }
    }

    /// Copies a user-dragged cropped region as a crisp PNG (local host only).
    public func copyCroppedImage(_ image: CGImage) {
        copyTask?.cancel()
        copyTask = Task { [weak self] in
            guard let png = await Self.png(image) else {
                self?.showToast("Could not encode cropped PNG")
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pasteboard.prepareForNewContents(with: [.currentHostOnly])
            self.pasteboard.setData(png, forType: .png)
            self.showToast("Copied cropped PNG (\(image.width)×\(image.height))", succeeded: true)
        }
    }

    /// Copies text from a user-dragged region: prefers indexed bilingual lines inside the box
    /// and falls back to instant on-demand bilingual (English + Hebrew) OCR on the cropped pixels.
    public func copyCroppedText(image: CGImage, normalizedRect: CGRect) {
        let isFullFrameReread = normalizedRect.width >= 0.99 && normalizedRect.height >= 0.99
        if !isFullFrameReread, let context, let geom = context.geometry {
            let inside = geom.lines.compactMap { line -> String? in
                let box = CGRect(
                    x: Double(line.minX) / 65535, y: Double(line.minY) / 65535,
                    width: max(0, Double(line.maxX) - Double(line.minX)) / 65535,
                    height: max(0, Double(line.maxY) - Double(line.minY)) / 65535)
                guard normalizedRect.intersects(box) else { return nil }
                return geom.text(of: line)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            if !inside.isEmpty {
                let joined = inside.joined(separator: "\n")
                write(CopyOutcome(text: joined, source: geom.source, kind: .line))
                return
            }
        }
        showToast("Reading EN/HE region…")
        copyTask?.cancel()
        copyTask = Task { [weak self, data] in
            let extraTexts = await data.recognizeLiveImage(image)
            let resolved: (String, TextSource)
            if !extraTexts.isEmpty,
                let merged = FrameContext(frameID: 0, timeMS: 0, texts: extraTexts).mergedOCRText
            {
                resolved = (merged.body, merged.source)
            } else if let vis = try? await VisionOCREngine().recognize(image) {
                resolved = (vis.text, vis.source)
            } else {
                resolved = ("", .visionOCR)
            }
            guard let self, !Task.isCancelled else { return }
            let clean = resolved.0.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                self.showToast("No text found in selection")
                return
            }
            self.write(CopyOutcome(text: clean, source: resolved.1, kind: .line))
        }
    }

    private func copy(sources: [TextSource], missing: String) {
        withContext { [weak self] context in
            if sources == [.paddleOCRHe, .visionOCR], let merged = context.mergedOCRText {
                self?.write(CopyOutcome(text: merged.body, source: merged.source, kind: .frame))
                return
            }
            guard let text = sources.lazy.compactMap({ context.text($0) }).first else {
                return self?.showToast(missing) ?? ()
            }
            self?.write(CopyOutcome(text: text.body, source: text.source, kind: .frame))
        }
    }

    private nonisolated static func png(_ image: CGImage) async -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    private func copyImage() {
        guard let moment = currentMoment else { return showToast("No screenshot for this moment") }
        copyTask?.cancel()
        copyTask = Task { [weak self, engine] in
            var encoded: Data?
            if let image = await engine.exactImage(moment) { encoded = await Self.png(image) }
            guard let self, !Task.isCancelled, self.currentMoment?.id == moment.id else { return }
            guard let encoded else { return self.showToast("Screenshot no longer stored") }
            self.pasteboard.prepareForNewContents(with: [.currentHostOnly])
            self.pasteboard.setData(encoded, forType: .png)
            self.showToast("Copied frame image", succeeded: true)
        }
    }

    // MARK: Open

    /// Captured metadata is untrusted input. Only web links and local paths qualify.
    static func target(_ context: FrameContext) -> URL? {
        if let url = URL(string: context.url), let scheme = url.scheme?.lowercased() {
            if ["http", "https"].contains(scheme), url.host() != nil { return url }
            if scheme == "file", url.isFileURL { return url }
        }
        return context.filePath.hasPrefix("/") ? URL(fileURLWithPath: context.filePath) : nil
    }

    /// Opening an app, a binary or a shell script would run it.
    static func runs(_ file: URL) -> Bool {
        let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
        return runs(file, contentType: type)
    }

    static func runs(_ file: URL, contentType: UTType?) -> Bool {
        if let type = contentType {
            if type.conforms(to: .executable) || type.conforms(to: .shellScript) { return true }
            if !type.isDynamic { return false }
        }
        // Launch Services may be unavailable. Preserve the reveal-only behavior
        // for app bundles, shell scripts and executable files even without a UTI.
        switch file.pathExtension.lowercased() {
        case "app", "command", "tool", "sh", "bash", "zsh", "csh", "tcsh", "ksh", "fish": return true
        default:
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: file.path, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: file.path)
        }
    }

    /// ⌘Return. Reopens the page or document of the moment and leaves the HUD.
    public func openSelection() {
        guard let context, context.frameID == currentMoment?.id, let url = Self.target(context) else {
            return showToast("Nothing to reopen for this moment")
        }
        if url.isFileURL {
            guard FileManager.default.fileExists(atPath: url.path) else { return showToast("File no longer exists") }
            if Self.runs(url) {
                reveal(url)
                return onDismiss?(false) ?? ()
            }
        }
        guard open(url) else { return showToast("Could not open") }
        onDismiss?(false)
    }

    // MARK: Actions

    private func actionItems() -> [HUDActionItem] {
        let text = context.flatMap { $0.frameID == currentMoment?.id ? $0 : nil }
        let target = text.flatMap(Self.target)
        let ocr = text.map { $0.text(.paddleOCRHe) != nil || $0.text(.visionOCR) != nil } ?? false
        var items = [
            HUDActionItem(action: .copyAX, title: "Copy AX Text", enabled: text?.text(.axLite) != nil),
            HUDActionItem(action: .copyOCR, title: "Copy OCR Text", enabled: ocr),
            HUDActionItem(action: .copyImage, title: "Copy Frame Image", enabled: currentMoment != nil),
            HUDActionItem(
                action: .open, title: target.map { $0.isFileURL ? "Open File" : "Open URL" } ?? "Open URL or File",
                enabled: target != nil),
            HUDActionItem(
                action: .timeline, title: "Jump to Surrounding Timeline", enabled: currentMoment != nil),
        ]
        if case .custom = timeRange, timeRangeBounds != nil, onExportClip != nil {
            items.append(HUDActionItem(action: .exportClip, title: "Export Selected Clip…", enabled: true))
        }
        if meeting?.clipRange != nil {
            items.append(HUDActionItem(action: .selectMeetingRange, title: "Select Meeting Range", enabled: true))
        }
        return items
    }

    public func toggleActions() {
        if timePanelMode != nil {
            timePanelMode = nil
            notify(.timePanel)
        }
        if actions != nil {
            actions = nil
        } else {
            let items = actionItems()
            actions = items
            selectedAction = items.firstIndex(where: \.enabled) ?? 0
        }
        notify(.actions)
    }

    private func moveAction(_ delta: Int) {
        guard let actions else { return }
        var next = selectedAction
        for _ in actions {
            next = (next + delta + actions.count) % actions.count
            if actions[next].enabled { break }
        }
        selectedAction = next
        notify(.actions)
    }

    public func perform(_ action: HUDAction) {
        actions = nil
        notify(.actions)
        switch action {
        case .copyAX: copy(sources: [.axLite], missing: "No AX text for this moment")
        case .copyOCR: copy(sources: [.paddleOCRHe, .visionOCR], missing: "No OCR text for this moment")
        case .copyImage: copyImage()
        case .open: openSelection()
        case .timeline: showSurroundingTimeline()
        case .exportClip:
            if case .custom = timeRange, timeRangeBounds != nil { onExportClip?() }
        case .selectMeetingRange:
            if let range = meeting?.clipRange { selectTimelineRange(range) }
        }
    }

    /// Leaves the query and lands on the same moment with ten minutes of context around it.
    private func showSurroundingTimeline() {
        guard currentMoment != nil else { return }
        query = ""
        fromSelection = false
        runSearch()
        // Newer than the search just started, so its answer cannot move the viewer.
        navigationTicket = bump()
        browsing = true
        timelineSpan = 600
        playheadAnimated = false
        notify([.query, .timeline, .playhead])
    }

    // MARK: Timeline

    /// The strip reports what it shows. Data loads for that span plus one span on each side.
    public func timelineVisible(_ range: ClosedRange<Int64>) {
        let span = max(1000, range.upperBound - range.lowerBound)
        if !timelineStale, let loaded = timeline?.range, loaded.lowerBound <= range.lowerBound,
            range.upperBound <= loaded.upperBound, loaded.upperBound - loaded.lowerBound <= 6 * span
        {
            return
        }
        timelineStale = false
        timelineWanted = (range.lowerBound - span)...(range.upperBound + span)
        if timelineTask == nil { pumpTimeline() }
    }

    private func pumpTimeline() {
        guard let range = timelineWanted else { return }
        timelineWanted = nil
        timelineTask = Task { [weak self, data] in
            let loaded = try? await data.timeline(range)
            guard let self, !Task.isCancelled else { return }
            self.timelineTask = nil
            if let loaded {
                self.timeline = loaded
                self.recheckGap()
                self.notify(.timeline)
            }
            self.pumpTimeline()
        }
    }

    // MARK: Skimming

    /// The pointer moved over the timeline, or left it. Reads what a click there would open and
    /// touches nothing else: no ticket is taken, so the playhead, the frame on screen and every
    /// request in flight stay as they are.
    public func skim(to timeMS: Int64?) {
        guard let timeMS else {
            guard skimPreview != nil || skimTask != nil else { return }
            skimWanted = nil
            skimTask?.cancel()
            skimTask = nil
            skimPreview = nil
            return notify(.skim)
        }
        if let gap = timeline?.gap(at: timeMS, nowMS: now()) {
            // Nothing was on record here, and the viewer would say the same.
            skimWanted = nil
            skimPreview = SkimPreview(
                timeMS: timeMS, appName: gap.screensRemoved ? TimelineGap.removedLabel : "Capture off",
                title: gap.screensRemoved ? "" : gap.displayReason,
                captureOff: true)
            return notify(.skim)
        }
        // The loaded strip already knows the app. Within one app the last answer stays up until
        // the next one lands, so the card does not blink.
        let app = timeline?.segments.last { $0.startMS <= timeMS }?.appName ?? ""
        if let last = skimPreview, last.momentID != nil, last.appName == app {
            skimPreview = SkimPreview(
                timeMS: timeMS, appName: app, title: last.title, image: last.image, approximate: last.approximate,
                momentID: last.momentID)
        } else {
            skimPreview = SkimPreview(timeMS: timeMS, appName: app)
        }
        notify(.skim)
        skimWanted = timeMS
        if skimTask == nil { pumpSkim() }
    }

    /// One read at a time. A pointer crossing the strip only ever costs the newest position.
    private func pumpSkim() {
        guard let time = skimWanted else { return }
        skimWanted = nil
        skimTask = Task { [weak self, data] in
            let window = try? await data.moments(around: .time(time), radius: Self.skimRadius)
            guard let self, !Task.isCancelled else { return }
            let moment = window.flatMap { window in window.anchorIndex.map { window.moments[$0] } }
            // The same frame is still under the pointer: its card is already complete.
            if let moment, moment.id != self.skimPreview?.momentID {
                var found = self.contexts[moment.id]
                if found == nil { found = try? await data.context(frameID: moment.id) }
                let picture = await Self.thumbnail(of: moment, in: window, data: data)
                guard !Task.isCancelled else { return }
                if let shown = self.skimPreview, !shown.captureOff {
                    self.skimPreview = SkimPreview(
                        timeMS: shown.timeMS, appName: found?.appName ?? "", title: found?.title ?? "",
                        image: picture?.image, approximate: picture?.approximate ?? false, momentID: moment.id)
                    self.notify(.skim)
                }
            } else if moment == nil, let shown = self.skimPreview, !shown.captureOff {
                self.skimPreview = SkimPreview(timeMS: shown.timeMS)
                self.notify(.skim)
            }
            self.skimTask = nil
            self.pumpSkim()
        }
    }

    /// Far enough to reach the keyframe that starts the group of any frame.
    private static let skimRadius = 32

    /// Only keyframes have a stored thumbnail. One from the same window visit may stand in for
    /// its neighbors and is marked as such. One from another app would be a lie, so it is not used.
    private static func thumbnail(
        of moment: Moment, in window: MomentWindow?, data: any HUDDataSource
    ) async -> (image: CGImage, approximate: Bool)? {
        let owner = moment.media?.sync?.frameID ?? moment.id
        if owner != moment.id {
            guard window?.moments.first(where: { $0.id == owner })?.segmentID == moment.segmentID else { return nil }
        }
        return await data.thumbnail(frameID: owner).map { ($0, owner != moment.id) }
    }

    // MARK: Deep links

    /// Navigates strictly inside the local HUD without ever autoplaying audio or starting capture.
    /// Validates the destination before replacing current state so invalid links never jump to
    /// unrelated history.
    public func openDeepLink(_ destination: MeetingDeepLink.Destination) {
        // show() starts a recent-items query. Even if it completes after this read, it may
        // populate the rail but must never navigate away from an explicit link.
        let ticket = bump()
        navigationTicket = ticket
        linkNavigationTicket = ticket
        meetingTicket = ticket
        meetingTask?.cancel()
        stopScreenPlayback()
        if actions != nil { toggleActions() }
        if timePanelMode != nil { closeTimePanel() }
        switch destination {
        case .frame(let frameID):
            // Keep validation separate from the window loader. Its task slot must be free
            // for jump() to load a frame outside the current moment window.
            meetingTask = Task { [weak self, data] in
                let window = try? await data.moments(around: .frame(frameID), radius: 1)
                guard let self, ticket == self.navigationTicket, ticket == self.meetingTicket else { return }
                guard window?.moments.contains(where: { $0.id == frameID }) == true else {
                    return self.showToast("Frame unavailable")
                }
                self.meetingTask = nil
                self.closeMeeting()
                self.browsing = true
                self.jump(to: .frame(frameID))
            }
        case .meeting(let id, let offsetMS, let chunkID, let isoTimeMS):
            meetingTask = Task { [weak self, data] in
                let detail = try? await data.meeting(id: id)
                guard let self, ticket == self.navigationTicket, ticket == self.meetingTicket else { return }
                guard let detail, detail.startMS <= detail.endMS else {
                    return self.showToast("Meeting unavailable")
                }
                guard let target = detail.linkTarget(offsetMS: offsetMS, chunkID: chunkID, isoTimeMS: isoTimeMS) else {
                    return self.showToast("Transcript segment unavailable")
                }
                self.playback?.stop()
                self.meeting = detail
                self.browsing = true
                self.lastSync = nil
                self.meetingVisualSource = .both
                if self.layoutMode == .screen, target.chunk != nil { self.layoutMode = .split }
                self.selectedResult = self.visibleResultIndices.first {
                    if case .meeting(let meetingID, _) = self.results[$0].kind { return meetingID == id }
                    return false
                }
                let controller = MeetingPlaybackController(meeting: detail, makePlayer: self.makePlayer)
                // Set the initial paused position before installing tick callbacks. An earlier
                // overlapping microphone word must not take focus from the linked utterance.
                controller.seek(toWallMS: target.timeMS)
                controller.onTick = { [weak self] in self?.playbackMoved($0) }
                controller.onStateChange = { [weak self] in self?.notify(.playback) }
                self.playback = controller
                self.selectedChunk = target.chunk
                self.activeWord = target.word
                self.playheadMS = target.timeMS
                self.jump(to: .time(target.timeMS))
                self.loadCompanion(at: target.timeMS)
                self.notify([.meeting, .playhead, .selection, .layout])
                if target.clamped {
                    self.showToast("Jumped to available meeting bounds")
                }
            }
        }
    }

    // MARK: Meetings

    private func loadSpeakerPreviews() {
        speakerPreviewTask?.cancel()
        speakerPreviewTask = nil
        speakerPreviews = [:]
        guard let meeting, ZoomSpeakerPreview.eligible(meeting) else { return }
        speakerPreviewTask = Task(priority: .utility) { [weak self, data] in
            // Arrowing through the rail should never start a series of image scans.
            do { try await Task.sleep(for: .milliseconds(275)) } catch { return }
            guard let time = self?.playheadMS else { return }
            let previews = await data.speakerPreviews(for: meeting, near: time)
            guard !Task.isCancelled, let self, self.meeting?.id == meeting.id,
                self.meeting?.transcriptRevision == meeting.transcriptRevision
            else { return }
            self.speakerPreviewTask = nil
            guard !previews.isEmpty else { return }
            self.speakerPreviews = previews
            self.notify(.speakerPreviews)
        }
    }

    private func openMeeting(_ id: Int64, chunkID: Int64?, timeMS: Int64, autoPlay: Bool = false) {
        if meeting?.id == id, playback != nil {
            focus(chunkID: chunkID, fallbackTimeMS: timeMS)
            if autoPlay { togglePlayback() }
            return
        }
        closeMeeting()
        let ticket = meetingTicket
        jump(to: .time(timeMS))
        meetingTask = Task { [weak self, data] in
            let detail = try? await data.meeting(id: id)
            guard let self, ticket == self.meetingTicket else { return }
            guard let detail else { return self.showToast("Meeting unavailable") }
            self.meeting = detail
            let controller = MeetingPlaybackController(meeting: detail, makePlayer: self.makePlayer)
            controller.onTick = { [weak self] in self?.playbackMoved($0) }
            controller.onStateChange = { [weak self] in self?.notify(.playback) }
            self.playback = controller
            self.focus(chunkID: chunkID, fallbackTimeMS: timeMS)
            self.loadCompanion(at: self.playheadMS)
            self.notify(.meeting)
            if autoPlay {
                self.togglePlayback()
            }
        }
    }

    private func focus(chunkID: Int64?, fallbackTimeMS: Int64? = nil) {
        guard let meeting, let playback else { return }
        selectedChunk = chunkID.flatMap { id in meeting.chunks.firstIndex { $0.id == id } }
        playheadAnimated = true
        let target: Int64
        if let idx = selectedChunk {
            target = meeting.chunks[idx].startMS
        } else if let fallbackTimeMS, (meeting.startMS...meeting.endMS).contains(fallbackTimeMS) {
            target = fallbackTimeMS
        } else {
            target = meeting.startMS
        }
        playback.seek(toWallMS: target)
        notify(.playback)
    }

    public func closeMeeting() {
        meetingTicket = bump()
        meetingTask?.cancel()
        meetingTask = nil
        guard meeting != nil || playback != nil else { return }
        playback?.stop()
        playback = nil
        meeting = nil
        activeWord = nil
        selectedChunk = nil
        lastSync = nil
        meetingVisualSource = .both
        notify(.meeting)
    }

    /// The master clock moved: follow it with the transcript highlight, playhead and frame.
    private func playbackMoved(_ position: Int64) {
        guard let playback else { return }
        activeWord = playback.word(at: position).map { WordRef(chunk: $0.chunk, word: $0.word) }
        guard following else { return }
        playheadMS = position
        playheadAnimated = !playback.isPlaying
        if meetingVisualSource == .callWindow, let moment = callWindowMoment(at: position) {
            if currentMoment?.id != moment.id { jump(to: .frame(moment.id)) }
        } else {
            showFrame(at: position, direction: 1)
        }
        notify([.playback, .playhead])
    }

    /// Moves audio without letting the tick callback drive the viewer a second time.
    /// Scrubbing far outside the open meeting cleanly closes the meeting view so old meeting
    /// context and participants never stay pinned over unrelated moments.
    private func seekPlayback(_ wallMS: Int64) {
        if let playback, let meeting {
            if wallMS < meeting.startMS - 30_000 || wallMS > meeting.endMS + 30_000 {
                closeMeeting()
            } else {
                guard (meeting.startMS...meeting.endMS).contains(wallMS) else { return playback.pause() }
                following = false
                playback.seek(toWallMS: wallMS)
                following = true
                notify(.playback)
                return
            }
        }
        // If the user scrubbed or clicked directly onto a Recorded Call span on the timeline,
        // automatically attach that meeting's audio + transcript so Play produces sound immediately.
        if meeting == nil, let hit = timeline?.meeting(at: wallMS, nowMS: now()) {
            openMeeting(hit.id, chunkID: nil, timeMS: wallMS)
        }
    }

    /// A click on a transcript word. Audio seeks to `audio_offset_ms + start_ms` in its file and
    /// the viewer jumps to the frame that was on screen at that instant.
    public func seekWord(chunk: Int, word: Int) {
        guard let meeting, let playback, meeting.chunks.indices.contains(chunk),
            meeting.chunks[chunk].words.indices.contains(word)
        else { return }
        navigationTicket = bump()
        browsing = true
        selectedChunk = chunk
        following = false
        let target = playback.seek(to: meeting.chunks[chunk].words[word], in: meeting.chunks[chunk])
        following = true
        lastSync = target
        playheadMS = target.wallMS
        playheadAnimated = true
        showFrame(at: target.wallMS, direction: 0)
        notify([.playback, .playhead])
    }

    /// A click on an utterance without word timings.
    public func seekChunk(_ index: Int) {
        guard let meeting, meeting.chunks.indices.contains(index) else { return }
        navigationTicket = bump()
        browsing = true
        selectedChunk = index
        playheadMS = meeting.chunks[index].startMS
        playheadAnimated = true
        seekPlayback(playheadMS)
        showFrame(at: playheadMS, direction: 0)
        notify([.playback, .playhead])
    }

    public func togglePlayback() {
        if let playback {
            guard playback.hasAudio else { return showToast("Audio for this meeting is no longer stored") }
            playback.toggle()
            if playback.isPlaying && !playback.hasPlayableTrackAtCurrentPosition {
                showToast("No audio recorded at this moment")
            }
            return
        }
        toggleScreenPlayback()
    }

    /// Plays/pauses chronological screen-capture playback (stepping through captured moments at
    /// real capture cadence scaled by `screenPlaybackRate`, stopping automatically at gaps/end).
    /// If the playhead is currently inside a recorded call (e.g. a Zoom segment clicked from the
    /// timeline or left rail), automatically opens that meeting and plays its synced audio!
    public func toggleScreenPlayback() {
        if isScreenPlaying {
            stopScreenPlayback()
            return
        }
        if let timelineMeeting = timeline?.meeting(at: playheadMS, nowMS: now()) {
            openMeeting(timelineMeeting.id, chunkID: nil, timeMS: playheadMS, autoPlay: true)
            return
        }
        let targetMS = playheadMS
        let timelineCoversPlayhead = timeline?.range.contains(targetMS) ?? false
        startScreenPlayback()
        if !timelineCoversPlayhead && source != .screen {
            let ticket = navigationTicket
            let probeTask = Task { [weak self, data] in
                guard let loaded = try? await data.timeline((targetMS - 1_000)...(targetMS + 1_000)) else { return }
                guard let self, !Task.isCancelled, self.isScreenPlaying, self.source != .screen,
                    self.meeting == nil, self.navigationTicket == ticket
                else {
                    return
                }
                if let hit = loaded.meeting(at: self.playheadMS, nowMS: self.now()) {
                    self.stopScreenPlayback()
                    self.openMeeting(hit.id, chunkID: nil, timeMS: self.playheadMS, autoPlay: true)
                }
            }
            screenPlayProbeTask?.cancel()
            screenPlayProbeTask = probeTask
        }
    }

    public func setScreenPlaybackRate(_ rate: Float) {
        let clamped = min(8.0, max(0.5, rate))
        guard clamped != screenPlaybackRate else { return }
        screenPlaybackRate = clamped
        notify(.playback)
    }

    public func cycleScreenPlaybackRate() {
        let rates: [Float] = [1.0, 2.0, 4.0]
        let idx = rates.firstIndex { abs($0 - screenPlaybackRate) < 0.05 } ?? -1
        setScreenPlaybackRate(rates[(idx + 1) % rates.count])
    }

    public func stopScreenPlayback() {
        screenPlayProbeTask?.cancel()
        screenPlayProbeTask = nil
        screenPlayTask?.cancel()
        screenPlayTask = nil
        if isScreenPlaying {
            isScreenPlaying = false
            notify(.playback)
        }
    }

    private func startScreenPlayback() {
        guard !moments.isEmpty, momentIndex != nil else { return showToast("No frames to play") }
        // If already at the final frame, step back slightly or inform the user cleanly.
        if let idx = momentIndex, idx + 1 >= moments.count, reachedEnd {
            return showToast("At the latest frame")
        }
        isScreenPlaying = true
        browsing = true
        notify(.playback)
        screenPlayTask?.cancel()
        screenPlayTask = Task { [weak self] in
            while let self, self.isScreenPlaying, !Task.isCancelled {
                guard let idx = self.momentIndex else { break }
                let nextIdx = idx + 1
                if !self.moments.indices.contains(nextIdx) {
                    if self.reachedEnd { break }
                    self.extendWindow(around: idx)
                    try? await Task.sleep(for: .milliseconds(80))
                    continue
                }
                let current = self.moments[idx]
                let next = self.moments[nextIdx]
                // Cap long idle gaps between frames to 1.2s real time so playback feels brisk
                // instead of stalling on a 20-minute static desktop.
                let realDeltaMS = max(120, min(2_000, next.timeMS - current.timeMS))
                let delayMS = max(80, Int64((Double(realDeltaMS) / Double(self.screenPlaybackRate)).rounded()))
                do {
                    try await Task.sleep(for: .milliseconds(delayMS))
                } catch {
                    break
                }
                guard self.isScreenPlaying, !Task.isCancelled else { break }
                // Re-resolve next index in case the window shifted while sleeping.
                guard let liveIdx = self.momentIndex, self.moments.indices.contains(liveIdx + 1) else {
                    if self.reachedEnd { break }
                    continue
                }
                self.navigationTicket = self.bump()
                self.frameTicket = self.navigationTicket
                self.playheadAnimated = true
                self.present(liveIdx + 1, direction: 1)
                self.notify([.frame, .context, .playhead])
            }
            guard let self else { return }
            self.screenPlayTask = nil
            if self.isScreenPlaying {
                self.isScreenPlaying = false
                self.notify(.playback)
            }
        }
    }

    public func skip(_ deltaMS: Int64) {
        guard let playback else { return }
        navigationTicket = bump()
        playheadAnimated = true
        playback.skip(byMS: deltaMS)
    }

    public func setRate(_ rate: Float) { playback?.setRate(rate) }

    /// Changes how capture transcribes the running and later meetings.
    public func setMeetingLanguage(_ next: MeetingLanguageMode) {
        guard next != meetingLanguage else { return }
        languageTask = Task { [weak self, capture] in
            do { try await capture.setMeetingLanguage(next) } catch {
                self?.showToast("Meeting language unavailable")
                return
            }
            guard let self else { return }
            self.meetingLanguage = next
            self.onMeetingLanguage?(next)
            self.showToast("Transcribing as " + (Self.languageTitles[next] ?? next.rawValue), succeeded: true)
            self.notify(.meeting)
        }
    }

    public func knownSpeakers() async -> [String] {
        await data.knownSpeakers(forMeeting: meeting?.id)
    }

    public func speakerSuggestions(for label: String, chunkID: Int64? = nil) async -> SpeakerSuggestionSheet {
        guard let meeting else { return SpeakerSuggestionSheet(selectedLabel: label) }
        let turn = meeting.chunks.first { $0.id == chunkID && $0.channel == "system" }
        let instant = turn.map { chunk -> Int64 in
            if playheadMS >= chunk.startMS && playheadMS < chunk.endMS { return playheadMS }
            return chunk.startMS + (chunk.endMS - chunk.startMS) / 2
        }
        let sheet = await data.speakerSuggestions(forMeeting: meeting.id, label: label, near: instant)
        guard !Task.isCancelled, self.meeting?.id == meeting.id,
            self.meeting?.transcriptRevision == meeting.transcriptRevision
        else { return SpeakerSuggestionSheet(selectedLabel: label) }
        return sheet.reviewing(speakerPreviews, in: meeting)
    }

    /// Jumps to a representative utterance for an unnamed speaker and starts local playback so
    /// the user can confirm their voice before saving a name.
    public func playSpeakerSample(chunkIndex: Int) {
        guard let meeting, meeting.chunks.indices.contains(chunkIndex) else { return }
        seekChunk(chunkIndex)
        if let playback, playback.hasAudio, !playback.isPlaying {
            playback.play()
            notify(.playback)
        }
    }

    /// Renames a remote speaker across the open meeting, optionally teaches their local voiceprint
    /// when available, and refreshes the transcript in place without losing playback position.
    public func renameSpeaker(from oldLabel: String, to newName: String, learnVoice: Bool = true) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = meeting, !trimmed.isEmpty, trimmed != oldLabel else { return }
        let id = current.id
        let ticket = meetingTicket
        Task { [weak self, data] in
            do {
                let learned = try await data.renameSpeaker(
                    meetingID: id, from: oldLabel, to: trimmed, learnVoice: learnVoice)
                let refreshed = try await data.meeting(id: id)
                guard let self, ticket == self.meetingTicket, self.meeting?.id == id else { return }
                if let refreshed { self.meeting = refreshed }
                let originalTurns = Set(
                    current.chunks.filter {
                        $0.channel == "system" && ($0.speaker == oldLabel || $0.channelBadge == oldLabel)
                    }.map(\.id))
                guard
                    refreshed?.chunks.contains(where: {
                        $0.channel == "system" && originalTurns.contains($0.id) && $0.speaker == trimmed
                    }) == true
                else {
                    self.showToast("Speaker changed. Please retry.")
                    self.notify(.meeting)
                    return
                }
                self.showToast(
                    learned ? "Renamed to \(trimmed) · Voice saved" : "Renamed to \(trimmed)",
                    succeeded: true)
                self.notify(.meeting)
            } catch {
                self?.showToast("Could not rename speaker")
            }
        }
    }

    /// Renames ONLY a single remote transcript segment (guarded by stable chunk ID and expected
    /// label). Never enrolls a voice or modifies other utterances sharing the same cluster label.
    public func renameSpeakerChunk(chunkID: Int64, from oldLabel: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = meeting, !trimmed.isEmpty, trimmed != oldLabel else { return }
        guard current.chunks.contains(where: { $0.id == chunkID && $0.channel == "system" }) else {
            showToast("Segment no longer available")
            return
        }
        let id = current.id
        let ticket = meetingTicket
        Task { [weak self, data] in
            do {
                let updated = try await data.renameSpeakerChunk(
                    meetingID: id, chunkID: chunkID, expectedLabel: oldLabel, to: trimmed)
                let refreshed = try await data.meeting(id: id)
                guard let self, ticket == self.meetingTicket, self.meeting?.id == id else { return }
                if let refreshed { self.meeting = refreshed }
                if updated {
                    self.showToast("Updated this segment to \(trimmed)", succeeded: true)
                } else {
                    self.showToast("Segment changed — please retry")
                }
                self.notify(.meeting)
            } catch {
                self?.showToast("Could not update segment speaker")
            }
        }
    }

    /// Copies a single clicked OCR/AX text line locally (off Universal Clipboard).
    public func copyOCRLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        write(CopyOutcome(text: trimmed, source: nil, kind: .line))
    }

    /// Copies the entire open meeting transcript locally (off Universal Clipboard).
    public func copyTranscript() {
        guard let meeting, !meeting.chunks.isEmpty else { return showToast("No transcript to copy") }
        let lines: [String] = meeting.chunks.map { chunk in
            let stamp = HUDTheme.duration(max(0, chunk.startMS - meeting.startMS))
            return "[\(stamp)] \(chunk.channelBadge): \(chunk.text)"
        }
        write(CopyOutcome(text: lines.joined(separator: "\n"), source: nil, kind: .transcript))
    }

    /// Jumps both the video frame and meeting playback to a clicked visual moment.
    public func jumpToVisualMoment(_ moment: MeetingVisualMoment) {
        navigationTicket = bump()
        browsing = true
        playheadAnimated = true
        jump(to: .frame(moment.id))
        seekPlayback(moment.timeMS)
        notify([.frame, .context, .playhead, .playback])
    }

    /// Triggers immediate local transcription for the currently open meeting (e.g. when
    /// Low Power Mode deferred background indexing) and refreshes the transcript once ready.
    public func transcribeCurrentMeeting() {
        guard let current = meeting, transcribingMeetingID != current.id else { return }
        let id = current.id
        let ticket = meetingTicket
        transcribingMeetingID = id
        showToast("Transcribing locally…", succeeded: true)
        notify(.meeting)
        transcribeTask?.cancel()
        transcribeTask = Task { [weak self, capture, data] in
            do { try await capture.transcribeMeetingNow(id) } catch {
                await MainActor.run {
                    guard let self, self.transcribingMeetingID == id else { return }
                    self.transcribingMeetingID = nil
                    self.showToast("Could not start local transcription")
                    self.notify(.meeting)
                }
                return
            }
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
                if let refreshed = try? await data.meeting(id: id), !refreshed.chunks.isEmpty {
                    guard let self, ticket == self.meetingTicket, self.meeting?.id == id else { return }
                    self.transcribingMeetingID = nil
                    self.meeting = refreshed
                    self.showToast("Transcript ready", succeeded: true)
                    self.notify(.meeting)
                    return
                }
            }
            guard let self, self.transcribingMeetingID == id else { return }
            self.transcribingMeetingID = nil
            self.notify(.meeting)
        }
    }

    // MARK: Keys

    /// Returns false when the key belongs to the search field.
    public func handle(_ key: HUDKey, fieldHasSelection: Bool = false) -> Bool {
        if let actions {
            switch key {
            case .up: moveAction(-1)
            case .down: moveAction(1)
            case .enter:
                if actions.indices.contains(selectedAction), actions[selectedAction].enabled {
                    perform(actions[selectedAction].action)
                }
            case .escape, .actions: toggleActions()
            default: break
            }
            return true
        }
        if (key == .enter || key == .open), isLinkQuery {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: text, encodingInvalidCharacters: false),
                url.scheme?.lowercased() == MeetingDeepLink.scheme(),
                let destination = MeetingDeepLink.parse(url)
            else {
                showToast("Invalid link for this Recalld app")
                return true
            }
            setQuery("")
            openDeepLink(destination)
            return true
        }
        let viewer = query.isEmpty || browsing
        switch key {
        case .up: moveSelection(-1)
        case .down: moveSelection(1)
        case .left, .right:
            guard viewer else { return false }
            step(key == .left ? -1 : 1)
        case .tab: setMode(mode == .substring ? .words : .substring)
        case .space:
            guard viewer else { return false }
            if playback != nil {
                togglePlayback()
                return true
            }
            if isScreenPlaying {
                stopScreenPlayback()
                return true
            }
            return false
        case .enter, .actions: toggleActions()
        case .copy:
            // A selection in the field is what the user sees highlighted. Let the field copy it.
            guard !fieldHasSelection else { return false }
            copy()
        case .open: openSelection()
        case .escape:
            if timePanelMode != nil {
                closeTimePanel()
            } else if isFullScreen {
                setFullScreen(false)
            } else {
                onDismiss?(true)
            }
        case .openTimeRange:
            toggleTimePanel(.range)
        case .openGoToTime:
            toggleTimePanel(.jump)
        case .source(let filter): setSource(filter)
        case .cycleLanguage:
            let all = LanguageFilter.allCases
            setLanguage(all[((all.firstIndex(of: language) ?? 0) + 1) % all.count])
        case .toggleSidebar:
            toggleSidebar()
        case .toggleFullScreen:
            toggleFullScreen()
        }
        return true
    }

    func showToast(_ text: String, succeeded: Bool = false) {
        toast = text
        toastSucceeded = succeeded
        notify(.toast)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard let self, !Task.isCancelled else { return }
            self.toast = nil
            self.notify(.toast)
        }
    }
}
