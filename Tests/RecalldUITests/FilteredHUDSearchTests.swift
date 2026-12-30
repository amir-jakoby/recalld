import Foundation
import GRDB
import RecalldCore
import Testing

@testable import RecalldUI

struct FilteredHUDSearchTests {
    private static func seedBilingualArchive(in store: DatabaseStore, base: Int64 = 1_775_000_000_000) throws -> (
        enScreenID: Int64, heScreenID: Int64, mixedScreenID: Int64,
        enMeetingID: Int64, heMeetingID: Int64, mixedMeetingID: Int64
    ) {
        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.example.notes', 'Notes', ?)",
                arguments: [base])
            let appID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [base])
            let disp = db.lastInsertedRowID

            func addFrame(title: String, body: String, source: TextSource, at ts: Int64) throws -> Int64 {
                try db.execute(
                    sql: """
                        INSERT INTO segments(app_id, window_id, window_title, url, file_path, started_at_ms, ended_at_ms, frame_count)
                        VALUES(?, 1, ?, '', '', ?, ?, 1)
                        """, arguments: [appID, title, ts, ts])
                let seg = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms, monotonic_ns, segment_id, display_id, pixel_width, pixel_height, scale_factor, ocr_status)
                        VALUES(?, 1, ?, ?, 1440, 900, 2.0, 'done')
                        """, arguments: [ts, seg, disp])
                let fid = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO text_contents(segment_id, source_code, content_layout_hash, body, layout_blob, byte_count)
                        VALUES(?, ?, ?, ?, X'52434C3100000000', ?)
                        """, arguments: [seg, source.rawValue, fid * 37, body, body.utf8.count])
                let tc = db.lastInsertedRowID
                let seq = try ArchiveIngest.nextSequence(db)
                try db.execute(
                    sql: """
                        INSERT INTO text_observations(id, frame_id, segment_id, app_id, source_code, captured_at_ms,
                            published_seq, text_content_id, body, window_title, url, app_name)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', 'Notes')
                        """,
                    arguments: [
                        4 * fid + Int64(source.rawValue), fid, seg, appID, source.rawValue, ts, seq, tc, body, title,
                    ])
                return fid
            }

            func addMeeting(
                title: String, participant: String, language: String, text: String, at ts: Int64
            ) throws -> Int64 {
                try db.execute(
                    sql:
                        "INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id) VALUES(?, ?, ?, 'us.zoom.xos')",
                    arguments: [ts, ts + 60_000, title])
                let mid = db.lastInsertedRowID
                try db.execute(
                    sql:
                        "INSERT INTO meeting_participants(meeting_id, display_name, invited, in_call) VALUES(?, ?, 1, 1)",
                    arguments: [mid, participant])
                let seq = try ArchiveIngest.nextSequence(db)
                try db.execute(
                    sql: """
                        INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                            published_seq, channel, speaker_label, language, engine, text, is_final)
                        VALUES(?, 0, ?, ?, ?, 'system', ?, ?, 'whisperkit', ?, 1)
                        """, arguments: [mid, ts + 500, ts + 5_000, seq, participant, language, text])
                return mid
            }

            let enScreenID = try addFrame(
                title: "English Spec", body: "Dana shared battery power metrics", source: .visionOCR, at: base + 1_000)
            let heScreenID = try addFrame(
                title: "Hebrew Spec", body: "בדיקת סוללה וצריכת חשמל עם דנה", source: .paddleOCRHe, at: base + 40_000)
            let mixedScreenID = try addFrame(
                title: "Mixed Spec", body: "Dana בדקה battery power היום", source: .paddleOCRHe, at: base + 80_000)

            let enMeetingID = try addMeeting(
                title: "English Battery Sync", participant: "Dana", language: "en",
                text: "battery power looks stable", at: base + 120_000)
            let heMeetingID = try addMeeting(
                title: "שיחת סוללה", participant: "Dana", language: "he",
                text: "צריכת הסוללה תקינה", at: base + 160_000)
            let mixedMeetingID = try addMeeting(
                title: "Bilingual Sync", participant: "Dana", language: "he-en",
                text: "ה-battery power עבר בדיקה", at: base + 200_000)

            return (enScreenID, heScreenID, mixedScreenID, enMeetingID, heMeetingID, mixedMeetingID)
        }
    }

    @Test func hudMeaningAndPersonSearchRespectSourceAndLanguageFiltersWithoutLeaks() async throws {
        let store = try scratchStore()
        let ids = try Self.seedBilingualArchive(in: store)
        let archive = HUDArchive(store: store)

        // 1. Meaning mode under .meetings must never leak English or Hebrew screen frames.
        let semanticMeetings = try await archive.search(
            SearchRequest(query: "battery power", mode: .semantic, source: .meetings, language: .all), cursor: nil)
        #expect(!semanticMeetings.results.isEmpty)
        for item in semanticMeetings.results {
            if case .screen = item.kind { Issue.record("Screen leaked into Meaning/.meetings: \(item)") }
        }

        // 2. Meaning mode under .he must never leak pure English screen or English meeting.
        let semanticHe = try await archive.search(
            SearchRequest(query: "battery power", mode: .semantic, source: .all, language: .he), cursor: nil)
        #expect(!semanticHe.results.isEmpty)
        for item in semanticHe.results {
            switch item.kind {
            case .screen(let fid):
                #expect(fid != ids.enScreenID)
            case .meeting(let mid, _):
                #expect(mid != ids.enMeetingID)
            }
        }

        // 3. Meaning mode under .screen + .en returns only English/mixed screens, zero meetings or pure Hebrew.
        let semanticScreenEn = try await archive.search(
            SearchRequest(query: "battery power", mode: .semantic, source: .screen, language: .en), cursor: nil)
        let screenEnIDs = Set(
            semanticScreenEn.results.compactMap { item -> Int64? in
                if case .screen(let fid) = item.kind { return fid }
                Issue.record("Meeting leaked into Meaning/.screen: \(item)")
                return nil
            })
        #expect(screenEnIDs == [ids.enScreenID, ids.mixedScreenID])
        #expect(!screenEnIDs.contains(ids.heScreenID))

        // 4. @person under .meetings must never leak English or mixed screen mentions.
        let personMeetings = try await archive.search(
            SearchRequest(query: "@Dana", mode: .substring, source: .meetings, language: .all), cursor: nil)
        #expect(!personMeetings.results.isEmpty)
        for item in personMeetings.results {
            if case .screen = item.kind { Issue.record("Screen leaked into @person/.meetings: \(item)") }
        }

        // 5. @person under .he must exclude pure English screen and pure English meeting, keeping Hebrew + mixed.
        let personHe = try await archive.search(
            SearchRequest(query: "@Dana", mode: .substring, source: .all, language: .he), cursor: nil)
        #expect(!personHe.results.isEmpty)
        let personHeScreens = Set(
            personHe.results.compactMap { item -> Int64? in
                if case .screen(let fid) = item.kind { return fid }
                return nil
            })
        let personHeMeetings = Set(
            personHe.results.compactMap { item -> Int64? in
                if case .meeting(let mid, _) = item.kind { return mid }
                return nil
            })
        #expect(personHeScreens == [ids.mixedScreenID])
        #expect(!personHeScreens.contains(ids.enScreenID))
        #expect(personHeMeetings == [ids.heMeetingID, ids.mixedMeetingID])
        #expect(!personHeMeetings.contains(ids.enMeetingID))

        // 6. @person under .screen + .en returns English + mixed screens only, zero meetings.
        let personScreenEn = try await archive.search(
            SearchRequest(query: "@Dana", mode: .substring, source: .screen, language: .en), cursor: nil)
        let personEnScreens = Set(
            personScreenEn.results.compactMap { item -> Int64? in
                if case .screen(let fid) = item.kind { return fid }
                Issue.record("Meeting leaked into @person/.screen: \(item)")
                return nil
            })
        #expect(personEnScreens == [ids.enScreenID, ids.mixedScreenID])

        // 7. Words mode semantic fallback (0 exact FTS5 hits -> cross-lingual semantic) preserves source & language.
        let fallbackHeMeetings = try await archive.search(
            SearchRequest(query: "סוללה חשמל", mode: .words, source: .meetings, language: .he), cursor: nil)
        #expect(!fallbackHeMeetings.results.isEmpty)
        for item in fallbackHeMeetings.results {
            switch item.kind {
            case .screen:
                Issue.record("Screen leaked into Words->Semantic fallback under .meetings: \(item)")
            case .meeting(let mid, _):
                #expect(mid != ids.enMeetingID)
            }
        }
    }
}
