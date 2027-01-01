import CoreGraphics
import Foundation
import RecalldCore
import Synchronization
import Vision

/// The capture ring owns each slot. A ticket can neither revive an evicted
/// result nor carry a pixel buffer into an asynchronous OCR job.
package final class LiveVisionSlot: Sendable {
    private struct State {
        var retired = false
        var key: LiveVisionReuse.Key?
        var value: LiveVisionReuse.Result?
    }
    private let state = Mutex(State())

    package init() {}

    package func retire() {
        state.withLock { $0 = State(retired: true) }
    }

    /// Mark the context before duplicate detection or batching, without
    /// publishing a result for work that was skipped or is still in flight.
    package func prepare(_ key: LiveVisionReuse.Key) {
        state.withLock {
            guard !$0.retired else { return }
            if let existing = $0.key, existing != key {
                $0 = State(retired: true)
            } else {
                $0.key = key
            }
        }
    }

    /// A missing context is a boundary. A known empty slot may be crossed.
    package func available(for key: LiveVisionReuse.Key) -> Bool? {
        state.withLock { $0.key == key ? $0.value != nil : nil }
    }

    fileprivate func read(_ key: LiveVisionReuse.Key) -> LiveVisionReuse.Result? {
        state.withLock { $0.key == key ? $0.value : nil }
    }

    fileprivate func save(_ value: VisionCoverage, hebrew: LiveVisionReuse.Hebrew?, key: LiveVisionReuse.Key) {
        guard value.observation.text.utf8.count <= 65_536, value.observation.lines.count <= 512,
            value.latinWords.count <= 4096
        else { return }
        state.withLock {
            guard !$0.retired, $0.key == nil || $0.key == key else { return }
            $0 = State(key: key, value: .init(primary: value, hebrew: hebrew))
        }
    }
}

package struct LiveVisionReuse: Sendable {
    /// Holds only the completed observation and the identity of its model load.
    /// Never retain a worker, a detection bitmap or a model through a ring slot.
    final class Hebrew: Sendable {
        let observation: Observation
        let worker: Int
        let generation: UUID

        init?(observation: Observation, worker: Int, generation: UUID) {
            guard observation.text.utf8.count <= 65_536, observation.lines.count <= 512 else { return nil }
            self.observation = observation
            self.worker = worker
            self.generation = generation
        }
    }

    struct Result: Sendable {
        let primary: VisionCoverage
        let hebrew: Hebrew?
    }

    package struct Key: Sendable, Equatable {
        let segmentID, chunkID: Int64
        let keyboard, app, script, bilingual: Bool

        package init(segmentID: Int64, chunkID: Int64, hints: OCRHints) {
            self.segmentID = segmentID
            self.chunkID = chunkID
            keyboard = hints.hebrewKeyboard
            app = hints.hebrewApp
            script = hints.hebrewScript
            bilingual = hints.alwaysBilingual
        }
    }

    private let key: Key
    private let target: LiveVisionSlot
    private let source: LiveVisionSlot?
    private let sourceHeight: Int
    let changedRows: Range<Int>
    var recordsRows: Bool { changedRows.count <= sourceHeight / 2 }

    func matches(_ hints: OCRHints) -> Bool {
        hints.source == .liveRing && key == Key(segmentID: key.segmentID, chunkID: key.chunkID, hints: hints)
    }

    package init(key: Key, target: LiveVisionSlot, sourceHeight: Int) {
        self.init(key: key, target: target, sourceHeight: sourceHeight, source: nil, changedRows: 0..<0)
    }

    package init(key: Key, target: LiveVisionSlot, sourceHeight: Int, source: LiveVisionSlot?, changedRows: Range<Int>)
    {
        self.key = key
        self.target = target
        self.sourceHeight = sourceHeight
        self.source = source
        self.changedRows = changedRows
    }

    func previous(size: CGSize, maxWidth: Int) -> VisionCoverage? {
        match(size: size, maxWidth: maxWidth)?.primary
    }

    func exact(size: CGSize, maxWidth: Int) -> Result? {
        guard changedRows.isEmpty else { return nil }
        return match(size: size, maxWidth: maxWidth)
    }

    private func match(size: CGSize, maxWidth: Int) -> Result? {
        guard let value = source?.read(key), value.primary.size == size, value.primary.maxWidth == maxWidth else {
            return nil
        }
        return value
    }

    func save(_ result: VisionCoverage, hebrew: Hebrew? = nil) {
        target.save(result, hebrew: hebrew, key: key)
    }

    /// Pixel proof is in full-resolution, top-left NV12 coordinates. Require an
    /// additional 32 prepared pixels on either side for chroma, resampling and context.
    func unchanged(_ rect: CGRect, height: CGFloat) -> Bool {
        guard height > 0, sourceHeight > 0, rect.minY >= 0, rect.maxY <= height, !rect.isEmpty else { return false }
        let ratio = CGFloat(sourceHeight) / height
        return (rect.maxY + 32) * ratio <= CGFloat(changedRows.lowerBound)
            || (rect.minY - 32) * ratio >= CGFloat(changedRows.upperBound)
    }
}

struct VisionCoverage: Sendable {
    struct Row: Sendable {
        let candidate: RecognizedText
        let words: Range<Int>
    }

    let observation: Observation
    let latinRegions, latinWords, strictASCII: [CGRect]
    let size: CGSize
    let maxWidth: Int
    let rows: [CGRect: Row]
}
