import Foundation
import GRDB
import RecalldCore
import Testing

@testable import RecalldUI

struct MeetingAttendanceTests {
    @Test func observedPeopleMatchAcrossTheMeetingListAndPlayer() async throws {
        let store = try scratchStore()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id)
                    VALUES(1, 1000, 60000, 'Design review', 'us.zoom.xos');
                    INSERT INTO meeting_participants(meeting_id, display_name, email, invited, in_call) VALUES
                    (1,'owner@example.com','owner@example.com',1,0),
                    (1,'lee@example.com','lee@example.com',1,0),
                    (1,'ari@example.com','ari@example.com',1,0),
                    (1,'Lee Avery',NULL,0,1),
                    (1,'Ari Ellis',NULL,0,1);
                    """)
        }
        let archive = HUDArchive(store: store)
        // The UI adds the local user once. Two observed people plus the user make three.
        let recent = try await archive.recent(source: .meetings, limit: 10)
        let filtered = try await archive.recent(source: .all, timeRange: 1000...60000, limit: 10)
        #expect(recent.first?.participantCount == 2)
        #expect(filtered.first?.participantCount == 2)
        let detail = try await archive.meeting(id: 1)
        #expect(detail?.participants == ["Ari Ellis", "Lee Avery"])
    }

    @Test func invitationsStayInReviewAndNonHumanRowsNeverInflateAttendance() async throws {
        let store = try scratchStore()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id)
                    VALUES(1, 1000, 60000, 'First', 'us.zoom.xos'), (2, 62000, 120000, 'Second', 'us.zoom.xos');
                    INSERT INTO meeting_participants(meeting_id, display_name, invited, in_call) VALUES
                    (1,'Absent Person',1,0), (1,'Local (Me)',0,1), (1,'Zoom Room',0,1),
                    (1,'Meeting Notetaker',0,1), (1,'Ari Ellis',1,1), (1,'ARI ELLIS',0,1),
                    (2,'Invited Person',1,0);
                    """)
        }
        let archive = HUDArchive(store: store)
        let results = try await archive.recent(source: .meetings, limit: 10)
        #expect(results.map(\.participantCount) == [0, 1])
        #expect(try await archive.meeting(id: 1)?.participants.map { $0.lowercased() } == ["ari ellis"])
        #expect(try await archive.meeting(id: 2)?.participants == [])
        let review = await archive.speakerSuggestions(forMeeting: 1, label: "Speaker 1")
        #expect(review.invitedOnly.map(\.name) == ["Absent Person"])
    }
}
