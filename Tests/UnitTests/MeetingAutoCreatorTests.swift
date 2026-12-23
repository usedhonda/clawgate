import XCTest
@testable import ClawGate

final class MeetingAutoCreatorTests: XCTestCase {
    private var root: URL!
    private var store: MeetingStore!
    private let now = Date(timeIntervalSince1970: 20_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = MeetingStore(root: root.appendingPathComponent("meetings"))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func candidate(_ id: String = "a", start: Double = 1_000, end: Double = 4_000,
                           proposed: (Double, Double)? = nil, status: String = "suggested",
                           people: Int? = 3, own: Bool? = true, meets: [String] = []) -> MeetingCandidate {
        let range = proposed ?? (start, end)
        return MeetingCandidate(id: id, calendarID: "cal", calendarEventID: id, title: "Meeting",
            start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
            microphoneSeconds: 0, roughCharacters: 0,
            proposedStart: Date(timeIntervalSince1970: range.0), proposedEnd: Date(timeIntervalSince1970: range.1),
            boundaryEvidence: "", matchStatus: status, matchedMeetingID: meets.first, matchingMeetingIDs: meets,
            humanAttendeeCount: people, isOwnEvent: own)
    }

    private func talk(stream: String = "mic", every: Double = 5, speakers: [String?] = ["self", "other"])
        -> (Double, Double) -> [TranscriptSegment] {
        { from, to in
            stride(from: from, to: to, by: every).enumerated().map { index, at in
                var segment = TranscriptSegment(startSeconds: 0, endSeconds: 2, text: "議題について詳しく話しています")
                segment.capturedAt = at; segment.stream = stream
                segment.speaker = speakers[index % speakers.count]
                return segment
            }
        }
    }

    private func creator(_ speech: ((Double, Double) -> [TranscriptSegment])? = nil,
                         recording: Bool = false,
                         create: @escaping MeetingAutoCreator.Create = { _, done in done(true) }) -> MeetingAutoCreator {
        MeetingAutoCreator(store: store, ledgerURL: root.appendingPathComponent("attempts.json"),
                           speech: speech ?? talk(), isRecordingMeeting: { recording }, create: create)
    }

    private func save(_ id: String, _ start: Double, _ end: Double, source: String = "manual") {
        store.save(MeetingRecord(id: id, source: source, startedAt: start, endedAt: end, timeZone: "UTC",
            title: nil, conferenceCode: nil, participants: [], minutesState: "ready", minutesError: nil))
    }

    func testOwnInPersonConversationIsPlannedWithItsProposedRange() {
        let plan = creator().nextPlan([candidate(proposed: (900, 4_300))], now: now)
        XCTAssertEqual(plan?.start.timeIntervalSince1970, 900)
        XCTAssertEqual(plan?.end.timeIntervalSince1970, 4_300)
    }

    func testOtherPeoplesUnclearAndMeetEventsAreLeftAlone() {
        for item in [candidate(own: false), candidate(own: nil), candidate(status: "ambiguous"),
                     candidate(status: "noConversation"), candidate(meets: ["mtg-meet"])] {
            XCTAssertNil(creator().nextPlan([item], now: now))
        }
    }

    func testWaitsUntilBothScheduleAndConversationHaveSettled() {
        let item = candidate(proposed: (1_000, 4_600))
        XCTAssertNil(creator().nextPlan([item], now: Date(timeIntervalSince1970: 5_100)))
        XCTAssertNotNil(creator().nextPlan([item], now: Date(timeIntervalSince1970: 5_200)))
        let early = candidate(proposed: (1_000, 2_500))
        XCTAssertNil(creator().nextPlan([early], now: Date(timeIntervalSince1970: 4_500)))
    }

    func testMusicAndStrayWordsAreNotAConversation() {
        XCTAssertNil(creator(talk(stream: "system")).nextPlan([candidate()], now: now))
        XCTAssertNil(creator(talk(every: 60)).nextPlan([candidate()], now: now))
    }

    func testEventWithoutAConfirmedGuestNeedsBothVoices() {
        XCTAssertNotNil(creator().nextPlan([candidate(people: 1)], now: now))
        XCTAssertNil(creator(talk(speakers: ["self"])).nextPlan([candidate(people: 1)], now: now))
        XCTAssertNil(creator(talk(speakers: [nil])).nextPlan([candidate(people: nil)], now: now))
        XCTAssertNotNil(creator(talk(speakers: [nil])).nextPlan([candidate(people: 2)], now: now))
    }

    func testExistingRecordForTheSameTimeIsNotDuplicated() {
        save("mtg-manual", 1_100, 3_900)
        XCTAssertNil(creator().nextPlan([candidate()], now: now))
    }

    func testBackToBackMeetingsAreCutAtTheSecondStart() {
        let first = candidate("a", start: 1_000, end: 4_000, proposed: (1_000, 7_000))
        let second = candidate("b", start: 4_000, end: 7_000, proposed: (1_000, 7_000))
        XCTAssertEqual(creator().nextPlan([second, first], now: now)?.end.timeIntervalSince1970, 4_000)
        save("mtg-first", 1_000, 4_000)
        var records = store.load(id: "mtg-first")!
        records.calendarEventID = "a"; records.calendarID = "cal"; records.calendarEventStart = 1_000
        store.save(records)
        let plan = creator().nextPlan([second, first], now: now)
        XCTAssertEqual(plan?.candidate.id, "b")
        XCTAssertEqual(plan?.start.timeIntervalSince1970, 4_000)
    }

    func testSoloEventAfterAnOverrunningMeetingDoesNotTakeItsTail() {
        let meeting = candidate("a", start: 1_000, end: 4_000, proposed: (1_000, 5_300))
        let lunch = candidate("b", start: 4_000, end: 7_600, proposed: (1_000, 5_300), people: 1)
        XCTAssertEqual(creator().nextPlan([meeting, lunch], now: now)?.end.timeIntervalSince1970, 5_300)
        save("mtg-first", 1_000, 5_300)
        XCTAssertNil(creator().nextPlan([lunch], now: now))
    }

    private func run(_ creator: MeetingAutoCreator, _ items: [MeetingCandidate], times: Int) {
        for _ in 0..<times {
            creator.consider(items, now: now)
            let idle = expectation(description: "idle")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { idle.fulfill() }
            wait(for: [idle], timeout: 3)
        }
    }

    func testSuccessIsNeverRepeatedAndFailureStopsAfterTwoAttempts() {
        var made = 0
        run(creator { _, done in made += 1; done(true) }, [candidate("ok")], times: 3)
        XCTAssertEqual(made, 1)
        var failed = 0
        run(creator { _, done in failed += 1; done(false) }, [candidate("bad")], times: 4)
        XCTAssertEqual(failed, 2)
    }

    func testNothingStartsDuringAMeetingOrWithAnUnreadableLedger() throws {
        var made = 0
        run(creator(recording: true) { _, done in made += 1; done(true) }, [candidate()], times: 1)
        try Data("broken".utf8).write(to: root.appendingPathComponent("attempts.json"))
        run(creator { _, done in made += 1; done(true) }, [candidate()], times: 1)
        XCTAssertEqual(made, 0)
    }

    func testCandidateRemembersWhetherTheOwnerTakesPart() throws {
        func own(_ calendar: String, attendees: String) throws -> Bool? {
            let json = #"{"id":"e","start":{"dateTime":"1970-01-01T00:10:00Z"},"end":{"dateTime":"1970-01-01T00:40:00Z"},"attendees":["# + attendees + "]}"
            var event = try JSONDecoder().decode(MeetingCandidateSource.Event.self, from: Data(json.utf8))
            event.calendarID = calendar; event.calendarAccount = "me@example.com"
            return MeetingCandidateSource.makeCandidates(events: [event], chunks: [], rough: [],
                from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 3_600)).first?.isOwnEvent
        }
        XCTAssertEqual(try own("me@example.com", attendees: ""), true)
        XCTAssertEqual(try own("peer@example.com", attendees: ""), false)
        XCTAssertEqual(try own("peer@example.com", attendees: #"{"email":"me@example.com","responseStatus":"accepted"}"#), true)
        XCTAssertEqual(try own("me@example.com", attendees: #"{"email":"me@example.com","responseStatus":"declined"}"#), false)
    }
}
