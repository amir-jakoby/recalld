import CoreGraphics
import Foundation
import GRDB
import RecalldCore

/// A tile is an observation at one instant. Never feed it to automatic voice enrollment.
/// Only isolated Zoom call-window stills qualify, never captured displays or pinned windows.
public enum ZoomSpeakerCues {
    public static let source = "zoom_tile"

    struct FrameRef: Sendable {
        let id: Int64
        let time: Int64
        let relative: String
        var indexed = false
    }

    struct SamplePlan: Sendable {
        let frames: [FrameRef]
        let omittedEvidence: Bool
    }

    public struct Review: Sendable {
        public let hints: [SpeakerHint]
        public let incompleteTurnID: Int64?
        public let scanComplete: Bool
        public let framesPlanned: Int
        public let framesExamined: Int

        public init(
            hints: [SpeakerHint], incompleteTurnID: Int64? = nil,
            scanComplete: Bool = false, framesPlanned: Int = 0, framesExamined: Int = 0
        ) {
            self.hints = hints
            self.incompleteTurnID = incompleteTurnID
            self.scanComplete = scanComplete
            self.framesPlanned = framesPlanned
            self.framesExamined = framesExamined
        }
    }

    struct Focus: Sendable {
        let id: Int64
        let interval: Range<Int64>

        static func find(_ db: Database, meetingID: Int64, label: String?, near time: Int64?) throws -> Self? {
            guard let label, let time,
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, started_at_ms, ended_at_ms FROM transcript_chunks
                        WHERE meeting_id=? AND channel='system' AND is_final=1 AND speaker_label=?
                          AND started_at_ms<=? AND ended_at_ms>?
                        ORDER BY started_at_ms,id LIMIT 1
                        """, arguments: [meetingID, label, time, time])
            else { return nil }
            let start: Int64 = row["started_at_ms"], end: Int64 = row["ended_at_ms"]
            return Self(id: row["id"], interval: start..<end)
        }
    }

    struct Meeting: Sendable, Equatable {
        let start: Int64
        let end: Int64
        let revision: Int64
        let names: [String]
    }

    static func meeting(_ db: Database, id: Int64, revision: Int64?, scope: Scope) throws -> Meeting? {
        guard scope.apps == nil else { throw ArchiveError.denied }
        guard id > 0, revision.map({ $0 > 0 }) ?? true else { throw ArchiveError.invalid }
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT started_at_ms,ended_at_ms,transcript_revision,source_bundle_id,transcript_state,end_reason
                    FROM meetings WHERE id=?
                    """, arguments: [id])
        else { throw ArchiveError.missing }
        let start: Int64 = row["started_at_ms"]
        guard start >= (scope.since ?? .min) else { throw ArchiveError.denied }
        let current: Int64 = row["transcript_revision"]
        if let revision, current != revision { throw ArchiveError.revisionChanged }
        guard current > 0, let end: Int64 = row["ended_at_ms"], end > start,
            row["source_bundle_id"] as String? == "us.zoom.xos",
            row["transcript_state"] as String == "ready", row["end_reason"] as String? == "closed"
        else { return nil }
        // A moment within overlapping calls is ambiguous. Don't run a replay while a call is open.
        let collision = try Int.fetchOne(
            db,
            sql: """
                SELECT 1 FROM meetings WHERE id<>? AND
                  (ended_at_ms IS NULL OR (started_at_ms < ? AND ended_at_ms > ?)) LIMIT 1
                """, arguments: [id, end, start])
        guard collision == nil else { return nil }
        let observed = try String.fetchAll(
            db,
            sql: """
                SELECT display_name FROM meeting_participants WHERE meeting_id=? AND in_call=1
                ORDER BY display_name LIMIT 65
                """, arguments: [id])
        guard observed.count <= 64 else { return nil }
        let owners = [NSFullUserName()]
        let names = observed.filter {
            $0.count <= 80 && $0.split(whereSeparator: \.isWhitespace).count >= 2
                && SpeakerIdentitySanitizer.classify($0, ownerNames: owners) == .human
        }
        guard !names.isEmpty else { return nil }
        return Meeting(start: start, end: end, revision: current, names: names)
    }

    static func samples(
        _ db: Database, meeting: Meeting, meetingID: Int64, label: String?, near timeMS: Int64? = nil,
        focus: Focus? = nil, preview: Bool = false
    ) throws -> SamplePlan {
        // Time bounds and the partial call-window index keep this independent of archive age.
        // The app writes background stills for two purposes. Require both provenance records.
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT f.id,f.captured_at_ms,m.file_rel_path,
                    CASE WHEN ? THEN EXISTS(SELECT 1 FROM text_observations o
                        WHERE o.id=4*f.id AND o.text_content_id IS NOT NULL) ELSE 0 END AS has_vision
                FROM frames f INDEXED BY idx_frames_call_window_time
                JOIN background_captures b ON b.frame_id=f.id
                JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                JOIN media_chunks m ON m.id=f.media_chunk_id
                WHERE f.capture_kind='call_window' AND b.kind='call_window' AND b.watched_window_id IS NULL
                  AND f.captured_at_ms >= ? AND f.captured_at_ms < ? AND a.bundle_id='us.zoom.xos'
                  AND f.frame_index=0 AND m.kind='heic_still' AND m.status='finalized'
                  AND m.frame_count=1 AND m.display_id=f.display_id
                  AND m.pixel_width BETWEEN 160 AND 6144 AND m.pixel_height BETWEEN 90 AND 4096
                  AND m.pixel_height*m.pixel_width <= 12582912
                  AND m.byte_size BETWEEN 1 AND 16777216
                  AND EXISTS (SELECT 1 FROM transcript_chunks c WHERE c.meeting_id=? AND c.channel='system'
                          AND c.is_final=1 AND (? IS NULL OR c.speaker_label=?)
                          AND c.started_at_ms <= f.captured_at_ms AND c.ended_at_ms > f.captured_at_ms)
                ORDER BY f.captured_at_ms ASC,f.id ASC LIMIT 1800
                """, arguments: [preview, meeting.start, meeting.end, meetingID, label, label])
        let frames = rows.map { row in
            FrameRef(
                id: row["id"], time: row["captured_at_ms"], relative: row["file_rel_path"], indexed: row["has_vision"])
        }
        if preview {
            let candidates = try frames.count > 24 ? previewFrames(db, meetingID: meetingID, frames: frames) : frames
            // Give a deep link or clicked moment the first decode, then spread
            // the remaining work over the call. No extra scan while playing.
            var selected = select(candidates, near: timeMS, limit: 24)
            if let timeMS, timeMS >= 0,
                let closest = selected.indices.min(by: {
                    abs(selected[$0].time - timeMS) < abs(selected[$1].time - timeMS)
                })
            {
                selected.swapAt(0, closest)
            }
            return SamplePlan(frames: selected, omittedEvidence: selected.count < frames.count)
        }
        let selected = select(
            frames, near: label == nil ? nil : timeMS, limit: label == nil ? 48 : 12,
            interval: focus?.interval)
        return SamplePlan(frames: selected, omittedEvidence: false)
    }

    /// On a long call, spend each decode on a different unnamed turn. Prefer an indexed
    /// frame near its midpoint. Skipping even one eligible still disables label inference.
    private static func previewFrames(_ db: Database, meetingID: Int64, frames: [FrameRef]) throws -> [FrameRef] {
        let turns = try Row.fetchCursor(
            db,
            sql: """
                SELECT started_at_ms,ended_at_ms,speaker_label FROM transcript_chunks
                WHERE meeting_id=? AND channel='system' AND is_final=1
                ORDER BY started_at_ms,id LIMIT 4096
                """, arguments: [meetingID])
        var index = 0
        var selected: [FrameRef] = []
        while index < frames.count, let turn = try turns.next() {
            let start: Int64 = turn["started_at_ms"], end: Int64 = turn["ended_at_ms"]
            guard start >= 0, end > start, end - start >= 1500,
                SpeakerIdentitySanitizer.isGenericSpeakerLabel(turn["speaker_label"])
            else { continue }
            let midpoint = start + (end - start) / 2
            while index < frames.count && frames[index].time < start + 750 { index += 1 }
            let first = index
            while index < frames.count && frames[index].time <= end - 750 { index += 1 }
            let best = frames[first..<index].min {
                if $0.indexed != $1.indexed { return $0.indexed }
                return abs($0.time - midpoint) < abs($1.time - midpoint)
            }
            if let best { selected.append(best) }
        }
        return selected
    }

    /// Inspect both sides of the clicked instant first. Use the rest of the existing budget
    /// for evidence across the label, so a long meeting cannot crowd out the selected turn.
    static func select(_ frames: [FrameRef], near timeMS: Int64?, limit: Int, interval: Range<Int64>? = nil)
        -> [FrameRef]
    {
        guard !frames.isEmpty, limit >= 4 else { return Array(frames.prefix(max(0, limit))) }
        var picked = [Int]()
        if let timeMS {
            let next = frames.firstIndex { $0.time >= timeMS } ?? frames.endIndex
            if next < frames.endIndex { picked.append(next) }
            if next > 0 { picked.append(next - 1) }
            if next + 1 < frames.endIndex, frames[next].time == timeMS {
                picked.append(next + 1)
            }
        }
        // A speaker can change well before or after the clicked word. Sample both
        // ends and the interior of that turn before spreading the rest across the call.
        if let interval {
            picked.removeAll { !interval.contains(frames[$0].time) }
            let local = frames.indices.filter { interval.contains(frames[$0].time) && !picked.contains($0) }
            let budget = min(local.count, max(0, limit / 2 - picked.count))
            for i in 0..<budget {
                picked.append(local[i * (local.count - 1) / max(1, budget - 1)])
            }
        }
        let remaining = frames.indices.filter { !picked.contains($0) }
        let slots = limit - picked.count
        for i in 0..<min(remaining.count, slots) {
            let index = remaining.count <= slots ? i : i * (remaining.count - 1) / max(1, slots - 1)
            picked.append(remaining[index])
        }
        return picked.map { frames[$0] }
    }

    /// Orders indices by recursive midpoint bisection so any prefix spans the whole
    /// call (endpoints, middle, quarters, …) instead of clustering at the opening.
    static func spreadOrder(_ count: Int) -> [Int] {
        guard count > 0 else { return [] }
        if count == 1 { return [0] }
        var order = [0, count - 1]
        order.reserveCapacity(count)
        var queue = [(0, count - 1)]
        var head = 0
        while head < queue.count {
            let (lo, hi) = queue[head]
            head += 1
            guard hi - lo > 1 else { continue }
            let mid = lo + (hi - lo) / 2
            order.append(mid)
            queue.append((lo, mid))
            queue.append((mid, hi))
        }
        return order
    }

    /// No image work or OCR under a database transaction. All evidence is revalidated before returning.
    public static func collect(
        store: DatabaseStore, meetingID: Int64, revision: Int64?,
        scope: Scope, label: String? = nil, near timeMS: Int64? = nil
    ) async throws -> [SpeakerHint] {
        try await review(
            store: store, meetingID: meetingID, revision: revision, scope: scope, label: label, near: timeMS
        )
        .hints
    }

    public static func review(
        store: DatabaseStore, meetingID: Int64, revision: Int64?,
        scope: Scope, label: String?, near timeMS: Int64?
    ) async throws -> Review {
        try await review(
            store: store, meetingID: meetingID, revision: revision, scope: scope, label: label, near: timeMS,
            budget: nil, now: { ContinuousClock.now }, readCrop: nil)
    }

    /// Local display evidence only. A preview never enters attribution, export or voice learning.
    /// Recheck eligibility and the roster after image reads, even if there were no saved stills.
    package static func preview(
        store: DatabaseStore, meetingID: Int64, revision: Int64, near timeMS: Int64? = nil
    ) async throws -> (names: [String], hints: [SpeakerHint], complete: Bool)? {
        let visual = try await review(
            store: store, meetingID: meetingID, revision: revision, scope: Scope(), label: nil, near: timeMS,
            budget: .milliseconds(1500), now: { ContinuousClock.now }, readCrop: nil, preview: true)
        try Task.checkCancellation()
        return try await store.pool.read { db in
            guard let meeting = try meeting(db, id: meetingID, revision: revision, scope: Scope()) else { return nil }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT observed_at_ms,speaker_name FROM meeting_speaker_hints
                    WHERE meeting_id=? AND source='zoom_ax' AND observed_at_ms>=? AND observed_at_ms<?
                    ORDER BY observed_at_ms LIMIT 16385
                    """, arguments: [meetingID, meeting.start, meeting.end])
            guard rows.count <= 16384 else { return nil }
            let hints = rows.map {
                SpeakerHint(observedAtMS: $0["observed_at_ms"], speakerName: $0["speaker_name"], source: "zoom_ax")
            }
            return (meeting.names, hints + visual.hints, visual.scanComplete)
        }
    }

    static func review(
        store: DatabaseStore, meetingID: Int64, revision: Int64?,
        scope: Scope, label: String?, near timeMS: Int64?,
        budget: Duration?,
        now: @Sendable () -> ContinuousClock.Instant,
        readCrop: (@Sendable (CGImage, ContinuousClock.Instant) async -> FocusedBadgeReader.Outcome)?,
        preview: Bool = false
    ) async throws -> Review {
        guard scope.apps == nil else { throw ArchiveError.denied }
        let pair = try await store.pool.read { db -> (Meeting, SamplePlan, Focus?)? in
            guard let m = try meeting(db, id: meetingID, revision: revision, scope: scope) else { return nil }
            let focus = try Focus.find(db, meetingID: meetingID, label: label, near: timeMS)
            return (
                m,
                try samples(
                    db, meeting: m, meetingID: meetingID, label: label, near: timeMS, focus: focus, preview: preview),
                focus
            )
        }
        guard let (meetingInfo, plan, focus) = pair else {
            return Review(hints: [], incompleteTurnID: nil, scanComplete: false, framesPlanned: 0, framesExamined: 0)
        }
        let frames = plan.frames
        let deadline = now().advanced(by: budget ?? (label == nil ? .seconds(8) : .milliseconds(1100)))
        let reader = StillStore()
        // Only HUD popovers compete for the one interactive Vision slot. A whole-call
        // review owns one serial reader, so neither scan can starve the other.
        let badgeReader: FocusedBadgeReader = preview ? .preview : (label == nil ? FocusedBadgeReader() : .shared)
        let processingIndices = label == nil ? spreadOrder(frames.count) : Array(frames.indices)
        var found = [(index: Int, hint: SpeakerHint)]()
        var retries = 0
        var missing = Set(frames.filter { focus?.interval.contains($0.time) == true }.map(\.id))
        var framesExamined = 0
        var timedOut = false
        for originalIndex in processingIndices {
            let frame = frames[originalIndex]
            try Task.checkCancellation()
            if now() >= deadline {
                timedOut = true
                break
            }
            guard let file = try? store.paths.mediaFile(frame.relative),
                let image = try? reader.image(at: file)
            else { continue }
            let tile: CGRect?
            do { tile = try ZoomTile.badge(in: image) } catch { continue }
            guard let badge = tile else {
                framesExamined += 1
                continue
            }
            var match: String?
            if let existing = try await store.pool.read({ db -> String? in
                guard
                    let row = try Row.fetchOne(
                        db,
                        sql: """
                            SELECT c.body, c.layout_blob FROM text_observations o
                            JOIN text_contents c ON c.id=o.text_content_id
                            WHERE o.frame_id=? AND o.source_code=0 AND c.source_code=0
                            """, arguments: [frame.id]), let blob: Data = row["layout_blob"],
                    let lines = try? RCL1Codec.decode(blob)
                else { return nil }
                return ZoomTile.name(in: row["body"], lines: lines, badge: badge, roster: meetingInfo.names)
            }) {
                match = existing
            } else if preview ? retries < 4 : (label == nil || (missing.contains(frame.id) && retries < 3)),
                let crop = image.cropping(to: badge.toPixels(image))
            {
                if now() >= deadline {
                    timedOut = true
                    break
                }
                // A screen may have indexed text but no nameplate. Limit interactive
                // retries to tiny crops inside the selected turn. Never persist them.
                retries += 1
                let outcome: FocusedBadgeReader.Outcome
                if let readCrop {
                    outcome = await readCrop(crop, deadline)
                } else {
                    outcome = await badgeReader.readOutcome(crop, until: deadline)
                }
                try Task.checkCancellation()
                switch outcome {
                case .timedOut:
                    // Cached HUD evidence can still be useful while a prior popover is busy.
                    if label != nil { continue }
                    timedOut = true
                case .unavailable:
                    continue
                case .completed(let observation):
                    match = ZoomTile.name(
                        in: observation.text, lines: observation.lines,
                        badge: CGRect(x: 0, y: 0, width: 1, height: 1), roster: meetingInfo.names)
                }
                if timedOut { break }
            }
            // A partial preview may still describe a particular highlight, but must
            // never extrapolate it across a label with unreadable nameplates.
            if preview && match == nil { continue }
            framesExamined += 1
            if let match {
                missing.remove(frame.id)
                found.append((originalIndex, SpeakerHint(observedAtMS: frame.time, speakerName: match, source: source)))
            }
        }
        try Task.checkCancellation()
        let current = try await store.pool.read { db in
            try meeting(db, id: meetingID, revision: meetingInfo.revision, scope: scope)
        }
        guard meetingInfo == current else { throw ArchiveError.revisionChanged }
        let orderedHints = label == nil ? found.sorted { $0.index < $1.index }.map(\.hint) : found.map(\.hint)
        let incomplete = meetingInfo.names.count > 1 && !missing.isEmpty
        let scanComplete =
            !plan.omittedEvidence && !timedOut && (preview || !frames.isEmpty) && framesExamined == frames.count
        return Review(
            hints: orderedHints,
            incompleteTurnID: incomplete ? focus?.id : nil,
            scanComplete: scanComplete,
            framesPlanned: frames.count,
            framesExamined: framesExamined)
    }
}

/// A cold Vision compiler can outlive a popover. Allow only one pending crop at
/// a time, stop waiting at the HUD deadline, and discard late results.
actor FocusedBadgeReader {
    enum Outcome: Sendable {
        case completed(Observation)
        case unavailable
        case timedOut
    }

    static let shared = FocusedBadgeReader()
    static let preview = FocusedBadgeReader()
    private var busy = false

    func readOutcome(_ image: CGImage, until deadline: ContinuousClock.Instant) async -> Outcome {
        guard !busy, !Task.isCancelled, ContinuousClock.now < deadline else { return .timedOut }
        busy = true
        let (stream, output) = AsyncStream<Outcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let work = Task {
            defer {
                busy = false
                output.finish()
            }
            guard !Task.isCancelled else { return }
            do {
                let observation = try await VisionOCREngine().recognize(image)
                output.yield(ContinuousClock.now < deadline ? .completed(observation) : .timedOut)
            } catch {
                output.yield(.unavailable)
            }
        }
        let timeout = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                output.yield(.timedOut)
                output.finish()
            } catch {}
        }
        defer {
            work.cancel()
            timeout.cancel()
        }
        for await result in stream { return result }
        return .timedOut
    }
}

private extension CGRect {
    func toPixels(_ image: CGImage) -> CGRect {
        CGRect(
            x: minX * CGFloat(image.width), y: minY * CGFloat(image.height),
            width: width * CGFloat(image.width), height: height * CGFloat(image.height)
        ).integral
    }
}

/// Printed Zoom nameplates change position when the gallery reorders. Detect the highlighted
/// rectangle afresh, then require a unique, exact in-call name in its lower-left corner.
enum ZoomTile {
    private struct Run { let y: Int; let left: Int; let right: Int }

    static func badge(in image: CGImage) throws -> CGRect? {
        guard image.width >= 160, image.height >= 90, image.width <= 6144, image.height <= 4096 else { return nil }
        let scale = max(1, Double(max(image.width, image.height)) / 800)
        let w = Int(Double(image.width) / scale), h = Int(Double(image.height) / scale)
        guard w >= 100, h >= 64 else { return nil }
        let ctx = try StillStore.canvas(width: w, height: h)
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let tile = outline(ctx, w, h) else { return nil }
        // Pixel origins for CGImage crops and archived RCL1 boxes are upper-left.
        let bw = min(tile.width * 0.88, 320 / scale)
        let bh = min(tile.height * 0.32, 54 / scale)
        guard bw * scale >= 68, bh * scale >= 16 else { return nil }
        return CGRect(
            x: tile.minX / Double(w), y: (tile.maxY - bh) / Double(h), width: bw / Double(w), height: bh / Double(h))
    }

    private static func outline(_ ctx: CGContext, _ w: Int, _ h: Int) -> CGRect? {
        guard ctx.bitsPerPixel == 32, ctx.bytesPerRow >= w * 4, let raw = ctx.data else { return nil }
        defer { withExtendedLifetime(ctx) {} }
        let pixels = raw.assumingMemoryBound(to: UInt8.self)
        let stride = ctx.bytesPerRow
        func green(_ x: Int, _ y: Int) -> Bool {
            let pos = stride * y + 4 * x
            let r = Int(pixels[pos]), g = Int(pixels[pos + 1]), b = Int(pixels[pos + 2])
            // Scaling and 4:2:0 subsampling can dilute an edge to a single green-tinted column.
            return g >= 95 && g - r >= 31 && g - b >= 23 && abs(r - b) <= 100
        }
        // Require two long parallel edges, two matching sides and a non-filled 16:9 interior.
        var runs = [Run]()
        for y in 0..<h {
            var first = -1, last = -1
            for x in 0...w {
                if x < w && green(x, y) {
                    if first < 0 { first = x }
                    last = x
                } else if first >= 0 && (x == w || x - last > 2) {
                    if last - first >= 44 {
                        if runs.count >= 120 { return nil }
                        runs.append(Run(y: y, left: first, right: last))
                    }
                    first = -1
                }
            }
        }
        func side(_ x: Int, _ start: Int, _ end: Int) -> Int? {
            for column in max(0, x - 11)...min(w - 1, x + 11) {
                var count = 0
                for y in start...end where green(column, y) { count += 1 }
                if count * 5 >= (end - start + 1) * 4 { return column }
            }
            return nil
        }
        var rect: CGRect?
        for (i, top) in runs.enumerated() {
            for bottom in runs.dropFirst(i + 1) {
                let height = bottom.y - top.y
                guard height >= 25, abs(bottom.left - top.left) <= 16, abs(bottom.right - top.right) <= 16,
                    let left = side(min(top.left, bottom.left), top.y, bottom.y),
                    let right = side(max(top.right, bottom.right), top.y, bottom.y),
                    (1.62...1.94).contains(Double(right - left) / Double(height))
                else { continue }
                let middle = top.y + height / 2
                guard !(left + 10..<right - 10).allSatisfy({ green($0, middle) }) else { continue }
                let next = CGRect(x: left, y: top.y, width: right - left + 1, height: height + 1)
                if let rect, abs(rect.midX - next.midX) > 6 || abs(rect.midY - next.midY) > 6 { return nil }
                rect = next
            }
        }
        return rect
    }

    static func name(in body: String, lines: [LineBox], badge: CGRect, roster: [String]) -> String? {
        func key(_ s: String) -> String {
            s.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(
                separator: " ")
        }
        let bytes = Array(body.utf8)
        let allowed = Dictionary(grouping: roster, by: key)
        var names = Set<String>()
        for line in lines {
            let r = line.rect(width: 1, height: 1)
            let box = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
            guard box.width > 0, box.height > 0, badge.contains(CGPoint(x: box.midX, y: box.midY)),
                box.minX <= badge.minX + badge.width * 0.32, box.minX >= badge.minX - badge.width * 0.035,
                box.midY >= badge.minY + badge.height * 0.28
            else { continue }
            let start = Int(line.start), end = start + Int(line.length)
            guard end <= bytes.count, end > start, line.length <= 320,
                let s = String(bytes: bytes[start..<end], encoding: .utf8),
                let match = allowed[key(s)], match.count == 1
            else { continue }
            names.insert(match[0])
        }
        return names.count == 1 ? names.first : nil
    }
}
