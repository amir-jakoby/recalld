import Foundation

/// Conservative classification of a meeting participant or speaker string.
public enum ParticipantKind: String, Sendable, Equatable {
    case human
    case emailOnly
    case bot
    case roomOrResource
    case owner
    case placeholder
}

/// Raw participant row from `meeting_participants` (v10 schema).
public struct RosterParticipantInput: Sendable, Equatable {
    public let displayName: String
    public let email: String?
    public let invited: Bool
    public let inCall: Bool

    public init(displayName: String, email: String? = nil, invited: Bool = false, inCall: Bool = false) {
        self.displayName = displayName
        self.email = email
        self.invited = invited
        self.inCall = inCall
    }
}

/// Deduplicated, sanitized participant ready for ranking and HUD display.
public struct CanonicalParticipant: Sendable, Equatable {
    public let displayName: String
    public let email: String?
    public let invited: Bool
    public let inCall: Bool
    public let kind: ParticipantKind
    public let aliases: [String]
    /// True when an `in_call` short name was correlated with a unique `invited` email local-part
    /// (supporting provenance only, never proof of voice identity).
    public let correlatedViaEmailLocalPart: Bool

    public init(
        displayName: String, email: String? = nil, invited: Bool, inCall: Bool,
        kind: ParticipantKind, aliases: [String] = [], correlatedViaEmailLocalPart: Bool = false
    ) {
        self.displayName = displayName
        self.email = email
        self.invited = invited
        self.inCall = inCall
        self.kind = kind
        self.aliases = aliases
        self.correlatedViaEmailLocalPart = correlatedViaEmailLocalPart
    }
}

/// Minimal chunk input needed for span-based speaker analysis and representative sample selection.
public struct SpeakerChunkInput: Sendable, Equatable {
    public let index: Int
    public let id: Int64
    public let startMS: Int64
    public let endMS: Int64
    public let channel: String
    public let speakerLabel: String
    public let text: String

    public init(
        index: Int, id: Int64, startMS: Int64, endMS: Int64,
        channel: String, speakerLabel: String, text: String
    ) {
        self.index = index
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.speakerLabel = speakerLabel
        self.text = text
    }
}

/// Per-meeting centroid from a prior meeting used for cross-meeting grounded suggestions.
public struct PriorMeetingSpeakerCentroid: Sendable, Equatable {
    public let meetingID: Int64
    public let speakerLabel: String
    public let embedding: [Float]
    /// Clean human display name independently corroborated by the prior meeting (either an explicit
    /// non-generic `speaker_label` or a sole clean `in_call` human participant when that meeting had
    /// only one remote cluster).
    public let corroboratedName: String?
    /// True when `corroboratedName` came from a non-generic speaker label (e.g. prior manual rename
    /// or verified AX), false when inferred only from a prior meeting's sole `in_call` roster.
    public let explicitlyNamedInPriorMeeting: Bool

    public init(
        meetingID: Int64, speakerLabel: String, embedding: [Float],
        corroboratedName: String?, explicitlyNamedInPriorMeeting: Bool
    ) {
        self.meetingID = meetingID
        self.speakerLabel = speakerLabel
        self.embedding = embedding
        self.corroboratedName = corroboratedName
        self.explicitlyNamedInPriorMeeting = explicitlyNamedInPriorMeeting
    }
}

/// Span-based summary of one remote speaker label inside a meeting.
/// `spanMS` sums chunk spans (not uninterrupted speech; VAD windows and overlaps apply).
public struct SpeakerClusterMetrics: Sendable, Equatable {
    public let label: String
    public let chunkCount: Int
    public let spanMS: Int64
    public let spanShare: Double
    public let shortChunkCount: Int
    public let substantialChunkCount: Int
    public let uniqueTextCount: Int
    public let repeatRatio: Double
    public let isTinyCluster: Bool
    public let isMostlyFragmentNoise: Bool
    public let representativeChunkIndex: Int?
    public let representativeChunkID: Int64?

    public init(
        label: String, chunkCount: Int, spanMS: Int64, spanShare: Double,
        shortChunkCount: Int, substantialChunkCount: Int, uniqueTextCount: Int,
        repeatRatio: Double, isTinyCluster: Bool, isMostlyFragmentNoise: Bool,
        representativeChunkIndex: Int?, representativeChunkID: Int64?
    ) {
        self.label = label
        self.chunkCount = chunkCount
        self.spanMS = spanMS
        self.spanShare = spanShare
        self.shortChunkCount = shortChunkCount
        self.substantialChunkCount = substantialChunkCount
        self.uniqueTextCount = uniqueTextCount
        self.repeatRatio = repeatRatio
        self.isTinyCluster = isTinyCluster
        self.isMostlyFragmentNoise = isMostlyFragmentNoise
        self.representativeChunkIndex = representativeChunkIndex
        self.representativeChunkID = representativeChunkID
    }
}

public enum SpeakerSuggestionSource: String, Sendable, Equatable {
    case savedVoiceprint
    case uncertainVoiceprint
    case priorMeetingVoice
    case sameMeetingSimilarVoice
    case zoomTile
    case zoomAXOverlap
    case soleInCallDominant
    case seenInCall
    case invitedOnly
    case invitedEmailOnly
    case knownVoice
}

public struct SpeakerSuggestionItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let source: SpeakerSuggestionSource
    public let detail: String
    public let requiresConfirmation: Bool
    public let alreadyAssignedInMeeting: Bool
    public let isEmailOnly: Bool
    public let distance: Float?

    public init(
        name: String, source: SpeakerSuggestionSource, detail: String,
        requiresConfirmation: Bool = true, alreadyAssignedInMeeting: Bool = false,
        isEmailOnly: Bool = false, distance: Float? = nil
    ) {
        self.id = "\(source.rawValue)|\(name.lowercased())"
        self.name = name
        self.source = source
        self.detail = detail
        self.requiresConfirmation = requiresConfirmation
        self.alreadyAssignedInMeeting = alreadyAssignedInMeeting
        self.isEmailOnly = isEmailOnly
        self.distance = distance
    }
}

/// Complete, separated, click-to-confirm suggestion context for one selected remote speaker label.
public struct SpeakerSuggestionSheet: Sendable, Equatable {
    public enum TurnEvidence: Sendable, Equatable {
        case highlighted(String)
        case conflicting
        case incomplete
    }
    public let zoomTurns: [Int64: TurnEvidence]
    public let selectedLabel: String
    public let metrics: SpeakerClusterMetrics?
    public let hasCentroid: Bool
    public let defaultLearnVoice: Bool
    public let remoteLabelCount: Int
    public let namedHumanCount: Int
    public let filteredNonHumanCount: Int
    public let guidanceNote: String?
    public let suggested: [SpeakerSuggestionItem]
    public let seenInCall: [SpeakerSuggestionItem]
    public let invitedOnly: [SpeakerSuggestionItem]
    public let knownVoices: [SpeakerSuggestionItem]

    public init(
        selectedLabel: String, metrics: SpeakerClusterMetrics? = nil,
        hasCentroid: Bool = false, defaultLearnVoice: Bool = false,
        remoteLabelCount: Int = 0, namedHumanCount: Int = 0,
        filteredNonHumanCount: Int = 0, guidanceNote: String? = nil,
        suggested: [SpeakerSuggestionItem] = [],
        seenInCall: [SpeakerSuggestionItem] = [],
        invitedOnly: [SpeakerSuggestionItem] = [],
        knownVoices: [SpeakerSuggestionItem] = [],
        zoomTurns: [Int64: TurnEvidence] = [:]
    ) {
        self.selectedLabel = selectedLabel
        self.metrics = metrics
        self.hasCentroid = hasCentroid
        self.defaultLearnVoice = defaultLearnVoice
        self.remoteLabelCount = remoteLabelCount
        self.namedHumanCount = namedHumanCount
        self.filteredNonHumanCount = filteredNonHumanCount
        self.guidanceNote = guidanceNote
        self.suggested = suggested
        self.seenInCall = seenInCall
        self.invitedOnly = invitedOnly
        self.knownVoices = knownVoices
        self.zoomTurns = zoomTurns
    }

    public var isEmpty: Bool {
        suggested.isEmpty && seenInCall.isEmpty && invitedOnly.isEmpty && knownVoices.isEmpty && zoomTurns.isEmpty
    }

    /// A label's majority can be a different person from the one highlighted in this turn.
    /// Keep a single observation local to that turn and never use it to enroll a voice.
    public func suggestions(forTurn id: Int64?) -> [SpeakerSuggestionItem] {
        guard let id, let observation = zoomTurns[id] else { return suggested }
        switch observation {
        case .conflicting, .incomplete: return []
        case .highlighted(let name):
            return [
                SpeakerSuggestionItem(
                    name: name, source: .zoomTile,
                    detail: "Zoom highlighted this person during this segment. Listen to confirm.")
            ]
        }
    }
}

/// Conservative offline sanitizer, homoglyph detector, and duplicate alias resolver for meeting
/// participants and speaker hints. Never performs network calls and never mutates real names.
public enum SpeakerIdentitySanitizer {
    /// Common Cyrillic and Greek letters visually confusable with Latin characters.
    /// Used ONLY to produce a detection skeleton for bot/room/placeholder checks — never shown to users.
    private static let confusableToLatin: [UnicodeScalar: Character] = [
        // Cyrillic uppercase & lowercase lookalikes
        "\u{0410}": "a", "\u{0430}": "a",  // А, а
        "\u{0412}": "b", "\u{0432}": "b",  // В, в
        "\u{0421}": "c", "\u{0441}": "c",  // С, с
        "\u{0415}": "e", "\u{0435}": "e",  // Е, е
        "\u{0401}": "e", "\u{0451}": "e",  // Ё, ё
        "\u{041D}": "h", "\u{043D}": "h",  // Н, н
        "\u{0406}": "i", "\u{0456}": "i",  // І, і
        "\u{0407}": "i", "\u{0457}": "i",  // Ї, ї
        "\u{0408}": "j", "\u{0458}": "j",  // Ј, ј
        "\u{041A}": "k", "\u{043A}": "k",  // К, к
        "\u{041C}": "m", "\u{043C}": "m",  // М, м
        "\u{041E}": "o", "\u{043E}": "o",  // О, о
        "\u{0420}": "p", "\u{0440}": "p",  // Р, р
        "\u{0405}": "s", "\u{0455}": "s",  // Ѕ, ѕ
        "\u{0422}": "t", "\u{0442}": "t",  // Т, т
        "\u{0425}": "x", "\u{0445}": "x",  // Х, х
        "\u{0423}": "y", "\u{0443}": "y",  // У, у
        // Greek uppercase & lowercase lookalikes
        "\u{0391}": "a", "\u{03B1}": "a",  // Α, α
        "\u{0392}": "b", "\u{03B2}": "b",  // Β, β
        "\u{0395}": "e", "\u{03B5}": "e",  // Ε, ε
        "\u{0397}": "h",  // Η
        "\u{0399}": "i", "\u{03B9}": "i",  // Ι, ι
        "\u{039A}": "k", "\u{03BA}": "k",  // Κ, κ
        "\u{039C}": "m",  // Μ
        "\u{039D}": "n",  // Ν
        "\u{039F}": "o", "\u{03BF}": "o",  // Ο, ο
        "\u{03A1}": "p", "\u{03C1}": "p",  // Ρ, ρ
        "\u{03A4}": "t",  // Τ
        "\u{03A7}": "x", "\u{03C7}": "x",  // Χ, χ
        "\u{03A5}": "y", "\u{03C5}": "y",  // Υ, υ
    ]

    private static let botKeywords: [String] = [
        "notetaker", "note taker", "note-taker", "meeting assistant", "ai assistant",
        "ai companion", "ai notes", "transcriber", "transcription", "call recorder",
        "meeting recorder", "recording bot", "scribe", "otter.ai", "otterpilot",
        "fireflies", "read.ai", "read ai", "fathom", "grain.com", "gong.io",
        "avoma", "tl;dv", "tldv", "supernormal", "krisp", "fellow.app", "tactiq",
        "circleback", "granola", "jamie ai", "meetgeek", "bluedot", "sybill",
        "gemini notes", "zoom ai", "copilot", "bot",
    ]

    private static let botEmailDomains: [String] = [
        "fireflies.ai", "otter.ai", "read.ai", "fathom.video", "grain.com",
        "avoma.com", "tldv.io", "meetgeek.ai", "supernormal.com", "gong.io",
        "circleback.ai", "fellow.app",
    ]

    private static let roomKeywords: [String] = [
        "conference room", "meeting room", "zoom room", "teams room", "boardroom",
        "huddle room", "google meet hardware", "polycom", "cisco room", "webex room",
        "auditorium", "lobby", "war room", "resource.calendar.google.com",
    ]

    private static let exactPlaceholders: Set<String> = [
        "you", "me", "self", "host", "co-host", "cohost", "guest", "anonymous",
        "unknown", "user", "participant", "caller", "dial-in", "dial in", "phone",
        "remote", "system", "speaker", "audio", "video", "iphone", "ipad", "android",
        "macbook", "desktop", "web", "none", "n/a", "connecting", "reconnecting",
        "zoom", "zoom meeting", "zoom user", "meet user", "teams user",
        "mute", "unmute", "stop video", "start video", "participants", "share",
        "share screen", "chat", "record", "leave", "end", "more", "reactions",
        "security", "view", "gallery", "talking", "speaking", "active speaker",
    ]

    /// True if `label` is a generic/unnamed transcript speaker label (`Speaker N`, `remote`, `System`, `""`).
    public static func isGenericSpeakerLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower == "remote" || lower == "system" || lower == "me" || lower == "unknown" || lower == "speaker" {
            return true
        }
        if lower.hasPrefix("speaker ") {
            let suffix = lower.dropFirst("speaker ".count).trimmingCharacters(in: .whitespaces)
            return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
        }
        return false
    }

    /// Folds visually confusable Cyrillic/Greek characters to Latin and strips zero-width formatters
    /// strictly for bot/room/placeholder detection.
    public static func confusableFoldedLower(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            // Skip zero-width joiners / invisible directional markers used in spoofing or BiDi isolation.
            if scalar.value == 0x200B || scalar.value == 0x200C || scalar.value == 0x200D
                || scalar.value == 0xFEFF || (0x2066...0x2069).contains(scalar.value)
                || scalar.value == 0x200E || scalar.value == 0x200F
            {
                continue
            }
            if let mapped = confusableToLatin[scalar] {
                out.append(mapped)
            } else {
                out.append(Character(scalar))
            }
        }
        return out.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects a single token mixing Latin letters with Cyrillic/Greek confusable letters
    /// (e.g., `"Оttеr"` using Cyrillic `О`/`е` inside a Latin word). Pure Cyrillic, pure Hebrew,
    /// or separate words in two scripts (e.g. `"Alex / אלכס"`) return `false`.
    public static func hasMixedConfusableScriptToken(_ raw: String) -> Bool {
        let tokens = raw.split { !$0.isLetter }
        for token in tokens {
            var hasLatin = false
            var hasConfusableOther = false
            for scalar in token.unicodeScalars {
                if (0x0041...0x005A).contains(scalar.value) || (0x0061...0x007A).contains(scalar.value) {
                    hasLatin = true
                } else if confusableToLatin[scalar] != nil {
                    hasConfusableOther = true
                }
            }
            if hasLatin && hasConfusableOther {
                return true
            }
        }
        return false
    }

    public static func looksLikeEmail(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains(".") else { return false }
        return !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
    }

    /// Classifies a display name (and optional email) conservatively.
    public static func classify(
        _ rawName: String,
        email: String? = nil,
        ownerNames: [String] = [],
        ownerEmails: [String] = []
    ) -> ParticipantKind {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = confusableFoldedLower(trimmed)
        let lowerEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if trimmed.isEmpty {
            if let lowerEmail, looksLikeEmail(lowerEmail) {
                return classifyEmail(lowerEmail, ownerEmails: ownerEmails)
            }
            return .placeholder
        }

        // Owner check: explicit (me)/(you) tags, macOS full username, or matching owner email.
        if folded.contains("(me)") || folded.contains("(you)") || folded == "me" || folded == "you" {
            return .owner
        }
        let cleanOwnerNames =
            ownerNames
            .map { confusableFoldedLower($0) }
            .filter { $0.count >= 2 }
        if cleanOwnerNames.contains(folded) {
            return .owner
        }
        let cleanOwnerEmails = Set(ownerEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if let lowerEmail, cleanOwnerEmails.contains(lowerEmail) {
            return .owner
        }
        if looksLikeEmail(trimmed) {
            return classifyEmail(trimmed.lowercased(), ownerEmails: ownerEmails)
        }

        // Room/resource email domain check even when display name looks ordinary.
        if let lowerEmail {
            if lowerEmail.contains("resource.calendar.google.com") || lowerEmail.contains("group.calendar.google.com") {
                return .roomOrResource
            }
            if let domain = lowerEmail.split(separator: "@").last.map(String.init),
                botEmailDomains.contains(where: { domain == $0 || domain.hasSuffix(".\($0)") })
            {
                return .bot
            }
            let localPart = lowerEmail.split(separator: "@").first.map(String.init) ?? ""
            if localPart.contains("notetaker") || localPart.contains("noreply") || localPart.contains("no-reply")
                || localPart.hasSuffix("-bot") || localPart == "bot"
            {
                return .bot
            }
        }

        // Bot detection (including mixed Cyrillic/Latin homoglyph brand + bot keywords).
        let words = tokenWords(folded)
        let wordSet = Set(words)
        let hasBotKeyword = botKeywords.contains { keyword in
            if keyword.contains(" ") || keyword.contains(".") || keyword.contains("-") || keyword.contains(";") {
                return folded.contains(keyword)
            }
            return wordSet.contains(keyword) || folded.hasSuffix(" \(keyword)") || folded.hasPrefix("\(keyword) ")
        }
        if hasBotKeyword {
            return .bot
        }
        if hasMixedConfusableScriptToken(trimmed) {
            // A single token mixing Cyrillic/Greek homoglyphs with Latin letters is treated
            // conservatively as a spoofed/bot handle rather than a human identity.
            return .bot
        }

        // Conference room / dial-in / hardware resource detection.
        if roomKeywords.contains(where: { folded.contains($0) }) {
            return .roomOrResource
        }
        if looksLikePhoneNumber(folded) {
            return .roomOrResource
        }

        // Generic placeholders / device names / numbered guests.
        if exactPlaceholders.contains(folded) || isGenericSpeakerLabel(trimmed) {
            return .placeholder
        }
        if folded.hasPrefix("guest ") || folded.hasPrefix("caller ") || folded.hasPrefix("user ")
            || folded.hasPrefix("participant ") || folded.hasSuffix("'s iphone") || folded.hasSuffix("'s ipad")
            || folded.hasSuffix("’s iphone") || folded.hasSuffix("’s ipad")
        {
            return .placeholder
        }

        // Must have at least 2 characters and at least one real letter.
        guard trimmed.count >= 2, trimmed.count <= 80,
            trimmed.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
        else {
            return .placeholder
        }
        return .human
    }

    private static func classifyEmail(_ email: String, ownerEmails: [String]) -> ParticipantKind {
        let lower = email.lowercased()
        if ownerEmails.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }) {
            return .owner
        }
        if lower.contains("resource.calendar.google.com") || lower.contains("group.calendar.google.com") {
            return .roomOrResource
        }
        if let domain = lower.split(separator: "@").last.map(String.init),
            botEmailDomains.contains(where: { domain == $0 || domain.hasSuffix(".\($0)") })
        {
            return .bot
        }
        let local = lower.split(separator: "@").first.map(String.init) ?? ""
        if local.contains("notetaker") || local.contains("noreply") || local.contains("no-reply")
            || local.contains("recorder") || local == "bot" || local.hasSuffix("-bot") || local.hasSuffix(".bot")
        {
            return .bot
        }
        if local.hasPrefix("room-") || local.hasPrefix("conf-") || local.hasPrefix("boardroom") {
            return .roomOrResource
        }
        return .emailOnly
    }

    private static func looksLikePhoneNumber(_ folded: String) -> Bool {
        let digits = folded.filter(\.isNumber)
        guard digits.count >= 6 else { return false }
        let letters = folded.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        return letters.isEmpty
    }

    private static func tokenWords(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Extracts lowercase alphabetic tokens from an email's local-part (e.g. `alex.rivera2@x.com` -> `["alex", "rivera"]`).
    public static func emailLocalPartTokens(_ email: String) -> [String] {
        guard let local = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: "@").first
        else { return [] }
        return
            local
            .split { $0 == "." || $0 == "_" || $0 == "-" || $0 == "+" }
            .map { part in String(part.prefix { $0.isLetter }) }
            .filter { $0.count >= 2 }
    }

    /// Deduplicates and canonicalizes a meeting's participant rows without making ambiguous merges.
    /// - Filters bots, rooms, owners, and placeholders cleanly (returned separately via `filteredCount`).
    /// - Correlates an `in_call` human name with an `invited`-only row ONLY when the match is unique
    ///   across the meeting roster (exact name, unique first-name + matching last-initial, or unique
    ///   email local-part first token). Ambiguous first-name collisions stay unmerged.
    public static func canonicalizeRoster(
        _ rows: [RosterParticipantInput],
        ownerNames: [String] = [],
        ownerEmails: [String] = []
    ) -> (participants: [CanonicalParticipant], filteredNonHumanCount: Int) {
        struct WorkingRow {
            var displayName: String
            var email: String?
            var invited: Bool
            var inCall: Bool
            var kind: ParticipantKind
            var aliases: [String]
            var correlatedViaEmailLocalPart: Bool
        }

        var exactMap: [String: Int] = [:]
        var working: [WorkingRow] = []
        var filteredNonHumanCount = 0

        for row in rows {
            let trimmedName = row.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanEmail = row.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedEmail = (cleanEmail.map(looksLikeEmail) == true) ? cleanEmail : nil
            let effectiveEmail = normalizedEmail ?? (looksLikeEmail(trimmedName) ? trimmedName.lowercased() : nil)
            let kind = classify(
                trimmedName, email: effectiveEmail, ownerNames: ownerNames, ownerEmails: ownerEmails)
            switch kind {
            case .owner:
                continue
            case .bot, .roomOrResource, .placeholder:
                filteredNonHumanCount += 1
                continue
            case .human, .emailOnly:
                break
            }

            let key = trimmedName.lowercased()
            if let idx = exactMap[key] {
                working[idx].invited = working[idx].invited || row.invited
                working[idx].inCall = working[idx].inCall || row.inCall
                if working[idx].email == nil { working[idx].email = effectiveEmail }
            } else {
                exactMap[key] = working.count
                working.append(
                    WorkingRow(
                        displayName: trimmedName, email: effectiveEmail,
                        invited: row.invited, inCall: row.inCall,
                        kind: kind, aliases: [], correlatedViaEmailLocalPart: false))
            }
        }

        // Correlate `in_call`-only human rows with `invited`-only rows strictly when unambiguous (1-to-1).
        let inCallIndices = working.indices.filter {
            working[$0].inCall && !working[$0].invited && working[$0].kind == .human
        }
        let invitedOnlyIndices = working.indices.filter { working[$0].invited && !working[$0].inCall }

        var candidatesByInCall: [Int: [(invitedIdx: Int, viaEmailLocalPart: Bool)]] = [:]
        var inCallCountByInvited: [Int: Int] = [:]

        for inIdx in inCallIndices {
            let inWords = tokenWords(working[inIdx].displayName.lowercased())
            guard let inFirst = inWords.first, inFirst.count >= 2 else { continue }
            var matches: [(invitedIdx: Int, viaEmailLocalPart: Bool)] = []

            for invIdx in invitedOnlyIndices {
                let inv = working[invIdx]
                if inv.kind == .human {
                    let invWords = tokenWords(inv.displayName.lowercased())
                    guard let invFirst = invWords.first, invFirst == inFirst else { continue }
                    // Check last-name / last-initial compatibility when both provide a second token.
                    if inWords.count >= 2 && invWords.count >= 2 {
                        let a = inWords[1], b = invWords[1]
                        if !(a == b || a.hasPrefix(b) || b.hasPrefix(a)) { continue }
                    }
                    matches.append((invIdx, false))
                } else if inv.kind == .emailOnly, let email = inv.email {
                    let localTokens = emailLocalPartTokens(email)
                    guard let firstToken = localTokens.first, firstToken == inFirst else { continue }
                    if inWords.count >= 2 && localTokens.count >= 2 {
                        let a = inWords[1], b = localTokens[1]
                        if !(a == b || a.hasPrefix(b) || b.hasPrefix(a)) { continue }
                    }
                    matches.append((invIdx, true))
                }
            }
            if matches.count == 1, let sole = matches.first {
                candidatesByInCall[inIdx] = [sole]
                inCallCountByInvited[sole.invitedIdx, default: 0] += 1
            }
        }

        var mergedInvitedIndices: Set<Int> = []
        for (inIdx, matches) in candidatesByInCall {
            guard let sole = matches.first, inCallCountByInvited[sole.invitedIdx] == 1 else { continue }
            let inv = working[sole.invitedIdx]
            mergedInvitedIndices.insert(sole.invitedIdx)

            working[inIdx].invited = true
            if working[inIdx].email == nil { working[inIdx].email = inv.email }
            working[inIdx].correlatedViaEmailLocalPart = sole.viaEmailLocalPart

            if inv.kind == .human && inv.displayName.count > working[inIdx].displayName.count {
                // Keep the fuller human name from Calendar while retaining the observed AX alias.
                working[inIdx].aliases.append(working[inIdx].displayName)
                working[inIdx].displayName = inv.displayName
            } else if inv.displayName.lowercased() != working[inIdx].displayName.lowercased() {
                working[inIdx].aliases.append(inv.displayName)
            }
        }

        let result: [CanonicalParticipant] = working.enumerated().compactMap { idx, row in
            guard !mergedInvitedIndices.contains(idx) else { return nil }
            return CanonicalParticipant(
                displayName: row.displayName, email: row.email,
                invited: row.invited, inCall: row.inCall,
                kind: row.kind, aliases: row.aliases,
                correlatedViaEmailLocalPart: row.correlatedViaEmailLocalPart)
        }.sorted { lhs, rhs in
            if lhs.inCall != rhs.inCall { return lhs.inCall }
            if lhs.kind != rhs.kind { return lhs.kind == .human }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return (result, filteredNonHumanCount)
    }
}

/// Computes high-precision, click-to-confirm speaker suggestions for the HUD using existing v10 data
/// (chunks, `meeting_speakers` centroids, `meeting_participants`, `meeting_speaker_hints`, saved
/// `speakers` voiceprints, and prior meetings' `meeting_speakers` centroids). Never mutates data.
public enum SpeakerSuggestionEngine {
    public static let strongVoiceprintThreshold: Float = 0.34
    public static let uncertainVoiceprintThreshold: Float = 0.40
    public static let voiceprintMargin: Float = 0.06
    public static let priorCentroidThreshold: Float = 0.32
    public static let sameMeetingClusterThreshold: Float = 0.34
    public static let sameMeetingMargin: Float = 0.05

    /// Computes span-based metrics and representative playback sample per remote speaker label.
    public static func analyzeClusters(chunks: [SpeakerChunkInput]) -> [String: SpeakerClusterMetrics] {
        let remoteChunks = chunks.filter { $0.channel != "mic" }
        var grouped: [String: [SpeakerChunkInput]] = [:]
        var totalRemoteSpanMS: Int64 = 0

        for chunk in remoteChunks {
            let label = normalizedRemoteLabel(chunk.speakerLabel)
            grouped[label, default: []].append(chunk)
            totalRemoteSpanMS += max(0, chunk.endMS - chunk.startMS)
        }

        var metrics: [String: SpeakerClusterMetrics] = [:]
        for (label, list) in grouped {
            var spanMS: Int64 = 0
            var shortCount = 0
            var substantialCount = 0
            var normalizedTexts: [String: Int] = [:]

            for chunk in list {
                let dur = max(0, chunk.endMS - chunk.startMS)
                spanMS += dur
                let words = wordTokenCount(chunk.text)
                if dur < 1_500 { shortCount += 1 }
                if dur >= 1_500 && words >= 2 { substantialCount += 1 }
                let norm = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !norm.isEmpty { normalizedTexts[norm, default: 0] += 1 }
            }

            let count = list.count
            let uniqueCount = normalizedTexts.count
            let repeatedRows = normalizedTexts.values.reduce(0) { $0 + max(0, $1 - 1) }
            let repeatRatio = count > 0 ? Double(repeatedRows) / Double(count) : 0
            let spanShare = totalRemoteSpanMS > 0 ? Double(spanMS) / Double(totalRemoteSpanMS) : 0
            let shortRatio = count > 0 ? Double(shortCount) / Double(count) : 0

            let isTiny = substantialCount <= 2 && spanShare < 0.12 && spanMS < 30_000
            let isFragmentNoise = count >= 10 && shortRatio >= 0.70 && spanShare < 0.25

            let rep = pickRepresentativeChunk(from: list, textCounts: normalizedTexts)

            metrics[label] = SpeakerClusterMetrics(
                label: label,
                chunkCount: count,
                spanMS: spanMS,
                spanShare: spanShare,
                shortChunkCount: shortCount,
                substantialChunkCount: substantialCount,
                uniqueTextCount: uniqueCount,
                repeatRatio: repeatRatio,
                isTinyCluster: isTiny,
                isMostlyFragmentNoise: isFragmentNoise,
                representativeChunkIndex: rep?.index,
                representativeChunkID: rep?.id
            )
        }
        return metrics
    }

    /// Selects a representative long, non-repetitive chunk so users can audition a clear voice sample
    /// instead of landing on a < 1.5 s fragment or echo burst.
    public static func pickRepresentativeChunk(
        from chunks: [SpeakerChunkInput],
        textCounts: [String: Int]? = nil
    ) -> SpeakerChunkInput? {
        guard !chunks.isEmpty else { return nil }
        let counts: [String: Int]
        if let textCounts {
            counts = textCounts
        } else {
            var map: [String: Int] = [:]
            for c in chunks {
                let norm = c.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !norm.isEmpty { map[norm, default: 0] += 1 }
            }
            counts = map
        }

        func score(_ chunk: SpeakerChunkInput) -> Double {
            let durMS = Double(max(0, chunk.endMS - chunk.startMS))
            let words = wordTokenCount(chunk.text)
            let norm = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let repeats = counts[norm] ?? 1

            // Strongly prefer clear spoken utterances (3s–18s, >= 3 words, non-repeated).
            var s: Double = 0
            if durMS >= 3_000 && words >= 3 { s += 100 } else if durMS >= 1_500 && words >= 2 { s += 50 }
            // Reward duration smoothly up to 15 seconds (avoid preferring huge silence-padded spans).
            s += min(durMS, 15_000) / 250.0
            s += Double(min(words, 24)) * 1.5
            if repeats > 1 { s -= Double(min(repeats - 1, 10)) * 12.0 }
            return s
        }

        return chunks.max { lhs, rhs in
            let ls = score(lhs), rs = score(rhs)
            if abs(ls - rs) > 1e-6 { return ls < rs }
            let ld = lhs.endMS - lhs.startMS, rd = rhs.endMS - rhs.startMS
            if ld != rd { return ld < rd }
            return lhs.startMS > rhs.startMS
        }
    }

    /// Builds separated, high-precision, click-to-confirm suggestions for `selectedLabel`.
    public static func build(
        selectedLabel: String,
        chunks: [SpeakerChunkInput],
        meetingCentroids: [String: [Float]],
        participants: [RosterParticipantInput],
        hints: [SpeakerHint],
        savedVoiceprints: [SavedVoiceprint],
        priorMeetingCentroids: [PriorMeetingSpeakerCentroid] = [],
        ownerNames: [String] = [],
        ownerEmails: [String] = [],
        incompleteZoomTurn: Int64? = nil
    ) -> SpeakerSuggestionSheet {
        let normalizedSelected = normalizedRemoteLabel(selectedLabel)
        let clusterMetrics = analyzeClusters(chunks: chunks)
        let selectedMetrics = clusterMetrics[normalizedSelected]
        let selectedCentroid = meetingCentroids[selectedLabel] ?? meetingCentroids[normalizedSelected]
        let hasCentroid = selectedCentroid.map { !$0.isEmpty } ?? false

        let (roster, filteredNonHumanCount) = SpeakerIdentitySanitizer.canonicalizeRoster(
            participants, ownerNames: ownerNames, ownerEmails: ownerEmails)
        let inCallHumans = roster.filter { $0.inCall && $0.kind == .human }
        let invitedOnlyRoster = roster.filter { $0.invited && !$0.inCall }
        let rosterHumanNamesLower = Set(roster.filter { $0.kind == .human }.map { $0.displayName.lowercased() })
        let inCallNamesLower = Set(inCallHumans.map { $0.displayName.lowercased() })

        // Already-assigned named human speakers on OTHER clusters in this meeting.
        let otherAssignedLabels: Set<String> = Set(
            clusterMetrics.keys.filter { key in
                key.lowercased() != normalizedSelected.lowercased()
                    && !SpeakerIdentitySanitizer.isGenericSpeakerLabel(key)
                    && SpeakerIdentitySanitizer.classify(key, ownerNames: ownerNames, ownerEmails: ownerEmails)
                        == .human
            }.map { $0.lowercased() }
        )

        var suggested: [SpeakerSuggestionItem] = []
        var suggestedNamesLower: Set<String> = []
        var conflictingStrongVoiceprint = false

        func appendSuggestion(_ item: SpeakerSuggestionItem) {
            let key = item.name.lowercased()
            guard key != normalizedSelected.lowercased(), suggestedNamesLower.insert(key).inserted else { return }
            suggested.append(item)
        }

        // 1. Saved local voiceprints (`speakers` table) compared against selected cluster centroid.
        var voiceprintScores: [(vp: SavedVoiceprint, distance: Float)] = []
        if let centroid = selectedCentroid, !centroid.isEmpty {
            let cleanVoiceprints = savedVoiceprints.filter {
                SpeakerIdentitySanitizer.classify($0.displayName, ownerNames: ownerNames, ownerEmails: ownerEmails)
                    == .human
            }
            voiceprintScores =
                cleanVoiceprints
                .map { ($0, VoiceprintCodec.cosineDistance(centroid, $0.embedding)) }
                .sorted { $0.distance < $1.distance }

            if let best = voiceprintScores.first {
                let secondDist: Float = voiceprintScores.dropFirst().first?.distance ?? 2.0
                let margin = secondDist - best.distance
                let inRoster = rosterHumanNamesLower.contains(best.vp.displayName.lowercased())
                let assignedElsewhere = otherAssignedLabels.contains(best.vp.displayName.lowercased())

                if best.distance < strongVoiceprintThreshold && margin >= voiceprintMargin {
                    conflictingStrongVoiceprint = true
                    let extra = inRoster ? " · also on call roster" : ""
                    appendSuggestion(
                        SpeakerSuggestionItem(
                            name: best.vp.displayName,
                            source: .savedVoiceprint,
                            detail: "Strong saved voice match\(extra)",
                            requiresConfirmation: true,
                            alreadyAssignedInMeeting: assignedElsewhere,
                            distance: best.distance))
                } else if best.distance < uncertainVoiceprintThreshold {
                    let note =
                        margin < voiceprintMargin
                        ? "Close saved voice match (ambiguous · confirm)"
                        : "Possible saved voice match (confirm)"
                    appendSuggestion(
                        SpeakerSuggestionItem(
                            name: best.vp.displayName,
                            source: .uncertainVoiceprint,
                            detail: note,
                            requiresConfirmation: true,
                            alreadyAssignedInMeeting: assignedElsewhere,
                            distance: best.distance))
                }
            }
        }

        // 2. Prior-meeting `meeting_speakers` centroids with independently corroborating evidence.
        if let centroid = selectedCentroid, !centroid.isEmpty, !priorMeetingCentroids.isEmpty {
            var bestByName: [String: (name: String, distance: Float, explicit: Bool, meetings: Set<Int64>)] = [:]
            for prior in priorMeetingCentroids {
                guard let rawName = prior.corroboratedName,
                    SpeakerIdentitySanitizer.classify(rawName, ownerNames: ownerNames, ownerEmails: ownerEmails)
                        == .human
                else { continue }
                let dist = VoiceprintCodec.cosineDistance(centroid, prior.embedding)
                let key = rawName.lowercased()
                // Unexplicit prior-roster centroids require corroboration on the CURRENT roster too.
                if !prior.explicitlyNamedInPriorMeeting && !rosterHumanNamesLower.contains(key) {
                    continue
                }
                if var existing = bestByName[key] {
                    existing.meetings.insert(prior.meetingID)
                    if dist < existing.distance {
                        existing.distance = dist
                        existing.name = rawName
                    }
                    existing.explicit = existing.explicit || prior.explicitlyNamedInPriorMeeting
                    bestByName[key] = existing
                } else {
                    bestByName[key] = (rawName, dist, prior.explicitlyNamedInPriorMeeting, [prior.meetingID])
                }
            }
            let rankedPrior = bestByName.values.sorted { $0.distance < $1.distance }
            if let best = rankedPrior.first {
                let secondDist: Float = rankedPrior.dropFirst().first?.distance ?? 2.0
                let margin = secondDist - best.distance
                if best.distance < priorCentroidThreshold && margin >= voiceprintMargin {
                    let assignedElsewhere = otherAssignedLabels.contains(best.name.lowercased())
                    let detail =
                        best.explicit
                        ? "Matched voice from prior call (confirm)"
                        : "Matched voice & roster from prior call (confirm)"
                    appendSuggestion(
                        SpeakerSuggestionItem(
                            name: best.name,
                            source: .priorMeetingVoice,
                            detail: detail,
                            requiresConfirmation: true,
                            alreadyAssignedInMeeting: assignedElsewhere,
                            distance: best.distance))
                }
            }
        }

        // 3. Same-meeting split-cluster detection (handles "more labels than named people").
        // If this unnamed cluster is acoustically close to an already-named speaker in THIS call,
        // offer a click-to-confirm merge suggestion instead of auto-collapsing.
        if let centroid = selectedCentroid, !centroid.isEmpty,
            SpeakerIdentitySanitizer.isGenericSpeakerLabel(normalizedSelected)
        {
            let namedPeerCentroids: [(name: String, distance: Float)] = meetingCentroids.compactMap { label, emb in
                guard label.lowercased() != normalizedSelected.lowercased(),
                    !SpeakerIdentitySanitizer.isGenericSpeakerLabel(label),
                    !emb.isEmpty,
                    SpeakerIdentitySanitizer.classify(label, ownerNames: ownerNames, ownerEmails: ownerEmails) == .human
                else { return nil }
                return (label, VoiceprintCodec.cosineDistance(centroid, emb))
            }.sorted { $0.distance < $1.distance }

            if let bestPeer = namedPeerCentroids.first {
                let secondDist: Float = namedPeerCentroids.dropFirst().first?.distance ?? 2.0
                if bestPeer.distance < sameMeetingClusterThreshold
                    && (secondDist - bestPeer.distance) >= sameMeetingMargin
                {
                    appendSuggestion(
                        SpeakerSuggestionItem(
                            name: bestPeer.name,
                            source: .sameMeetingSimilarVoice,
                            detail: "Similar voice to \(bestPeer.name) in this call (confirm to merge)",
                            requiresConfirmation: true,
                            alreadyAssignedInMeeting: true,
                            distance: bestPeer.distance))
                }
            }
        }

        // Distinct Zoom observations from Accessibility or a highlighted nameplate.
        //    (never by raw poll/frame count), detecting both within-chunk and across-chunk conflicts.
        let selectedChunks = chunks.filter {
            $0.channel != "mic"
                && normalizedRemoteLabel($0.speakerLabel).lowercased() == normalizedSelected.lowercased()
        }
        let cleanAXHints = hints.filter {
            ($0.source == "zoom_ax"
                || ($0.source == ZoomSpeakerCues.source
                    && inCallNamesLower.contains($0.speakerName.lowercased())))
                && SpeakerIdentitySanitizer.classify($0.speakerName, ownerNames: ownerNames, ownerEmails: ownerEmails)
                    == .human
        }
        var hasMixedAXConflict = false
        var zoomTurns = [Int64: SpeakerSuggestionSheet.TurnEvidence]()
        if let id = incompleteZoomTurn, selectedChunks.contains(where: { $0.id == id }) {
            zoomTurns[id] = .incomplete
        }
        if !selectedChunks.isEmpty && !cleanAXHints.isEmpty {
            var chunkIDsBySpeaker: [String: Set<Int64>] = [:]
            var displayForLower: [String: String] = [:]
            var conflictingSingleChunk = false
            var tileNames = Set<String>()
            // Search all remote turns, even when the popover represents one label.
            // Otherwise one observation near a boundary can appear to back two names.
            let index = SpeakerAttribution.ChunkIndex(
                chunks.filter { $0.channel != "mic" }.map {
                    TranscriptSpan(id: $0.id, startMS: $0.startMS, endMS: $0.endMS)
                })
            var hintsByChunk = [Int64: [SpeakerHint]]()
            for hint in cleanAXHints {
                if let id = index.nearestChunkID(at: hint.observedAtMS) {
                    hintsByChunk[id, default: []].append(hint)
                }
            }
            for chunk in selectedChunks {
                var speakersInChunk: Set<String> = []
                var highlighted: String?
                for hint in hintsByChunk[chunk.id] ?? [] {
                    let key = hint.speakerName.lowercased()
                    if hint.source == ZoomSpeakerCues.source {
                        guard hint.observedAtMS >= chunk.startMS, hint.observedAtMS < chunk.endMS else { continue }
                        tileNames.insert(key)
                        highlighted = hint.speakerName
                    }
                    speakersInChunk.insert(key)
                    displayForLower[key] = hint.speakerName
                }
                if speakersInChunk.count >= 2 {
                    conflictingSingleChunk = true
                    zoomTurns[chunk.id] = .conflicting
                    continue
                }
                // Partial coverage can conceal a handoff. It must not vote for
                // either a single-turn suggestion or the whole-label majority.
                if zoomTurns[chunk.id] == .incomplete { continue }
                if let highlighted { zoomTurns[chunk.id] = .highlighted(highlighted) }
                for key in speakersInChunk {
                    chunkIDsBySpeaker[key, default: []].insert(chunk.id)
                }
            }
            let totalDistinctChunkVotes = chunkIDsBySpeaker.values.reduce(0) { $0 + $1.count }
            if conflictingSingleChunk || chunkIDsBySpeaker.count >= 2 {
                hasMixedAXConflict = true
            }
            if totalDistinctChunkVotes > 0,
                let best = chunkIDsBySpeaker.max(by: { $0.value.count < $1.value.count })
            {
                let share = Double(best.value.count) / Double(totalDistinctChunkVotes)
                // Exclude intervals with a speaker switch. A label can still be mixed, so keep
                // the warning and default learning off even when other segments agree.
                let visual = tileNames.contains(best.key)
                let sufficient = visual ? best.value.count >= 2 : !conflictingSingleChunk
                if sufficient && share >= 0.70, let name = displayForLower[best.key] {
                    let assignedElsewhere = otherAssignedLabels.contains(best.key)
                    let suffix = hasMixedAXConflict ? " · mixed label, verify" : " · confirm"
                    appendSuggestion(
                        SpeakerSuggestionItem(
                            name: name,
                            source: visual ? .zoomTile : .zoomAXOverlap,
                            detail: "Zoom highlighted this name in \(best.value.count) segments\(suffix)",
                            requiresConfirmation: true,
                            alreadyAssignedInMeeting: assignedElsewhere))
                }
            }
        }

        // 5. Conservative 1-visible-person, clearly dominant label fallback (Scenario A).
        // Fires ONLY when:
        // - Exactly 1 clean human was seen `in_call` (after bot/room/owner/alias cleanup)
        // - Selected cluster is clearly dominant by span (>= 70% share, >= 30s or >= 3x runner-up span)
        // - Selected cluster is NOT mostly short-fragment noise and has NO mixed AX conflict
        // - No strong voiceprint matched a DIFFERENT person
        // - That sole in-call person isn't already assigned to another cluster
        if !hasMixedAXConflict, inCallHumans.count == 1, let sole = inCallHumans.first,
            let m = selectedMetrics,
            !m.isMostlyFragmentNoise,
            !otherAssignedLabels.contains(sole.displayName.lowercased())
        {
            let runnerUpSpanMS =
                clusterMetrics.values
                .filter { $0.label.lowercased() != normalizedSelected.lowercased() }
                .map(\.spanMS)
                .max() ?? 0
            let isClearlyDominant =
                m.spanShare >= 0.70
                && (m.spanMS >= 30_000 || (runnerUpSpanMS > 0 && m.spanMS >= runnerUpSpanMS * 3) || runnerUpSpanMS == 0)
            let strongVoiceprintMatchesOther =
                conflictingStrongVoiceprint
                && !(suggested.first?.name.lowercased() == sole.displayName.lowercased())

            if isClearlyDominant && !strongVoiceprintMatchesOther {
                let pct = Int((m.spanShare * 100).rounded())
                let detail =
                    clusterMetrics.count > 1
                    ? "Only person seen in call · dominant speaker (\(pct)% span · confirm)"
                    : "Only person seen in call (confirm)"
                appendSuggestion(
                    SpeakerSuggestionItem(
                        name: sole.displayName,
                        source: .soleInCallDominant,
                        detail: detail,
                        requiresConfirmation: true,
                        alreadyAssignedInMeeting: false))
            }
        }

        // Build separated, non-misleading sections for the remaining candidates.
        let seenInCallItems: [SpeakerSuggestionItem] =
            inCallHumans
            .filter {
                !suggestedNamesLower.contains($0.displayName.lowercased())
                    && $0.displayName.lowercased() != normalizedSelected.lowercased()
            }
            .map { person in
                let assigned = otherAssignedLabels.contains(person.displayName.lowercased())
                let detail =
                    assigned
                    ? "Seen in call · already assigned"
                    : (person.invited ? "Seen in call · invited" : "Seen in call")
                return SpeakerSuggestionItem(
                    name: person.displayName,
                    source: .seenInCall,
                    detail: detail,
                    requiresConfirmation: true,
                    alreadyAssignedInMeeting: assigned)
            }
            .sorted { lhs, rhs in
                if lhs.alreadyAssignedInMeeting != rhs.alreadyAssignedInMeeting {
                    return !lhs.alreadyAssignedInMeeting
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        let invitedOnlyItems: [SpeakerSuggestionItem] =
            invitedOnlyRoster
            .filter {
                !suggestedNamesLower.contains($0.displayName.lowercased())
                    && $0.displayName.lowercased() != normalizedSelected.lowercased()
            }
            .map { person in
                let assigned = otherAssignedLabels.contains(person.displayName.lowercased())
                let isEmail = person.kind == .emailOnly
                let detail =
                    isEmail
                    ? "Invited email only (not seen in call)"
                    : (assigned ? "Invited only · already assigned" : "Invited only (not seen in call)")
                return SpeakerSuggestionItem(
                    name: person.displayName,
                    source: isEmail ? .invitedEmailOnly : .invitedOnly,
                    detail: detail,
                    requiresConfirmation: true,
                    alreadyAssignedInMeeting: assigned,
                    isEmailOnly: isEmail)
            }
            .sorted { lhs, rhs in
                if lhs.isEmailOnly != rhs.isEmailOnly { return !lhs.isEmailOnly }
                if lhs.alreadyAssignedInMeeting != rhs.alreadyAssignedInMeeting {
                    return !lhs.alreadyAssignedInMeeting
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        // Known voices: STRICTLY genuine saved rows from `speakers` table — never calendar/roster rows!
        let distanceByVPName: [String: Float] = Dictionary(
            voiceprintScores.map { ($0.vp.displayName.lowercased(), $0.distance) }, uniquingKeysWith: min)
        let knownVoiceItems: [SpeakerSuggestionItem] =
            savedVoiceprints
            .filter { vp in
                let key = vp.displayName.lowercased()
                return SpeakerIdentitySanitizer.classify(
                    vp.displayName, ownerNames: ownerNames, ownerEmails: ownerEmails)
                    == .human
                    && !suggestedNamesLower.contains(key)
                    && key != normalizedSelected.lowercased()
            }
            .map { vp in
                let key = vp.displayName.lowercased()
                let dist = distanceByVPName[key]
                let assigned = otherAssignedLabels.contains(key)
                let rosterNote = inCallNamesLower.contains(key) ? " · seen in call" : ""
                return SpeakerSuggestionItem(
                    name: vp.displayName,
                    source: .knownVoice,
                    detail: "Saved voice\(rosterNote)",
                    requiresConfirmation: true,
                    alreadyAssignedInMeeting: assigned,
                    distance: dist)
            }
            .sorted { lhs, rhs in
                if let ld = lhs.distance, let rd = rhs.distance, abs(ld - rd) > 1e-4 {
                    return ld < rd
                }
                if lhs.alreadyAssignedInMeeting != rhs.alreadyAssignedInMeeting {
                    return !lhs.alreadyAssignedInMeeting
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        let defaultLearnVoice =
            hasCentroid
            && !(selectedMetrics?.isMostlyFragmentNoise ?? false)
            && !hasMixedAXConflict
            && !zoomTurns.values.contains(.incomplete)

        let remoteLabelCount = clusterMetrics.count
        let namedHumanCount = max(inCallHumans.count, roster.filter { $0.kind == .human }.count)
        let guidanceNote = buildGuidanceNote(
            metrics: selectedMetrics,
            remoteLabelCount: remoteLabelCount,
            inCallCount: inCallHumans.count,
            namedHumanCount: namedHumanCount,
            hasSameMeetingMatch: suggested.contains { $0.source == .sameMeetingSimilarVoice },
            hasMixedAXConflict: hasMixedAXConflict
        )

        return SpeakerSuggestionSheet(
            selectedLabel: selectedLabel,
            metrics: selectedMetrics,
            hasCentroid: hasCentroid,
            defaultLearnVoice: defaultLearnVoice,
            remoteLabelCount: remoteLabelCount,
            namedHumanCount: namedHumanCount,
            filteredNonHumanCount: filteredNonHumanCount,
            guidanceNote: guidanceNote,
            suggested: suggested,
            seenInCall: seenInCallItems,
            invitedOnly: invitedOnlyItems,
            knownVoices: knownVoiceItems,
            zoomTurns: zoomTurns
        )
    }

    private static func buildGuidanceNote(
        metrics: SpeakerClusterMetrics?,
        remoteLabelCount: Int,
        inCallCount: Int,
        namedHumanCount: Int,
        hasSameMeetingMatch: Bool,
        hasMixedAXConflict: Bool
    ) -> String? {
        if hasMixedAXConflict {
            return
                "Multiple speakers appeared under this label (including possible mid-turn switches). Whole-label rename may affect mixed turns; voice learning defaults off."
        }
        guard let m = metrics else { return nil }
        if m.isMostlyFragmentNoise {
            return
                "Mostly short fragments (\(m.shortChunkCount)/\(m.chunkCount) under 1.5s, \(Int((m.spanShare * 100).rounded()))% of remote span). Play a sample before naming; voice learning defaults off."
        }
        if m.isTinyCluster && remoteLabelCount > 1 {
            if hasSameMeetingMatch {
                return
                    "Brief cluster (\(m.chunkCount) turns) that sounds close to another named speaker here. Play a sample before confirming."
            }
            return
                "Brief extra cluster (\(m.chunkCount) turns, \(Int((m.spanShare * 100).rounded()))% of remote span). May be a short split or brief speaker — play a sample or leave as \(m.label)."
        }
        if inCallCount > 0 && remoteLabelCount > inCallCount {
            return
                "\(remoteLabelCount) speaker labels detected for \(inCallCount) people seen in call. Extra labels can be split voices or unobserved speakers — confirm by playing a sample."
        }
        if namedHumanCount > 0 && remoteLabelCount > namedHumanCount {
            return
                "\(remoteLabelCount) speaker labels detected for \(namedHumanCount) named roster entries — confirm before merging or naming."
        }
        return nil
    }

    private static func normalizedRemoteLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "remote" { return "System" }
        return trimmed
    }

    private static func wordTokenCount(_ text: String) -> Int {
        text.split { $0.isWhitespace || $0.isPunctuation }.count
    }
}
