import CoreGraphics
import Foundation
import os

/// Cumulative, content-free diagnostics for a live debug log subscriber.
/// Report on a fixed refresh cadence, never the identities or times of individual changes.
struct VisualFilterCounts {
    private static let log = Logger(subsystem: "com.amirjakoby.recalld", category: "VisualFilter")
    private var scans = 0
    var incomplete = 0
    var retained = 0
    var ownerChanges = 0
    var windowChanges = 0
    var boundsChanges = 0
    var updates = 0
    var replacements = 0
    var failures = 0
    var late = 0
    var published = 0

    mutating func tick() {
        scans += 1
        if scans.isMultiple(of: 12) { report() }
    }

    private func report() {
        Self.log.debug(
            """
            scans=\(scans, privacy: .public) partial=\(incomplete, privacy: .public) held=\(retained, privacy: .public) \
            owners=\(ownerChanges, privacy: .public) windows=\(windowChanges, privacy: .public) bounds=\(boundsChanges, privacy: .public) \
            updates=\(updates, privacy: .public) restarts=\(replacements, privacy: .public) failures=\(failures, privacy: .public) \
            late=\(late, privacy: .public) published=\(published, privacy: .public)
            """
        )
    }
}

/// The coordinator normally serializes refreshes. Also protect this public
/// adapter across actor hops, including the shareable-content lookup itself.
@MainActor
final class VisualRefreshGate {
    nonisolated init() {}

    private(set) var running = false
    private var pending = false

    func run(_ refresh: () async throws -> Void) async rethrows {
        guard !running else {
            pending = true
            return
        }
        running = true
        defer { running = false }
        repeat {
            pending = false
            try await refresh()
        } while pending
    }
}

/// A native filter change can leave buffers in both ScreenCaptureKit and our
/// one-element AsyncStream. Never interpret their pixels using the new mask.
struct VisualStreamFilter {
    enum Action { case keep, update, replace }
    private(set) var selection: VisualFilterSelection?
    var requestedDisplay: CGDirectDisplayID?
    private(set) var updating = false
    private(set) var needsReplacement = false
    private var appliedAfter: UInt64?
    private var supportsUpdates = true
    // Bound a burst of filter IPC independently of costly stream restarts.
    private var updates = StreamRestartWatchdog(
        windowNS: 10_000_000_000, maxRestartsInWindow: 5, cooldownNS: 1_000_000_000)

    func action(for next: VisualFilterSelection) -> Action {
        guard let selection, !needsReplacement else { return .replace }
        guard selection != next else { return .keep }
        guard supportsUpdates, selection.display == next.display,
            selection.pixels == next.pixels, selection.scale == next.scale
        else { return .replace }
        return .update
    }

    mutating func start(_ next: VisualFilterSelection?) {
        selection = next
        requestedDisplay = next?.display
        appliedAfter = nil
        updating = false
        needsReplacement = false
    }

    mutating func beginUpdate(nowNS: Int64) -> Bool {
        guard !updating, !needsReplacement, updates.recordRestart(nowNS: nowNS) else { return false }
        updating = true
        return true
    }

    mutating func commit(_ next: VisualFilterSelection, after hostTime: UInt64) {
        selection = next
        appliedAfter = hostTime
        updating = false
    }

    mutating func failUpdate() {
        updating = false
        needsReplacement = true
        supportsUpdates = false
    }

    mutating func selectionForSample(displayTime: UInt64) -> VisualFilterSelection? {
        // The restart budget may delay a display change. The previous screen
        // must not supply frames while we wait for the requested screen.
        guard !updating, !needsReplacement, let selection, selection.display == requestedDisplay else { return nil }
        // On a fresh stream there is only one possible filter. A callback
        // timestamp can never substitute for display time across an update.
        if displayTime == 0 {
            supportsUpdates = false
            if appliedAfter != nil {
                needsReplacement = true
                return nil
            }
        }
        if let appliedAfter, displayTime <= appliedAfter { return nil }
        return selection
    }
}
