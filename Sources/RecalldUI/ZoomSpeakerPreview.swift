import Foundation
import RecalldMedia

/// Local annotations only. Keep the original speaker key for playback, renaming,
/// copying and export. Seeing a name in a roster alone is never a voice match.
public enum ZoomSpeakerPreview: Sendable, Equatable {
    case highlighted(String)
    case likely(String)

    var caption: String {
        switch self {
        case .highlighted(let name): "Zoom highlighted \(name)"
        case .likely(let name): "Likely \(name)"
        }
    }

    static func eligible(_ detail: MeetingDetail) -> Bool {
        detail.sourceBundleID == "us.zoom.xos" && detail.transcriptRevision > 0
            && !detail.participants.isEmpty
            && detail.chunks.contains {
                $0.channel == "system" && SpeakerIdentitySanitizer.isGenericSpeakerLabel($0.speaker)
            }
    }

    static func resolve(
        chunks: [TranscriptChunk], names: [String], hints: [SpeakerHint], complete: Bool
    ) -> [Int64: Self] {
        guard !hints.isEmpty else { return [:] }
        func key(_ value: String) -> String {
            value.precomposedStringWithCanonicalMapping.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let roster = Dictionary(grouping: names, by: key)
        let remote = chunks.filter { $0.channel == "system" }.sorted { $0.startMS < $1.startMS }
        // Suppress only the overlapping turns. A bad seam must not hide the
        // rest of the meeting or permit a label-wide guess over that seam.
        var ambiguous = Set<Int64>()
        var furthest: TranscriptChunk?
        for turn in remote {
            if let furthest, turn.startMS < furthest.endMS {
                ambiguous.insert(furthest.id)
                ambiguous.insert(turn.id)
            }
            if turn.endMS > (furthest?.endMS ?? .min) { furthest = turn }
        }
        var byLabel: [String: Set<String>] = [:]
        var byPerson: [String: Set<String>] = [:]
        var byTurn: [Int64: Set<String>] = [:]
        var interior: [Int64: Int64] = [:]
        var index = 0
        for hint in hints.sorted(by: { $0.observedAtMS < $1.observedAtMS }) {
            guard hint.source == "zoom_ax" || hint.source == ZoomSpeakerCues.source else { continue }
            let time = hint.observedAtMS
            while index < remote.count && remote[index].endMS <= time { index += 1 }
            guard index < remote.count else { break }
            let turn = remote[index]
            guard turn.startMS <= time else { continue }
            let person = key(hint.speakerName)
            // Even a short turn or a boundary observation can contradict a
            // proposed cluster identity. Only interior evidence can support one.
            byLabel[turn.speaker, default: []].insert(person)
            byPerson[person, default: []].insert(turn.speaker)
            byTurn[turn.id, default: []].insert(person)
            if !ambiguous.contains(turn.id), turn.startMS >= 0, time - turn.startMS >= 750,
                turn.endMS - time >= 750, interior[turn.id] == nil
            {
                interior[turn.id] = time
            }
        }
        let assigned = Set(
            remote.filter { !SpeakerIdentitySanitizer.isGenericSpeakerLabel($0.speaker) }.map { key($0.speaker) })
        var result: [Int64: Self] = [:]
        for (label, turns) in Dictionary(grouping: remote, by: \.speaker)
        where SpeakerIdentitySanitizer.isGenericSpeakerLabel(label) {
            var votes: [Int64] = []
            for turn in turns {
                guard let time = interior[turn.id], let seen = byTurn[turn.id], seen.count == 1,
                    let person = seen.first, let matches = roster[person], matches.count == 1
                else { continue }
                result[turn.id] = .highlighted(matches[0])
                votes.append(time)
            }
            // Apply a provisional heading to unobserved turns only for an unambiguous
            // numbered cluster. A few samples cannot stand for an hour of conversation.
            guard complete, !turns.contains(where: { ambiguous.contains($0.id) }),
                label.lowercased().hasPrefix("speaker "), let seen = byLabel[label], seen.count == 1,
                let person = seen.first, byPerson[person]?.count == 1, !assigned.contains(person),
                let matches = roster[person], matches.count == 1,
                votes.count >= 2, votes.count * 2 >= turns.count,
                let first = votes.first, let last = votes.last, last - first >= 5000
            else { continue }
            for turn in turns where result[turn.id] == nil { result[turn.id] = .likely(matches[0]) }
        }
        return result
    }
}

extension HUDArchive {
    public func speakerPreviews(for meeting: MeetingDetail, near timeMS: Int64? = nil) async -> [Int64:
        ZoomSpeakerPreview]
    {
        guard ZoomSpeakerPreview.eligible(meeting), !Task.isCancelled,
            let evidence = try? await ZoomSpeakerCues.preview(
                store: store, meetingID: meeting.id, revision: meeting.transcriptRevision, near: timeMS),
            !Task.isCancelled
        else { return [:] }
        return ZoomSpeakerPreview.resolve(
            chunks: meeting.chunks, names: evidence.names, hints: evidence.hints, complete: evidence.complete)
    }
}

extension SpeakerSuggestionSheet {
    /// A focused scan may cover different turns from the initial view. Preserve
    /// disagreements and incomplete readings. Never let a preview opt into learning.
    func reviewing(_ previews: [Int64: ZoomSpeakerPreview], in meeting: MeetingDetail) -> Self {
        guard meeting.sourceBundleID == "us.zoom.xos", SpeakerIdentitySanitizer.isGenericSpeakerLabel(selectedLabel)
        else { return self }
        var evidence = zoomTurns
        var names: Set<String> = []
        for chunk in meeting.chunks
        where chunk.channel == "system" && (chunk.speaker == selectedLabel || chunk.channelBadge == selectedLabel) {
            guard case .highlighted(let name) = previews[chunk.id] else { continue }
            names.insert(name.lowercased())
            switch evidence[chunk.id] {
            case nil: evidence[chunk.id] = .highlighted(name)
            case .highlighted(let other) where other.lowercased() != name.lowercased():
                evidence[chunk.id] = .conflicting
            default: break
            }
        }
        guard !names.isEmpty || meeting.participants.count > 1 else { return self }
        for case .highlighted(let name) in evidence.values { names.insert(name.lowercased()) }
        let mixed = names.count > 1 || evidence.values.contains(.conflicting)
        return Self(
            selectedLabel: selectedLabel, metrics: metrics, hasCentroid: hasCentroid, defaultLearnVoice: false,
            remoteLabelCount: remoteLabelCount, namedHumanCount: namedHumanCount,
            filteredNonHumanCount: filteredNonHumanCount,
            guidanceNote: mixed
                ? "Zoom highlighted different people under this label. Check one segment at a time." : guidanceNote,
            suggested: mixed ? [] : suggested, seenInCall: seenInCall, invitedOnly: invitedOnly,
            knownVoices: knownVoices, zoomTurns: evidence)
    }
}
