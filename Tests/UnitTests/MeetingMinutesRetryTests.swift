import XCTest
@testable import ClawGate

/// 2026-09-29: every multi-part meeting failed. The Gateway ended the second
/// part's run at once ("Current-turn transcript admission is no longer a
/// visible message") and said so with a `chat` event in state `error`, which
/// the client dropped. It then waited 600s, failed the whole meeting, and a
/// retry by hand threw away the part already written.
final class MeetingMinutesRetryTests: XCTestCase {
    private var root: URL!
    private var store: MeetingStore!
    private var model: PetModel!
    private var originalGap: TimeInterval = 0

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("minutes-retry-\(UUID().uuidString)")
        store = MeetingStore(root: root)
        originalGap = PetModel.minutesPartGapSeconds
        model = PetModel()
        model.setMeetingStoreForTesting(store)
        model.setSessionKeyForTesting("agent:main:main")
        model.setConnectionStateForTesting(.connected)
        // Long enough to need more than one part.
        let text = String(repeating: "議題について詳しく話し合いました。", count: 60)
        model.meetingTranscriptProvider = { _ in
            (0..<30).map { i in
                var s = TranscriptSegment(startSeconds: Double(i), endSeconds: Double(i) + 1, text: text)
                s.capturedAt = 1_790_000_000 + Double(i * 10)
                return s
            }
        }
        model.suppressLogSendForTesting = true
    }

    override func tearDown() {
        PetModel.minutesPartGapSeconds = originalGap
        model.cleanup()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func meeting() -> MeetingRecord {
        let record = MeetingRecord(id: "mtg-retry", source: "meet", startedAt: 1_790_000_000,
                                   endedAt: 1_790_003_600, timeZone: "UTC", title: "retry",
                                   conferenceCode: nil, participants: [], minutesState: "none", minutesError: nil)
        store.save(record)
        return record
    }

    private func drainMain() {
        let done = expectation(description: "main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 1)
        waitForMinutesPreparation(of: model)
    }

    func testIndexedResumeKeepsFrozenRequestAndDoesNotBlockOrdinaryQueue() throws {
        var record = meeting()
        let envelope = MeetingMinutesEnvelope.build(record: record, segments: model.meetingTranscriptProvider?(record) ?? [])
        let job = MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(envelope),
                                   envelopes: MeetingMinutes.chunked(envelope), completed: [])
        try job.save(store: store, id: record.id)
        var ledger = try MeetingMinutesExecutionState(job: job)
        _ = try ledger.reserve(index: 0, sessionKey: "agent:example:main", message: "fixture", store: store, id: record.id)
        record.minutesState = "failed"
        store.save(record)
        let jobURL = store.directory(for: record.id).appendingPathComponent("minutes-job.json")
        let frozen = try Data(contentsOf: jobURL)
        model.resumeMinutes(for: record)
        waitForMinutesPreparation(of: model)
        XCTAssertNil(model.pendingMinutesMeetingIDForTesting)
        XCTAssertEqual(try Data(contentsOf: jobURL), frozen)
        XCTAssertTrue(model.minutesActivity(for: try XCTUnwrap(store.load(id: record.id)))?.label.contains("再送はしません") == true)
        // A damaged indexed record must not make the sequential route eligible.
        let ledgerURL = try MeetingMinutesExecutionState.fileURL(store: store, id: record.id, job: job)
        try Data("invalid".utf8).write(to: ledgerURL)
        model.resumeMinutes(for: record)
        waitForMinutesPreparation(of: model)
        XCTAssertNil(model.pendingMinutesMeetingIDForTesting)
        XCTAssertEqual(try Data(contentsOf: jobURL), frozen)
        var ordinary = record; ordinary.id = "mtg-ordinary"; ordinary.minutesState = "none"
        store.save(ordinary)
        model.requestMinutes(for: ordinary)
        waitForMinutesPreparation(of: model)
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, ordinary.id)
    }

    func testGatewayRunErrorIsRoutedAsRunFailure() throws {
        let payload = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"runId":"run-2","sessionKey":"agent:main:main","state":"error","errorMessage":"fence"}
        """.utf8))
        let events = OpenClawWSClient.routeIncomingEvent(name: "chat", payload: payload)
        guard case .runFailed(let owner, let reason)? = events.first else {
            return XCTFail("a chat error must reach the client as a run failure")
        }
        XCTAssertEqual(owner.runId, "run-2")
        XCTAssertEqual(reason, "fence")
    }

    private func chatFinal(runId: String, sessionKey: String) throws -> [OpenClawEvent] {
        let payload = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"runId":"\(runId)","sessionKey":"\(sessionKey)","seq":9,"state":"final"}
        """.utf8))
        return OpenClawWSClient.routeIncomingEvent(name: "chat", payload: payload)
    }

    /// 2026-12-23: a part sent while the previous turn was still settling was
    /// queued by the Gateway. It was written and streamed in full, but its
    /// final carried no message, so every second part timed out after 600s.
    func testAQueuedRunsEmptyFinalCompletesThePartFromItsStream() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        model.acknowledgeSharedSummonForTesting(runId: "run-queued")
        let owner = OpenClawEventOwnerIdentity(messageId: "run-queued", runId: "run-queued",
                                               sessionKey: "agent:main:minutes")
        let reply = """
        {"outcome":"answer","minutes":{"title":"retry","summary":"話し合った。",
         "topics":[{"heading":"議題","points":["詳しく話し合った"]}],
         "decisions":[],"actionItems":[],"openQuestions":[],
         "evidence":[{"claim":"話し合った。","segmentIds":["seg-1"],"materialIds":[]},
                     {"claim":"詳しく話し合った","segmentIds":["seg-1"],"materialIds":[]}]},
         "contextDecision":{"policyVersion":"\(MeetingMinutesPrompt.policyVersion)"}}
        """
        let middle = reply.index(reply.startIndex, offsetBy: reply.count / 2)
        model.handleEvent(.delta(messageId: owner, text: String(reply[..<middle])))
        model.handleEvent(.delta(messageId: owner, text: String(reply[middle...])))

        // Another run's empty final must not cut ours short.
        try chatFinal(runId: "run-other", sessionKey: "agent:main:minutes").forEach(model.handleEvent)
        XCTAssertEqual(MeetingMinutesJob.load(store: store, id: record.id)?.completed.count, 0)
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id)

        try chatFinal(runId: "run-queued", sessionKey: "agent:main:minutes").forEach(model.handleEvent)
        drainMain()
        XCTAssertEqual(MeetingMinutesJob.load(store: store, id: record.id)?.completed.count, 1)
        XCTAssertNil(store.load(id: record.id)?.minutesError)
    }

    func testAnEmptyFinalOutsideMinutesIsStillIgnored() throws {
        XCTAssertTrue(try chatFinal(runId: "run-1", sessionKey: "agent:main:main").isEmpty)
        XCTAssertTrue(try chatFinal(runId: "run-1", sessionKey: "agent:main:minutes:active-memory:1").isEmpty)
    }

    func testFailedPartRetriesLaterAndKeepsWrittenParts() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id)
        var job = try XCTUnwrap(MeetingMinutesJob.load(store: store, id: record.id))
        XCTAssertGreaterThan(job.envelopes.count, 1)
        // The first part was written; the second is in flight.
        job.completed = [nil]
        try job.save(store: store, id: record.id)
        model.acknowledgeSharedSummonForTesting(runId: "run-2")

        model.handleEvent(.runFailed(owner: OpenClawEventOwnerIdentity(messageId: "run-2", runId: "run-2"),
                                     reason: "fence"))
        drainMain()

        XCTAssertNil(model.pendingMinutesMeetingIDForTesting, "the backoff must hold the retry, not resend at once")
        let after = try XCTUnwrap(store.load(id: record.id))
        XCTAssertEqual(after.minutesState, "pending")
        XCTAssertTrue(after.minutesError?.contains("再試行") == true)
        XCTAssertEqual(MeetingMinutesJob.load(store: store, id: record.id)?.completed.count, 1)

        // Resuming by hand continues from the same part.
        model.releaseCurrentSharedSummonForTesting()
        model.resumeMinutes(for: after)
        waitForMinutesPreparation(of: model)
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id)
        XCTAssertEqual(MeetingMinutesJob.load(store: store, id: record.id)?.completed.count, 1)
    }

    func testSourceRefreshDoesNotReplaceFrozenPendingInput() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        var frozen = try XCTUnwrap(MeetingMinutesJob.load(store: store, id: record.id))
        frozen.completed = [nil]
        try frozen.save(store: store, id: record.id)
        model.releaseCurrentSharedSummonForTesting()
        model.meetingTranscriptProvider = { _ in [TranscriptSegment(startSeconds: 0, endSeconds: 1, text: "Newly fetched source")] }
        let pending = try XCTUnwrap(store.load(id: record.id))
        model.requestMinutes(for: pending, markUserRequested: false)
        waitForMinutesPreparation(of: model)
        let after = try XCTUnwrap(MeetingMinutesJob.load(store: store, id: record.id))
        XCTAssertEqual(after.fingerprint, frozen.fingerprint)
        XCTAssertEqual(after.completed.count, 1)
        XCTAssertEqual(after.envelopes.flatMap(\.segments), frozen.envelopes.flatMap(\.segments))
    }

    func testAFailureFromAnotherRunIsIgnored() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        model.acknowledgeSharedSummonForTesting(runId: "run-mine")
        model.handleEvent(.runFailed(owner: OpenClawEventOwnerIdentity(messageId: "x", runId: "run-other",
                                                                       sessionKey: "agent:main:proactive"),
                                     reason: "fence"))
        drainMain()
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id, "another session's failure is not ours")

        // Once our run has streamed, a same-session failure of another run
        // is not ours either.
        model.handleEvent(.delta(messageId: OpenClawEventOwnerIdentity(messageId: "run-mine", runId: "run-mine"), text: "{"))
        model.handleEvent(.runFailed(owner: OpenClawEventOwnerIdentity(messageId: "x", runId: "run-other",
                                                                       sessionKey: "agent:main:minutes"),
                                     reason: "fence"))
        drainMain()
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id)
    }

    /// The Gateway reports the failed turn under its own run id, not the ACK's.
    func testASameSessionFailureBeforeAnyOutputIsOurs() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        model.acknowledgeSharedSummonForTesting(runId: "run-mine")
        model.handleEvent(.runFailed(owner: OpenClawEventOwnerIdentity(messageId: "x", runId: "run-gateway",
                                                                       sessionKey: "agent:main:minutes"),
                                     reason: "fence"))
        drainMain()
        XCTAssertNil(model.pendingMinutesMeetingIDForTesting)
        XCTAssertTrue(store.load(id: record.id)?.minutesError?.contains("再試行") == true)
    }

    /// 2026-09-29: the calendar association arrived after the first request
    /// and the first meeting's written part was thrown away.
    func testCalendarMetadataArrivingLaterKeepsWrittenParts() throws {
        var record = meeting()
        let segments = model.meetingTranscriptProvider?(record) ?? []
        let before = MeetingMinutesEnvelope.build(record: record, segments: segments)
        var job = MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(before),
                                    envelopes: MeetingMinutes.chunked(before), completed: [nil])
        XCTAssertGreaterThan(job.envelopes.count, 1)

        record.calendarEventID = "event-1"
        record.calendarEventStart = record.startedAt
        record.calendarEventEnd = record.startedAt + 3600
        let after = MeetingMinutesEnvelope.build(record: record, segments: segments)
        XCTAssertEqual(MeetingMinutesJob.fingerprint(after), job.fingerprint)

        job = job.refreshingMetadata(from: after)
        XCTAssertEqual(job.completed.count, 1)
        XCTAssertEqual(job.next?.calendarEventID, "event-1")
    }

    func testActivityDistinguishesSendingFromQueuedMeeting() {
        let first = meeting()
        model.requestMinutes(for: first)
        waitForMinutesPreparation(of: model)
        let active = store.load(id: first.id)!
        XCTAssertEqual(model.minutesActivity(for: active)?.label, "生成依頼を送信中")
        XCTAssertNotNil(model.minutesActivity(for: active)?.elapsedSeconds)
        var waiting = first
        waiting.id = "mtg-waiting"
        store.save(waiting)
        model.requestMinutes(for: waiting)
        waitForMinutesPreparation(of: model)
        XCTAssertEqual(model.minutesActivity(for: store.load(id: waiting.id)!)?.label, "別の議事録処理の完了待ち")
        XCTAssertNil(model.minutesActivity(for: store.load(id: waiting.id)!)?.elapsedSeconds)
    }

    func testActivityElapsedResetsWhenGenerationStarts() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        let active = try XCTUnwrap(store.load(id: record.id))
        let dispatchStarted = try XCTUnwrap(model.minutesActivityPhaseStartedAtForTesting.dispatch)
        let sending = try XCTUnwrap(model.minutesActivity(for: active,
                                                          now: dispatchStarted.addingTimeInterval(8)))
        XCTAssertEqual(sending.label, "生成依頼を送信中")
        XCTAssertEqual(sending.elapsedSeconds, 8)

        let staleToken = UUID()
        model.acknowledgeSharedSummonForTesting(runId: "run-stale", token: staleToken)
        XCTAssertNil(model.minutesActivityPhaseStartedAtForTesting.generation,
                     "an ACK for an unrelated owner must not reset phase timing")
        model.acknowledgeSharedSummonForTesting(runId: "run-minutes")
        let generationStarted = try XCTUnwrap(model.minutesActivityPhaseStartedAtForTesting.generation)
        XCTAssertGreaterThanOrEqual(generationStarted, dispatchStarted)
        let generating = try XCTUnwrap(model.minutesActivity(for: active,
                                                             now: generationStarted.addingTimeInterval(3)))
        XCTAssertEqual(generating.label, "AIがこのパートの議事録を生成中")
        XCTAssertEqual(generating.elapsedSeconds, 3)
    }

    func testWrongMinutesModelStopsWithoutRetryAndKeepsCheckpoint() throws {
        let record = meeting()
        model.requestMinutes(for: record)
        waitForMinutesPreparation(of: model)
        let token = try XCTUnwrap(model.summonWatchdogTokenForTesting)
        var job = try XCTUnwrap(MeetingMinutesJob.load(store: store, id: record.id))
        job.completed = [nil]
        try job.save(store: store, id: record.id)
        model.invokeSummonSendFailureForTesting(token: token, source: PetModel.minutesSource,
                                               error: MinutesExecutionTransportError.modelMismatch)
        drainMain()
        XCTAssertNil(model.pendingMinutesMeetingIDForTesting)
        XCTAssertFalse(model.isSummonBusy)
        XCTAssertEqual(store.load(id: record.id)?.minutesState, "failed")
        XCTAssertEqual(MeetingMinutesJob.load(store: store, id: record.id)?.completed.count, 1)
        XCTAssertEqual(model.minutesAttemptsForTesting[record.id], 1)
    }

    func testExplicitRequestsArePrioritizedAndPersistAcrossMetadataRefresh() throws {
        let legacy = MeetingRecord(id: "legacy", source: "meet", startedAt: 1_790_000_000,
                                   endedAt: 1_790_000_100, timeZone: "UTC", title: "legacy",
                                   conferenceCode: nil, participants: [], minutesState: "pending", minutesError: nil)
        let automatic = MeetingRecord(id: "automatic", source: "meet", startedAt: 1_790_000_200,
                                      endedAt: 1_790_000_300, timeZone: "UTC", title: "automatic",
                                      conferenceCode: nil, participants: [], minutesState: "pending", minutesError: nil)
        let explicit = MeetingRecord(id: "explicit", source: "meet", startedAt: 1_790_000_400,
                                     endedAt: 1_790_000_500, timeZone: "UTC", title: "explicit",
                                     conferenceCode: nil, participants: [], minutesState: "pending", minutesError: nil)
        let explicitLater = MeetingRecord(id: "explicit-later", source: "meet", startedAt: 1_789_999_400,
                                          endedAt: 1_789_999_500, timeZone: "UTC", title: "explicit-later",
                                          conferenceCode: nil, participants: [], minutesState: "pending", minutesError: nil)
        [legacy, automatic, explicit, explicitLater].forEach(store.save)
        let envelope = MeetingMinutesEnvelope.build(record: explicit, segments: model.meetingTranscriptProvider?(explicit) ?? [])
        try MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(envelope), envelopes: MeetingMinutes.chunked(envelope),
                              completed: [nil], userRequestedAt: Date(timeIntervalSince1970: 1_790_000_600))
            .save(store: store, id: explicit.id)
        let autoEnvelope = MeetingMinutesEnvelope.build(record: automatic, segments: model.meetingTranscriptProvider?(automatic) ?? [])
        try MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(autoEnvelope), envelopes: MeetingMinutes.chunked(autoEnvelope), completed: [nil])
            .save(store: store, id: automatic.id)
        let legacyEnvelope = MeetingMinutesEnvelope.build(record: legacy, segments: model.meetingTranscriptProvider?(legacy) ?? [])
        try MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(legacyEnvelope), envelopes: MeetingMinutes.chunked(legacyEnvelope), completed: [nil])
            .save(store: store, id: legacy.id)
        let laterEnvelope = MeetingMinutesEnvelope.build(record: explicitLater, segments: model.meetingTranscriptProvider?(explicitLater) ?? [])
        try MeetingMinutesJob(fingerprint: MeetingMinutesJob.fingerprint(laterEnvelope), envelopes: MeetingMinutes.chunked(laterEnvelope), completed: [nil],
                              userRequestedAt: Date(timeIntervalSince1970: 1_790_000_700))
            .save(store: store, id: explicitLater.id)

        XCTAssertEqual(PetModel.pendingMinutesOrder([legacy, automatic, explicit, explicitLater], store: store).map(\.id),
                       [explicit.id, explicitLater.id, legacy.id, automatic.id])
        XCTAssertNil(MeetingMinutesJob.load(store: store, id: legacy.id)?.userRequestedAt,
                     "legacy jobs without the key remain automatic FIFO entries")
        var refreshed = try XCTUnwrap(MeetingMinutesJob.load(store: store, id: explicit.id))
        refreshed = refreshed.refreshingMetadata(from: envelope)
        XCTAssertEqual(refreshed.userRequestedAt, Date(timeIntervalSince1970: 1_790_000_600))
        XCTAssertEqual(refreshed.completed.count, 1, "metadata refresh must preserve the checkpoint")
    }

    /// 2026-09-30: three real meetings never had minutes requested because the
    /// one-time request after the call was lost to a restart.
    func testEndedMeetingWithTranscriptButNoRequestIsQueued() throws {
        var record = meeting()
        record.endedAt = Date().addingTimeInterval(-3600).timeIntervalSince1970
        store.save(record)
        let finished = expectation(description: "automatic candidate prepared")
        model.missingMinutesScanDidFinishForTesting = { finished.fulfill() }
        model.requestMissingMinutesForTesting()
        wait(for: [finished], timeout: 5)
        waitForMinutesPreparation(of: model)
        XCTAssertEqual(model.pendingMinutesMeetingIDForTesting, record.id)
    }

    func testCandidateScanCoalescesAndRejectsMeetingChangedDuringPreparation() throws {
        var record = meeting()
        record.endedAt = Date().addingTimeInterval(-3600).timeIntervalSince1970
        store.save(record)
        let started = expectation(description: "candidate read off main")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        model.meetingTranscriptProvider = { _ in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return (0..<10).map { TranscriptSegment(startSeconds: Double($0), endSeconds: Double($0 + 1), text: "fixture") }
        }
        let finished = expectation(description: "running and latest pending scan")
        finished.expectedFulfillmentCount = 2
        model.missingMinutesScanDidFinishForTesting = { finished.fulfill() }
        model.requestMissingMinutesForTesting()
        wait(for: [started], timeout: 3)
        for _ in 0..<20 { model.requestMissingMinutesForTesting() }
        record.minutesState = "pending"
        store.save(record)
        release.signal()
        wait(for: [finished], timeout: 5)
        XCTAssertNil(model.pendingMinutesMeetingIDForTesting)
        XCTAssertNil(MeetingMinutesJob.load(store: store, id: record.id))
        XCTAssertEqual(store.load(id: record.id)?.minutesState, "pending")
    }
}

/// The dedicated minutes connection accepts only the exact closed hello.
final class DedicatedMinutesConnectionHelloTests: XCTestCase {
    private func hello(_ extra: String) throws -> IncomingPayload {
        try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"type":"hello-ok","executionConnection":{"version":1,"purpose":"retained-minutes","profileBound":true,
         "defaultSubscriptionApplied":false,"ttsParticipationApplied":false\(extra)},"auth":{"role":"operator","scopes":["operator.read","operator.write","operator.admin"]}}
        """.utf8))
    }

    func testOnlyTheExactClosedHelloIsAccepted() throws {
        XCTAssertTrue(OpenClawWSClient.helloAccepted(try hello(""), purpose: "retained-minutes"))
        // An extra key, a missing object, or another purpose is not this contract.
        XCTAssertFalse(OpenClawWSClient.helloAccepted(try hello(",\"x\":1"), purpose: "retained-minutes"))
        let missing = try JSONDecoder().decode(IncomingPayload.self, from: Data("{\"type\":\"hello-ok\"}".utf8))
        XCTAssertFalse(OpenClawWSClient.helloAccepted(missing, purpose: "retained-minutes"))
        XCTAssertFalse(OpenClawWSClient.helloAccepted(try hello(""), purpose: "other"))
        // An ordinary connection is unchanged.
        XCTAssertTrue(OpenClawWSClient.helloAccepted(missing, purpose: nil))

        let missingAuth = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"type":"hello-ok","executionConnection":{"version":1,"purpose":"retained-minutes","profileBound":true,
         "defaultSubscriptionApplied":false,"ttsParticipationApplied":false}}
        """.utf8))
        XCTAssertFalse(OpenClawWSClient.helloAccepted(missingAuth, purpose: "retained-minutes"))

        let wrongRole = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"type":"hello-ok","executionConnection":{"version":1,"purpose":"retained-minutes","profileBound":true,
         "defaultSubscriptionApplied":false,"ttsParticipationApplied":false},"auth":{"role":"viewer","scopes":["operator.admin"]}}
        """.utf8))
        XCTAssertFalse(OpenClawWSClient.helloAccepted(wrongRole, purpose: "retained-minutes"))

        let missingAdmin = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"type":"hello-ok","executionConnection":{"version":1,"purpose":"retained-minutes","profileBound":true,
         "defaultSubscriptionApplied":false,"ttsParticipationApplied":false},"auth":{"role":"operator","scopes":["operator.read"]}}
        """.utf8))
        XCTAssertFalse(OpenClawWSClient.helloAccepted(missingAdmin, purpose: "retained-minutes"))

        let malformedAuth = try JSONDecoder().decode(IncomingPayload.self, from: Data("""
        {"type":"hello-ok","auth":"not-an-object"}
        """.utf8))
        XCTAssertNil(malformedAuth.auth)
        XCTAssertTrue(OpenClawWSClient.helloAccepted(malformedAuth, purpose: nil))
    }

    func testDedicatedReadinessUsesOnlyCurrentGenerationAdvertisement() async throws {
        let client = OpenClawWSClient(role: "minutes", executionPurpose: "retained-minutes")
        await client.seedGatewayAdvertisementForTesting(
            methods: ["chat.send", "chat.result.get"], generation: 7,
            connected: true, handshaken: true)
        try await client.waitForDedicatedMinutesReadiness(timeout: 0.2)

        await client.beginConnectionGenerationForTesting()
        do {
            try await client.waitForDedicatedMinutesReadiness(timeout: 0.05)
            XCTFail("stale capability advertisement must not satisfy readiness")
        } catch { }
    }
}

/// Parts of one meeting each phrase the same open question differently.
final class OpenQuestionCollapseTests: XCTestCase {
    func testNearDuplicateQuestionsCollapseAndDistinctOnesStay() {
        let items = [
            "売上目標は10億円か、1〜2億円か。数字が食い違っている。",
            "言及された売上目標は10億円か1〜2億円か。数字が一致しない。",
            "売上目標は10億円か、1〜2億円か。文字起こしの数字が食い違っている。",
            "新しい拠点の開設時期をいつにするか。",
            "採用の優先順位をどう決めるか。"
        ]
        let collapsed = WorkspaceFormat.collapseNearDuplicates(items)
        XCTAssertEqual(collapsed.count, 3)
        XCTAssertTrue(collapsed.contains(items[3]) && collapsed.contains(items[4]))
    }
}
