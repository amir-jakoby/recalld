import CoreGraphics
import Foundation
import RecalldCore
import ScreenCaptureKit
import Testing

@testable import RecalldCapture

struct VisualStreamFilterTests {
    private func selection(
        display: CGDirectDisplayID = 1, width: CGFloat = 800, scale: Double = 2,
        blocked: Set<pid_t> = [7], windows: Set<CGWindowID> = []
    ) -> VisualFilterSelection {
        VisualFilterSelection(
            display: display, pixels: CGSize(width: width, height: 600), scale: scale,
            blockedPIDs: blocked, excludedWindows: windows)
    }

    @Test func displayLayoutInvalidatesTheFastPathEvenWhenTheIDAndMaskStayTheSame() {
        typealias Layout = VisualFilterPlanner.DisplayLayout
        let screen = Layout(id: 1, points: CGSize(width: 400, height: 300), scale: 2)
        let wider = Layout(id: 1, points: CGSize(width: 500, height: 300), scale: 2)
        let scaled = Layout(id: 1, points: screen.points, scale: 1)
        var cache = VisualFilterPlanner.DisplayCache()
        #expect(!cache.canReuse(screen))
        cache.record(screen, applied: selection())
        #expect(cache.canReuse(screen))
        #expect(!cache.canReuse(wider))
        #expect(!cache.canReuse(scaled))
        #expect(!cache.canReuse(Layout(id: 2, points: screen.points, scale: 2)))

        // A native snapshot can lag the screen notification. Recheck that layout once,
        // then accept stable differences in how a virtual display reports its size.
        cache.record(wider, applied: selection())
        #expect(!cache.canReuse(wider))
        cache.record(wider, applied: selection())
        #expect(cache.canReuse(wider))
        cache.record(screen, applied: selection())
        #expect(cache.canReuse(screen))
    }

    @Test func missingActiveDisplayNeverSelectsAnotherMonitor() throws {
        let target = VisualFilterPlanner.DisplayLayout(id: 2, points: .zero, scale: 1)
        let ids: [CGDirectDisplayID] = [4, 2, 3]
        #expect(try target.target(in: ids, idOf: { $0 }) == 2)
        #expect(throws: VisualCaptureError.self) {
            try target.target(in: [4, 3], idOf: { $0 })
        }
    }

    @Test func pendingDisplayChangeWithholdsFramesFromTheOldStream() {
        var state = VisualStreamFilter()
        state.start(selection())
        state.requestedDisplay = 2
        #expect(state.selectionForSample(displayTime: 50) == nil)
        let next = selection(display: 2)
        state.start(next)
        #expect(state.selectionForSample(displayTime: 60) == next)
    }

    @Test func geometryRequiresNewStreamButMasksDoNot() {
        var state = VisualStreamFilter()
        #expect(state.action(for: selection()) == .replace)
        state.start(selection())
        #expect(state.action(for: selection()) == .keep)
        #expect(state.action(for: selection(blocked: [7, 42])) == .update)
        #expect(state.action(for: selection(windows: [45])) == .update)
        #expect(state.action(for: selection(display: 2)) == .replace)
        #expect(state.action(for: selection(width: 801)) == .replace)
        #expect(state.action(for: selection(scale: 1)) == .replace)
    }

    @Test func firstFreshFrameAfterChangingMasksSurvivesEmptyDirtyRects() {
        func copies(_ host: UInt64, last: UInt64?, status: SCFrameStatus = .complete) -> Bool {
            ScreenBuffer.shouldCopy(
                status: status, dirty: [], displayTime: host, boundary: 200, lastCopiedBoundary: last)
        }
        #expect(!copies(199, last: 0))
        #expect(!copies(200, last: 0))
        #expect(!copies(210, last: 0, status: .idle))
        #expect(copies(215, last: 0))
        #expect(!copies(216, last: 200))
        // Pass a missing clock to the main actor for fail-closed recovery.
        #expect(copies(0, last: 0))
    }

    @Test @MainActor func overlappingRefreshesRunOneFreshPassAfterThePendingLookup() async {
        let gate = VisualRefreshGate()
        var passes = 0
        await gate.run {
            #expect(gate.running)
            passes += 1
            if passes == 1 {
                for _ in 0..<4 {
                    await gate.run { Issue.record("Overlapping native filter operation") }
                }
            }
        }
        #expect(!gate.running)
        #expect(passes == 2)
    }

    @Test func filterBurstLimitAllowsOrdinaryUpdatesAndNeverBlocksReplacement() {
        var state = VisualStreamFilter()
        state.start(selection())
        for i in 0..<5 {
            let allowed = state.beginUpdate(nowNS: Int64(i))
            #expect(allowed)
            state.commit(selection(windows: [CGWindowID(i + 1)]), after: UInt64(i + 1))
        }
        let overLimit = state.beginUpdate(nowNS: 5)
        #expect(!overLimit)
        #expect(!state.updating)
        #expect(state.action(for: selection(display: 2)) == .replace)
        var lostClock = state
        #expect(lostClock.selectionForSample(displayTime: 0) == nil)
        #expect(lostClock.action(for: selection(windows: [5])) == .replace)
        let resumed = state.beginUpdate(nowNS: 11_000_000_000)
        #expect(resumed)
    }

    @Test func lateFramesNeverCrossAFilterChangeInEitherDirection() {
        let original = selection()
        let masked = selection(windows: [45])
        var state = VisualStreamFilter()
        state.start(original)
        #expect(state.selectionForSample(displayTime: 99) == original)
        for i in 1...60 {
            let next = i.isMultiple(of: 2) ? original : masked
            let barrier = UInt64(i) * 1000
            #expect(state.action(for: next) == .update)
            let started = state.beginUpdate(nowNS: Int64(i) * 3_000_000_000)
            #expect(started)
            #expect(state.selectionForSample(displayTime: barrier - 2) == nil)
            state.commit(next, after: barrier)
            #expect(state.selectionForSample(displayTime: barrier - 1) == nil)
            #expect(state.selectionForSample(displayTime: barrier) == nil)
            #expect(state.selectionForSample(displayTime: barrier + 1) == next)
            #expect(state.selectionForSample(displayTime: barrier - 3) == nil)
        }
    }

    @Test func failedUpdateCannotRestoreOldSelectionEvenWhenRequestReverts() {
        var state = VisualStreamFilter()
        state.start(selection())
        let started = state.beginUpdate(nowNS: 1)
        #expect(started)
        state.failUpdate()
        #expect(state.needsReplacement)
        #expect(state.selectionForSample(displayTime: 100) == nil)
        #expect(state.action(for: selection()) == .replace)
        state.start(nil)
        #expect(state.selectionForSample(displayTime: 110) == nil)
        let masked = selection(windows: [45])
        state.start(masked)
        #expect(state.selectionForSample(displayTime: 120) == masked)
        #expect(state.action(for: selection()) == .replace)
    }

    @Test func noClockRequiresFreshStreamInsteadOfTrustingCallbackTime() {
        var state = VisualStreamFilter()
        state.start(selection())
        #expect(state.selectionForSample(displayTime: 0) == selection())
        #expect(state.action(for: selection(windows: [43])) == .replace)

        state = VisualStreamFilter()
        state.start(selection())
        let started = state.beginUpdate(nowNS: 1)
        #expect(started)
        state.commit(selection(windows: [43]), after: 10)
        #expect(state.selectionForSample(displayTime: 0) == nil)
        #expect(state.selectionForSample(displayTime: 41) == nil)
        #expect(state.needsReplacement)
        #expect(state.action(for: selection(windows: [43])) == .replace)
    }

    @Test func partialBrowserScanPreservesOnlyPreviouslyConfirmedVisibleMatches() {
        let bundle = "company.thebrowser.dia"
        let rect = CGRect(x: 10, y: 20, width: 400, height: 600)
        func window(_ id: CGWindowID, _ pid: pid_t, x: CGFloat = 10) -> VisualWindowDescriptor {
            VisualWindowDescriptor(
                windowID: id, ownerPID: pid, bundleID: bundle, title: "Page",
                bounds: CGRect(x: x, y: 20, width: 400, height: 600))
        }
        let (first, heldInitially) = VisualFilterPlanner.browserMatches(
            windows: [window(21, 8), window(22, 8, x: 450)],
            scan: .init(bounds: [8: [rect]]), prior: [:])
        #expect(first == [21: 8])
        #expect(!heldInitially)
        let direct = VisualFilterPlanner.browserMatches(
            windows: [window(21, 8)], scan: .init(bounds: [8: [rect]], incomplete: [8]), prior: first)
        #expect(!direct.retained)
        let moved = [window(21, 8, x: 650), window(22, 8, x: 450)]
        let timeout = AXLiteAdapter.BrowserWindowScan(incomplete: [8, 9])
        let (retained, held) = VisualFilterPlanner.browserMatches(windows: moved, scan: timeout, prior: first)
        #expect(held)
        #expect(retained == first)
        #expect(VisualFilterPlanner.browserMatches(windows: [], scan: timeout, prior: first).matches.isEmpty)
        #expect(
            VisualFilterPlanner.browserMatches(windows: [window(21, 9)], scan: timeout, prior: first).matches.isEmpty)
        #expect(VisualFilterPlanner.browserMatches(windows: moved, scan: .init(), prior: first).matches.isEmpty)
        let local = VisualFilterPlanner.mask(
            runningApps: [8: bundle], windows: moved, selfPID: 7, exclusions: CaptureExclusions(),
            privateWindowBounds: [:], browserMatches: retained)
        #expect(local.excludedWindows == [21])
        #expect(!local.needsRefresh(previous: local, applied: selection(windows: [21]), display: 1, windows: moved))

        // An exception owned by a blocked app would invert the exclusion.
        let blocked = VisualFilterPlanner.mask(
            runningApps: [8: bundle], windows: moved, selfPID: 7, exclusions: CaptureExclusions(bundles: [bundle]),
            privateWindowBounds: [:], browserMatches: retained)
        #expect(blocked.blockedPIDs == [7, 8])
        #expect(blocked.excludedWindows.isEmpty)
    }
}
