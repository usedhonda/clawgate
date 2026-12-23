import XCTest
@testable import ClawGate

final class MeetingWorkspaceTests: XCTestCase {
    func testExactCalendarAssociationPreservesIntegratedSource() {
        let c = candidate()
        var source = MeetingWorkspace.record(candidate: c, existing: nil)
        source.mergedIntoMeetingID = "integrated-target"
        source.minutesState = "failed"
        let existing = MeetingWorkspace.associatedRecord(candidate: c, records: [source])
        XCTAssertEqual(existing, source)
        XCTAssertEqual(MeetingWorkspace.record(candidate: c, existing: existing).mergedIntoMeetingID,
                       "integrated-target")
    }

    func testArrivedTranscriptReopensOnlyMeetingsThatFailedForMissingSpeech() {
        let c = candidate()
        func material(_ status: MeetingGoogleMaterials.MaterialStatus, spoken: Bool = true) -> MeetingGoogleMaterials.Snapshot {
            .init(candidateID: c.id, status: status, sources: [], segments: spoken ? [.init(id: "d:t:0",
                sourceURL: "https://docs.google.com/document/d/d/edit", locator: nil, text: "結論を確認します",
                isTranscript: true, capturedAt: nil, speakerName: nil)] : [], notes: [], transcriptHash: nil, updatedAt: Date())
        }
        func state(_ error: String?, _ snapshot: MeetingGoogleMaterials.Snapshot?, merged: String? = nil) -> String {
            var failed = MeetingWorkspace.record(candidate: c, existing: nil)
            failed.minutesState = "failed"; failed.minutesError = error; failed.mergedIntoMeetingID = merged
            return MeetingWorkspace.record(candidate: c, existing: failed, material: { _ in snapshot }).minutesState
        }
        for error in MeetingWorkspace.missingSpeechErrors {
            XCTAssertEqual(state(error, material(.available)), "none")
            XCTAssertEqual(state(error, material(.available), merged: "target"), "failed")
            XCTAssertEqual(state(error, material(.available, spoken: false)), "failed")
            XCTAssertEqual(state(error, material(.failed)), "failed")
            XCTAssertEqual(state(error, nil), "failed")
        }
        XCTAssertEqual(state("notJSON", material(.available)), "failed")
        XCTAssertEqual(state(nil, material(.available)), "failed")
    }

    /// The reopening rule compares stored text, so it must track what is stored.
    func testMissingSpeechErrorsMatchWhatTheModelStores() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ClawGate/UI/Pet/PetModel.swift"), encoding: .utf8)
        for error in MeetingWorkspace.missingSpeechErrors {
            XCTAssertTrue(source.contains("state: \"failed\", error: \"\(error)\")"), error)
        }
    }

    private func candidate(id: String = "c", start: Double = 600, code: String? = nil) -> MeetingCandidate {
        MeetingCandidate(id: id, calendarID: "cal", calendarEventID: "event", title: "Review",
                         start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + 1800),
                         microphoneSeconds: 20, roughCharacters: 0, proposedStart: nil, proposedEnd: nil,
                         boundaryEvidence: "", matchStatus: "suggested", matchedMeetingID: nil,
                         matchingMeetingIDs: [], conferenceCode: code, calendarURL: nil)
    }

    func testAssociatedRecordRequiresCalendarInstanceOrUniqueConferenceOverlap() {
        let c = candidate()
        let exact = MeetingRecord(id: "exact", source: "meet", startedAt: 600, endedAt: 1_000,
                                  timeZone: "UTC", title: nil, conferenceCode: nil, participants: [],
                                  minutesState: "none", minutesError: nil,
                                  calendarEventID: "event", calendarID: "cal", calendarEventStart: 600)
        XCTAssertEqual(MeetingWorkspace.associatedRecord(candidate: c, records: [exact])?.id, "exact")

        let wrongInstance = MeetingRecord(id: "wrong", source: "meet", startedAt: 600, endedAt: 1_000,
                                          timeZone: "UTC", title: nil, conferenceCode: nil, participants: [],
                                          minutesState: "none", minutesError: nil,
                                          calendarEventID: "event", calendarID: "cal", calendarEventStart: 900)
        XCTAssertNil(MeetingWorkspace.associatedRecord(candidate: c, records: [wrongInstance]))

        let byCode = candidate(id: "code", code: "abc")
        let coded = MeetingRecord(id: "coded", source: "meet", startedAt: 700, endedAt: 800,
                                  timeZone: "UTC", title: nil, conferenceCode: "abc", participants: [],
                                  minutesState: "none", minutesError: nil)
        XCTAssertEqual(MeetingWorkspace.associatedRecord(candidate: byCode, records: [coded])?.id, "coded")
    }

    func testCodelessMeetRecordChosenBySpeechIsReusedOnlyWhenItFitsTheEvent() {
        func suggested(_ id: String) -> MeetingCandidate {
            MeetingCandidate(id: "c", calendarID: "cal", calendarEventID: "event", title: "Review",
                             start: Date(timeIntervalSince1970: 600), end: Date(timeIntervalSince1970: 2_400),
                             microphoneSeconds: 20, roughCharacters: 0, proposedStart: nil, proposedEnd: nil,
                             boundaryEvidence: "", matchStatus: "suggested", matchedMeetingID: id,
                             matchingMeetingIDs: [id])
        }
        func meet(_ id: String, _ start: Double, _ end: Double, event: String? = nil) -> MeetingRecord {
            MeetingRecord(id: id, source: "meet", startedAt: start, endedAt: end, timeZone: "UTC", title: nil,
                          conferenceCode: nil, participants: [], minutesState: "ready", minutesError: nil,
                          calendarEventID: event)
        }
        XCTAssertEqual(MeetingWorkspace.associatedRecord(candidate: suggested("m"), records: [meet("m", 650, 2_300)])?.id, "m")
        // An earlier call that only touches the event's first minutes stays separate.
        XCTAssertNil(MeetingWorkspace.associatedRecord(candidate: suggested("m"), records: [meet("m", -3_000, 900)]))
        // A record already attached to another event is not taken.
        XCTAssertNil(MeetingWorkspace.associatedRecord(candidate: suggested("m"), records: [meet("m", 650, 2_300, event: "other")]))
    }
}
