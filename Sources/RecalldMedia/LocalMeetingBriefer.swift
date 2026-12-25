import Foundation
import FoundationModels
import RecalldCore

public protocol MeetingBriefing: Sendable {
    func generate(
        meetingID: Int64, title: String?, utterances: [(speaker: String, text: String)],
        onScreenTexts: [String], nowMS: Int64
    ) async -> MeetingBriefRecord
}

/// On-device post-call bilingual (HE + EN) meeting briefer using Apple's local
/// `SystemLanguageModel.default` (`FoundationModels`, strictly offline, zero cloud),
/// with automatic deterministic fallback to `ExtractiveMeetingBriefer`.
public struct LocalMeetingBriefer: MeetingBriefing {
    private struct GeneratedBriefPayload: Decodable {
        let summary: String?
        let decisions: [String]?
        let action_items: [String]?
        let open_questions: [String]?
    }

    public init() {}

    public func generate(
        meetingID: Int64, title: String?, utterances: [(speaker: String, text: String)],
        onScreenTexts: [String], nowMS: Int64
    ) async -> MeetingBriefRecord {
        let fallback = ExtractiveMeetingBriefer.build(
            meetingID: meetingID, title: title, utterances: utterances,
            onScreenTexts: onScreenTexts, nowMS: nowMS)
        guard !utterances.isEmpty else { return fallback }
        guard SystemLanguageModel.default.isAvailable else { return fallback }

        let transcriptLines: [String] = utterances.prefix(120).map { u in
            let who = u.speaker.isEmpty ? "Speaker" : u.speaker
            return "\(who): \(u.text)"
        }
        let transcriptText: String = transcriptLines.joined(separator: "\n")
        let clippedTranscript = String(transcriptText.prefix(7000))
        let screenJoined: String = Array(onScreenTexts.prefix(8)).joined(separator: "\n")
        let clippedScreen = String(screenJoined.prefix(1200))

        let instructions = """
            You are an offline local meeting note synthesizer on macOS.
            Respond ONLY with valid compact JSON matching:
            {"summary":"1-2 concise sentences","decisions":["..."],"action_items":["Owner: task"],"open_questions":["..."]}
            Preserve Hebrew or English naturally in the language spoken. Keep each item crisp, factual, and grounded only in the transcript. Never invent details.
            """
        let prompt = """
            Meeting title: \(title ?? "Recorded meeting")
            Transcript:
            \(clippedTranscript)
            \(clippedScreen.isEmpty ? "" : "\nOn-screen context:\n\(clippedScreen)")
            """

        do {
            let session = LanguageModelSession(model: .default, instructions: instructions)
            let response = try await session.respond(to: prompt)
            let raw = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let jsonStart = raw.firstIndex(of: "{"), let jsonEnd = raw.lastIndex(of: "}"),
                jsonStart < jsonEnd,
                let data = String(raw[jsonStart...jsonEnd]).data(using: .utf8),
                let parsed = try? JSONDecoder().decode(GeneratedBriefPayload.self, from: data)
            else {
                return fallback
            }
            let summary = (parsed.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let decisions: [String] = (parsed.decisions ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            let actions: [String] = (parsed.action_items ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            let questions: [String] = (parsed.open_questions ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            guard !summary.isEmpty || !decisions.isEmpty || !actions.isEmpty else { return fallback }

            return MeetingBriefRecord(
                meetingID: meetingID,
                summary: summary.isEmpty ? fallback.summary : summary,
                decisions: decisions.isEmpty ? fallback.decisions : Array(decisions.prefix(6)),
                actionItems: actions.isEmpty ? fallback.actionItems : Array(actions.prefix(8)),
                openQuestions: questions.isEmpty ? fallback.openQuestions : Array(questions.prefix(6)),
                linksAndRefs: fallback.linksAndRefs,
                engine: "apple_foundation_models",
                generatedAtMS: nowMS,
                sourceChunkCount: utterances.count)
        } catch {
            return fallback
        }
    }
}
