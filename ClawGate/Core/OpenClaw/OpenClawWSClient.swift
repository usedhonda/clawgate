import Foundation
import os
import CryptoKit

private let logger = Logger(subsystem: "com.clawgate", category: "OpenClawWS")

/// D59 transport privacy: builds a BOUNDED, body-free structural log line for a
/// transport response. Wire-controlled strings (server error message, and even
/// the response id / payload type / error code) are never echoed raw — they are
/// reduced to lengths, a short prefix for OUR OWN in-flight ids, or an
/// allowlisted verbatim token. Pure and testable so the runtime guard can prove
/// no sentinel content reaches the log.
enum TransportLog {
    /// Fixed protocol tokens safe to log verbatim.
    static let knownPayloadTypes: Set<String> = [
        "hello-ok", "chat.history", "chat.send", "connect", "connect.challenge", "health",
    ]

    /// Server error CODES known to be fixed structural tokens (safe verbatim).
    /// Anything not on this allowlist is wire-controlled and reduced to a short
    /// non-reversible hash + length — never printed raw (a secret or STT
    /// fragment could ride in an unexpected code).
    static let knownErrorCodes: Set<String> = [
        "serverError", "unauthorized", "forbidden", "rate_limited", "timeout",
        "not_found", "bad_request", "internal_error", "unavailable", "conflict",
        "invalid_request", "session_not_found",
    ]

    /// Short, non-reversible tag for an unknown wire token: 8 hex of SHA-256 plus
    /// byte length. Correlatable across log lines without echoing content.
    static func boundedTag(_ s: String) -> String {
        let hex = SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
        return "h\(hex.prefix(8))/\(s.utf8.count)"
    }

    static func responseLine(ok: Bool, responseId: String, known: Bool,
                             payloadType: String?, error: IncomingError?) -> String {
        // Known ids are our own generated request ids (not wire content) — a
        // short prefix is safe; unknown ids get a bounded hash tag.
        let idField = known ? "id=\(responseId.prefix(8))/\(responseId.utf8.count)"
                            : "idTag=\(boundedTag(responseId))"
        let typeField: String
        switch payloadType {
        case .none: typeField = "type=none"
        case .some(let t) where knownPayloadTypes.contains(t): typeField = "type=\(t)"
        case .some(let t): typeField = "typeTag=\(boundedTag(t))"
        }
        let errField: String
        if let e = error {
            let code = knownErrorCodes.contains(e.code) ? e.code : "codeTag=\(boundedTag(e.code))"
            errField = "errCode=\(code) errMsgLen=\(e.message.utf8.count)"
        } else {
            errField = "err=none"
        }
        return "ok=\(ok ? 1 : 0) \(idField) \(typeField) \(errField)"
    }
}

/// WebSocket client for OpenClaw Gateway v3 protocol (macOS port of VibeTerm client)
actor OpenClawWSClient {
    private static let chatSendAckTimeout: UInt64 = 15_000_000_000

    /// Inactivity timeout for the Gateway socket's URLSession (`timeoutIntervalForRequest`).
    /// This is NOT a connect timeout — it is how long URLSession tolerates silence on an
    /// already-open task, and the Gateway keeps the socket idle between raw-WS pings sent
    /// every 25s. Measured 2026-09-22, 17:00-20:00 JST on this Mac: 57 Gateway-side closes,
    /// 45 of them `heartbeat-timeout`, with `durationMs` clustering at multiples of that 25s
    /// cadence — mode at 4 ticks (24 cases), then 5 ticks (11), and a thin tail out to 44.
    /// That clustering implies the pings at t=25/50/75s WERE answered and the one around
    /// t=100 typically was not, i.e. whatever answers pings at the URLSession/network-stack
    /// level stops working roughly 100s in. Control: the same binary on the host beside the
    /// Gateway logged 7 closes in the same window, none of them `heartbeat-timeout` (this
    /// Mac's path to the Gateway is relayed; that host's is direct).
    ///
    /// An earlier revision of this comment cited "440 in one day, control 1". Those numbers
    /// were a mid-afternoon snapshot mislabelled as a full day, and their tick breakdown did
    /// not sum to its own total. The window above is the one both sides agreed to measure in,
    /// and is what tomorrow is compared against.
    /// The previous value (15s) was sized for a short HTTP request, not a socket idle between
    /// 25s pings, and raising it is a PLAUSIBLE, UNPROVEN fix — to be judged by whether
    /// `heartbeat-timeout` terminations drop, not by this reasoning alone.
    static let webSocketInactivityTimeout: TimeInterval = 300

    /// Effectively-unbounded lifetime cap for the Gateway socket's URLSession
    /// (`timeoutIntervalForResource`). The socket is meant to stay open for hours; a
    /// finite cap here (the previous value was 60s) guarantees a periodic forced disconnect
    /// regardless of liveness. Uses a large-but-finite sentinel (10 years) rather than
    /// `.infinity` to avoid relying on Foundation's handling of an infinite TimeInterval in
    /// internal date/timer arithmetic. See `webSocketInactivityTimeout` above for the
    /// measurement motivating this change.
    static let webSocketLifetimeCap: TimeInterval = 315_360_000 // 10 years

    /// Local-only label distinguishing which app subsystem owns this socket —
    /// "pet" (PetModel) or "ingest" (AmbientIngestProducer). Never sent on the
    /// wire: `sendConnectRequest` still hard-codes "cli" for both
    /// `ClientInfo.id` and the signature payload, unchanged by this.
    let role: String

    /// `"retained-minutes"` makes this the dedicated minutes connection: the
    /// `gateway-client` / `interactive` tuple, `connect.executionPurpose`, and a
    /// hello that must carry the exact closed `executionConnection` or the
    /// connection is dropped. nil is the ordinary connection, unchanged.
    let executionPurpose: String?

    /// Injectable readiness boundary; production uses the bounded HTTP probe.
    /// Tests can hold this suspension point without contacting a Gateway.
    private let readinessProbe: (@Sendable (URL) async throws -> Void)?

    init(role: String = "unknown", executionPurpose: String? = nil,
         readinessProbe: (@Sendable (URL) async throws -> Void)? = nil) {
        self.role = role
        self.executionPurpose = executionPurpose
        self.readinessProbe = readinessProbe
    }

    /// Whether a hello-ok may be accepted on this connection. An ordinary
    /// connection accepts any hello; a dedicated one only the exact contract.
    static func helloAccepted(_ payload: IncomingPayload, purpose: String?) -> Bool {
        guard let purpose else { return true }
        guard purpose == ExecutionConnectionPayload.retainedMinutes.purpose,
              payload.executionConnection == .retainedMinutes,
              let auth = payload.auth,
              auth.role == "operator",
              auth.scopes?.contains("operator.admin") == true else { return false }
        return true
    }

    private func rejectUnconfirmedDedicatedHello() {
        advertisedGatewayMethods = nil
        advertisedGatewayMethodsGeneration = nil
        handshakeComplete = false
        continuation?.yield(.error(.connectionFailed("dedicated minutes connection was not confirmed by the Gateway")))
        disconnect(reason: "dedicated_connection_unconfirmed")
    }

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var continuation: AsyncStream<OpenClawEvent>.Continuation?
    private var isConnected = false
    /// Reserve ownership before /ready suspends. Actor isolation alone does not
    /// prevent a second connect or disconnect from running during that await.
    private var connectingGeneration: UInt64?
    /// Bumped on every connect()/teardown(). In-flight closures captured with a
    /// stale generation early-return instead of acting on a superseded connection.
    /// Mirrors VibeTerm OpenClawWebSocketClient.swift (untouchable-map U4).
    /// internal (not private): test seam for OpenClawWSClientHealthLivenessTests.
    var connectionGeneration: UInt64 = 0
    private var healthDeadlineTask: Task<Void, Never>?
    private var healthLoopTask: Task<Void, Never>?
    /// Frame-freshness watchdog task; cancelled in teardown() alongside
    /// healthLoopTask. See `isStale(lastFrameAge:threshold:)`.
    private var frameWatchdogTask: Task<Void, Never>?
    /// internal (not private): test seam for OpenClawWSClientHealthLivenessTests.
    var consecutiveHealthTimeouts = 0
    /// Last time any WS frame arrived. Used to veto health-timeout kills: frames
    /// flowing = the socket is provably alive, the health ack is just queued
    /// behind inbound load. internal (not private): test seam.
    var lastFrameReceivedAt = Date.distantPast
    /// When the current connection came up. A fresh reconnect has flowed zero
    /// frames yet, so `lastFrameReceivedAt` still holds the *previous*
    /// connection's (possibly very old) timestamp — this is the honest floor
    /// the frame watchdog measures age against instead. internal (not
    /// private): test seam.
    var connectedAt: Date?
    private var inFlightAcks: [String: CheckedContinuation<Void, Error>] = [:]
    /// Requests that need the response payload back (e.g. ambient.ingest's
    /// stateAccepted), not just an ok/err ACK.
    private var inFlightResponses: [String: CheckedContinuation<IncomingPayload?, Error>] = [:]
    /// internal (not private): test seam for OpenClawWSClientHealthLivenessTests.
    var inFlightHealthAcks: [String: CheckedContinuation<Void, Error>] = [:]

    private var authToken: String?
    private var pendingRequestId: String?
    private var handshakeComplete = false
    /// Methods advertised by the Gateway's `hello-ok` for the live connection.
    /// The generation binding prevents a previous socket's advertisement from
    /// being used as preflight evidence after reconnect.
    private var advertisedGatewayMethods: Set<String>?
    private var advertisedGatewayMethodsGeneration: UInt64?
    /// Exact run IDs owned by the dedicated minutes transport. Correlated
    /// chat/agent broadcasts are kept off the ordinary PetModel stream.
    private var minutesExecutionRunIDs = Set<String>()

    /// True only when this connected, handshaken generation advertised both
    /// RPCs required by the dedicated minutes preflight. Advertisement is a
    /// catalog signal, not proof of provider/runtime execution.
    func supportsDedicatedMinutesExecution() -> Bool {
        guard isConnected, handshakeComplete,
              advertisedGatewayMethodsGeneration == connectionGeneration,
              let methods = advertisedGatewayMethods else { return false }
        return methods.contains("chat.send") && methods.contains("chat.result.get")
    }

    func supportsMinutesPublication() -> Bool {
        isConnected && handshakeComplete &&
            advertisedGatewayMethodsGeneration == connectionGeneration &&
            advertisedGatewayMethods?.contains("wiki.minutes.publish") == true
    }

    func supportsMinutesRecallRead() -> Bool {
        guard isConnected, handshakeComplete, advertisedGatewayMethodsGeneration == connectionGeneration,
              let methods = advertisedGatewayMethods else { return false }
        return ["wiki.minutes.recall.candidates", "wiki.minutes.recall.resolve", "wiki.minutes.recall.read"]
            .allSatisfy { methods.contains($0) }
    }

    func minutesRecallCandidates(_ params: MeetingRecallReadBridge.CandidatesRequest) async throws -> MeetingRecallReadBridge.Candidates {
        guard supportsMinutesRecallRead() else { throw MeetingRecallReadBridge.Failure.unavailable }
        let response = try await request(method: "wiki.minutes.recall.candidates", params: params)
        guard let value = response?.minutesRecallCandidates, value.schemaVersion == 1,
              ["ok", "incomplete"].contains(value.status), value.items.count <= params.limit,
              value.timeBasis == "occurrence", value.coverageBasis == "summary_only",
              value.complete == (value.nextCursor == nil), value.items.allSatisfy({
                  $0.source == "recall" && $0.domain == "audio" && $0.kind == params.kind && UUID(uuidString: $0.id) != nil
              }) else { throw MeetingRecallReadBridge.Failure.denied }
        return value
    }

    func minutesRecallResolve(_ params: MeetingRecallReadBridge.ResolveRequest) async throws -> MeetingRecallReadBridge.Resolution {
        guard supportsMinutesRecallRead() else { throw MeetingRecallReadBridge.Failure.unavailable }
        let response = try await request(method: "wiki.minutes.recall.resolve", params: params)
        guard let value = response?.minutesRecallResolution else { throw MeetingRecallReadBridge.Failure.invalidResponse }
        return value
    }

    func minutesRecallRead(_ params: MeetingRecallReadBridge.ReadRequest) async throws -> MeetingRecallReadBridge.Read {
        guard supportsMinutesRecallRead() else { throw MeetingRecallReadBridge.Failure.unavailable }
        let response = try await request(method: "wiki.minutes.recall.read", params: params)
        guard let value = response?.minutesRecallRead else { throw MeetingRecallReadBridge.Failure.invalidResponse }
        return value
    }

    /// Uses the already authenticated ordinary socket. A catalog entry is not
    /// itself proof that this device owns the publication namespace.
    func publishMinutes(_ publication: MeetingMinutesPublication) async throws -> MeetingMinutesPublicationReceipt {
        guard supportsMinutesPublication() else { throw OpenClawError.connectionFailed("minutes publication method unavailable") }
        let payload = try await request(method: "wiki.minutes.publish", params: publication)
        guard let receipt = payload?.minutesPublicationReceipt, receipt.matches(publication) else {
            throw OpenClawError.connectionFailed("minutes publication receipt unconfirmed")
        }
        return receipt
    }

    /// One document-invalid request: valid outer namespace/byte hash, no
    /// document and no publication ledger entry. Expected rejection precedes
    /// any consumer store mutation. The caller owns one-shot scheduling.
    func checkMinutesPublicationAdmission(sourceUUID: String) async -> MeetingMinutesPublicationAdmission.Outcome {
        guard supportsMinutesPublication() else { return .methodUnavailable }
        let probe = MeetingMinutesPublication(schemaVersion: 1, operation: .upsert,
            sourceUUID: sourceUUID, meetingID: "minutes-admission-check",
            outputRevision: "sha256:" + String(repeating: "0", count: 64),
            publicationOrdinal: 1, previousRevision: nil, selectionBasis: .futureAccepted,
            payloadSHA256: MeetingMinutesPublication.digest(Data()), payloadBase64: "")
        do {
            _ = try await request(method: "wiki.minutes.publish", params: probe)
            return .unexpectedAcceptance
        } catch {
            return MeetingMinutesPublicationAdmission.classify(error)
        }
    }

    /// Wait for the dedicated hello contract without issuing any RPC. The
    /// retained-minutes socket has no health/history/subscription traffic;
    /// readiness is established only by its authenticated hello advertisement.
    func waitForDedicatedMinutesReadiness(timeout: TimeInterval = 10) async throws {
        guard executionPurpose == ExecutionConnectionPayload.retainedMinutes.purpose else {
            throw OpenClawError.connectionFailed("dedicated minutes readiness requested on ordinary connection")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if supportsDedicatedMinutesExecution() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw OpenClawError.connectionFailed("dedicated minutes hello was not confirmed")
    }

    /// Register a durable run owner before dispatch or retained-result read.
    /// Empty IDs are ignored; event correlation never falls back to
    /// session or message identity.
    func registerMinutesExecutionRunID(_ runID: String) {
        guard !runID.isEmpty else { return }
        minutesExecutionRunIDs.insert(runID)
    }

    #if DEBUG
    /// Test seam for the generation-bound capability preflight. Production
    /// state is populated only by the authenticated hello-ok response above.
    func seedGatewayAdvertisementForTesting(methods: [String], generation: UInt64,
                                            connected: Bool, handshaken: Bool) {
        advertisedGatewayMethods = Set(methods)
        advertisedGatewayMethodsGeneration = generation
        connectionGeneration = generation
        isConnected = connected
        handshakeComplete = handshaken
    }

    func beginConnectionGenerationForTesting() {
        connectionGeneration &+= 1
        advertisedGatewayMethods = nil
        advertisedGatewayMethodsGeneration = nil
    }

    func registeredMinutesRunIDsForTesting() -> Set<String> { minutesExecutionRunIDs }
    #endif

    /// Diagnostics counters, reported on `/v1/debug/ws`. `connectionGeneration`
    /// cannot answer these: it is bumped by connect AND teardown, at the top of
    /// connect before the handshake, so it counts attempts and failures
    /// together and matches nothing the Gateway logs.
    ///
    /// `connectAttempts` counts every admitted connection attempt, including
    /// attempts that fail the HTTP readiness probe before opening a socket.
    ///
    /// `closeFramesSent` counts teardowns where a task reference was still
    /// held — so it is the number of times this client ATTEMPTED to send a
    /// close frame, not the number that reached the wire. A `URLSessionTask`
    /// object outlives the connection it failed on, so the reference being
    /// non-nil does not prove the socket was alive. Naming it as proof of a
    /// live socket would be the same overclaim these counters exist to avoid.
    ///
    /// Read against the Gateway's log, the decomposition is:
    ///   closeFramesSent − (Gateway's clean closes)  = frames that never arrived
    ///   (Gateway's total) − closeFramesSent         = deaths that never reached
    ///                                                 teardown at all
    private(set) var connectAttempts = 0
    private(set) var closeFramesSent = 0

    /// The WebSocket close code on the task as it was torn down, read BEFORE
    /// this side cancels (cancelling overwrites it with our own code). Non-nil
    /// means the peer or the stack had already closed the socket and this
    /// teardown was reacting to it, not initiating it — so a `.goingAway` sent
    /// afterwards had nothing to travel over.
    ///
    /// Reported because "the Gateway could not attribute a reason" and "the
    /// client closed politely" are different things that were read as the same
    /// thing: an intentional close arrives as 1001, an abnormal one as 1006.
    private(set) var lastObservedCloseCode: Int?

    // MARK: - Connection

    /// Connect to local OpenClaw Gateway
    func connect(url: URL, token: String) async throws -> AsyncStream<OpenClawEvent> {
        try Task.checkCancellation()
        guard !isConnected, connectingGeneration == nil else {
            throw OpenClawError.connectionFailed("Already connected or connecting")
        }

        connectionGeneration &+= 1
        connectAttempts += 1
        let gen = connectionGeneration
        connectingGeneration = gen
        defer {
            // An older attempt must not release a replacement's reservation.
            if connectingGeneration == gen { connectingGeneration = nil }
        }
        advertisedGatewayMethods = nil
        advertisedGatewayMethodsGeneration = nil

        // Wait for Gateway to be ready. Gateway init (bonjour/telegram/model-pricing)
        // can take ~30s after a restart — longer than the 10s handshake timeout below.
        // Without this poll we would tear down the WS before Gateway sends connect.challenge,
        // then reconnect into the same trap (logged 5+ times over 2026-04-22/23).
        if let readinessProbe {
            try await readinessProbe(url)
        } else {
            try await waitForGatewayReady(url: url, generation: gen)
        }
        try Task.checkCancellation()
        guard connectionGeneration == gen, connectingGeneration == gen else {
            throw CancellationError()
        }

        // Allocate transport state only for the attempt that still owns the
        // connection after readiness. Failed probes leave no session or token.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.webSocketInactivityTimeout
        config.timeoutIntervalForResource = Self.webSocketLifetimeCap
        let session = URLSession(configuration: config)
        self.session = session
        authToken = token

        var request = URLRequest(url: url)
        request.setValue("clawgate-macos/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Connection-Nonce")

        webSocketTask = session.webSocketTask(with: request)

        let stream = AsyncStream<OpenClawEvent> { continuation in
            self.continuation = continuation
        }

        webSocketTask?.resume()
        isConnected = true
        connectedAt = Date()
        Self.registry.register(self)

        Task { await receiveLoop(generation: gen) }
        // Dedicated retained-minutes connections are deliberately RPC-limited:
        // no health probe may consume their only admitted method surface.
        if executionPurpose == nil {
            startHealthCheckTask(generation: gen)
        }
        startFrameWatchdogTask(generation: gen)

        // Handshake timeout
        let ws = webSocketTask
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self else { return }
            let stuck = await self.isHandshakeStuck(generation: gen)
            guard stuck else { return }
            logger.warning("Handshake timeout — no challenge in 10s")
            ws?.cancel(with: .abnormalClosure, reason: "handshake timeout".data(using: .utf8))
            await self.teardown(reason: "handshake-timeout")
        }

        return stream
    }

    /// `reason` is recorded in the close log, so a row can say whether this
    /// socket was closed on the way out of the app or by one of the watchdogs.
    /// Without it, the code observed on the task (1001 vs 1005 vs 1006) cannot
    /// be attributed to a path and has to be guessed at.
    func disconnect(reason: String = "requested") {
        teardown(reason: reason)
    }

    /// Poll Gateway's HTTP /ready endpoint with exponential backoff until 200 OK or total ~60s elapsed.
    /// Derives the HTTP base URL from the ws URL (ws→http, wss→https).
    private func waitForGatewayReady(url wsURL: URL, generation gen: UInt64) async throws {
        guard var comps = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) else {
            throw OpenClawError.connectionFailed("Invalid WS URL for /ready probe")
        }
        comps.scheme = (wsURL.scheme == "wss") ? "https" : "http"
        comps.path = "/ready"
        comps.query = nil
        guard let readyURL = comps.url else {
            throw OpenClawError.connectionFailed("Failed to derive /ready URL")
        }

        // Probe schedule: 500ms, 2s, 5s, 10s, 10s, 10s, 10s, 10s — total ~57.5s
        let delaysNs: [UInt64] = [500_000_000, 2_000_000_000, 5_000_000_000]
        let steadyDelayNs: UInt64 = 10_000_000_000
        let maxElapsed: TimeInterval = 60
        let started = Date()
        var attempt = 0
        let probeSession = URLSessionConfiguration.ephemeral
        probeSession.timeoutIntervalForRequest = 5
        probeSession.timeoutIntervalForResource = 5
        let client = URLSession(configuration: probeSession)
        defer { client.finishTasksAndInvalidate() }

        while Date().timeIntervalSince(started) < maxElapsed {
            try Task.checkCancellation()
            guard connectionGeneration == gen else { throw CancellationError() }
            var req = URLRequest(url: readyURL)
            req.timeoutInterval = 5
            if let (_, resp) = try? await client.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 {
                if attempt > 0 {
                    logger.info("Gateway /ready OK after \(attempt, privacy: .public) probe(s)")
                }
                return
            }
            let delay = attempt < delaysNs.count ? delaysNs[attempt] : steadyDelayNs
            try await Task.sleep(nanoseconds: delay)
            attempt += 1
        }
        throw OpenClawError.connectionFailed("Gateway not ready within \(Int(maxElapsed))s")
    }

    private func teardown(reason: String) {
        // Captured before the fields below are cleared: this connection's own
        // start, and the generation as it was while it was alive. The log line
        // written near the end of this function needs both.
        let openedAt = connectedAt
        let closingGeneration = connectionGeneration
        connectionGeneration &+= 1
        connectingGeneration = nil
        isConnected = false
        handshakeComplete = false
        advertisedGatewayMethods = nil
        advertisedGatewayMethodsGeneration = nil
        minutesExecutionRunIDs.removeAll()
        consecutiveHealthTimeouts = 0
        connectedAt = nil
        healthLoopTask?.cancel()
        healthLoopTask = nil
        healthDeadlineTask?.cancel()
        healthDeadlineTask = nil
        frameWatchdogTask?.cancel()
        frameWatchdogTask = nil
        Self.registry.unregister(self)
        authToken = nil
        pendingRequestId = nil
        failAllAcks(error: OpenClawError.connectionFailed("Disconnected"))

        // Read before cancelling: `cancel(with:)` sets `closeCode` to the code
        // WE pass, so afterwards it can no longer say who closed first.
        if let observed = webSocketTask?.closeCode, observed != .invalid {
            lastObservedCloseCode = observed.rawValue
        }
        // One durable line per closed socket, with the role the Gateway's own
        // log cannot attribute — see `WSCloseLog`. A teardown that finds no task
        // at all writes nothing: there was no socket to have a lifetime. A
        // connect that opened a task but never completed the handshake DOES get
        // a row, with `connectedAt` nil.
        if webSocketTask != nil {
            let closedAt = Date()
            WSCloseLog.append(WSCloseLog.Entry(
                role: role,
                pid: ProcessIdentity.pid,
                connectedAt: openedAt,
                closedAt: closedAt,
                durationSeconds: openedAt.map { closedAt.timeIntervalSince($0) },
                reason: reason,
                observedCloseCode: lastObservedCloseCode,
                connectAttempts: connectAttempts,
                generation: closingGeneration))
        }
        // Counted as an attempt, not as a send: see `closeFramesSent`.
        if webSocketTask != nil {
            closeFramesSent += 1
        }
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        continuation?.yield(.disconnected(reason: nil))
        continuation?.finish()
        continuation = nil

        // `finishTasksAndInvalidate`, NOT `invalidateAndCancel`: the line above
        // queues a `.goingAway` close frame, and cancelling the session
        // immediately can destroy that frame before it reaches the network. The
        // websocket task is already cancelled by `cancel(with:)`, so nothing
        // here waits indefinitely — this only lets the close handshake flush.
        //
        // This stands on the API contract alone, and deliberately no longer
        // rests on the measurement that prompted it. That measurement — "this
        // Mac logged no clean closes while the host on loopback logged 23" —
        // does not survive: it counted the Gateway's `cause=n/a` as "closed
        // politely", but `cause=n/a` only means the Gateway could not attribute
        // a reason, and most of those carry code 1006, an abnormal close. An
        // intentional `.goingAway` would arrive as 1001, so the asymmetry was
        // never evidence of a destroyed close frame either way.
        //
        // What remains is simply that cancelling a session does not wait for a
        // close frame queued a moment earlier, and this call does. Whether it
        // changes anything observable is open: judge it by whether code-1001
        // closes start appearing for this Mac.
        session?.finishTasksAndInvalidate()
        session = nil
    }

    // MARK: - Send

    func sendMessage(_ text: String, sessionKey: String) async throws {
        let requestId = UUID().uuidString
        let request = GatewayRequest(
            type: "req", id: requestId, method: "chat.send",
            params: ChatSendParams(
                sessionKey: sessionKey,
                message: text,
                idempotencyKey: UUID().uuidString
            )
        )
        try await sendAndAwaitAck(request, requestId: requestId)
    }

    /// Like `sendMessage`, but returns the Gateway-assigned `runId` from the
    /// chat.send ACK payload (existing contract field — no new wire fields)
    /// so the caller can correlate later delta/final events to this specific
    /// request instead of assuming any in-flight event belongs to it.
    /// `idempotencyKey` defaults to a fresh UUID for ordinary callers; a
    /// caller with its own client-side correlation id (e.g. a Pet Log
    /// query's `requestId`) can pass it through so the same id threads all
    /// the way from the request into the returned `runId`.
    func sendMessageAwaitingRunId(
        _ text: String, sessionKey: String, idempotencyKey: String = UUID().uuidString
    ) async throws -> String {
        let payload = try await request(
            method: "chat.send",
            params: ChatSendParams(
                sessionKey: sessionKey,
                message: text,
                idempotencyKey: idempotencyKey
            )
        )
        guard let runId = payload?.runId else {
            throw OpenClawError.unknown("chat.send response missing runId")
        }
        return runId
    }

    /// Pet Log-only `chat.send` helper that validates the ACK payload and
    /// returns the full bounded dispatch metadata. Ordinary `sendMessage` /
    /// `sendMessageAwaitingRunId` behavior stays unchanged for all other
    /// callers.
    func sendMessageAwaitingPetLogDispatchAck(
        _ text: String, sessionKey: String, idempotencyKey: String = UUID().uuidString
    ) async throws -> PetLogDispatchAck {
        let payload = try await request(
            method: "chat.send",
            params: PetLogChatSendParams(
                sessionKey: sessionKey,
                message: text,
                idempotencyKey: idempotencyKey
            )
        )
        return try PetLogDispatchAck.validate(from: payload)
    }

    func chatHistory(sessionKey: String, limit: Int = 50) async throws -> [[String: Any]] {
        let requestId = UUID().uuidString
        let request = GatewayRequest(
            type: "req", id: requestId, method: "chat.history",
            params: ChatHistoryParams(sessionKey: sessionKey, limit: limit)
        )
        try await sendJSON(request)
        // History comes back as a response — handled in handleResponse
        return []  // Messages delivered via event stream
    }

    func subscribeToSession(sessionKey: String) async throws {
        let request = GatewayRequest(
            type: "req", id: UUID().uuidString,
            method: "sessions.messages.subscribe",
            params: SessionSubscribeParams(key: sessionKey)
        )
        try await sendJSON(request)
    }

    /// Generic RPC: send a request and return the response payload (ok:true),
    /// or throw the server error. Used by ambient.ingest, which needs
    /// payload.stateAccepted rather than a bare ACK.
    func request<T: Encodable>(method: String, params: T) async throws -> IncomingPayload? {
        let requestId = UUID().uuidString
        let req = GatewayRequest(type: "req", id: requestId, method: method, params: params)
        return try await withCheckedThrowingContinuation { cont in
            inFlightResponses[requestId] = cont
            Task {
                do {
                    try await self.sendJSON(req)
                } catch {
                    if let c = self.inFlightResponses.removeValue(forKey: requestId) {
                        c.resume(throwing: error)
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: Self.chatSendAckTimeout)
                if let c = self.inFlightResponses.removeValue(forKey: requestId) {
                    c.resume(throwing: OpenClawError.timeout)
                }
            }
        }
    }

    private func sendAndAwaitAck<T: Encodable>(_ request: T, requestId: String) async throws {
        try await withCheckedThrowingContinuation { cont in
            inFlightAcks[requestId] = cont
            Task {
                do {
                    try await self.sendJSON(request)
                } catch {
                    if let c = self.inFlightAcks.removeValue(forKey: requestId) {
                        c.resume(throwing: error)
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: Self.chatSendAckTimeout)
                if let c = self.inFlightAcks.removeValue(forKey: requestId) {
                    c.resume(throwing: OpenClawError.timeout)
                }
            }
        }
    }

    private func sendJSON<T: Encodable>(_ request: T) async throws {
        guard isConnected, let task = webSocketTask else {
            throw OpenClawError.connectionFailed("Not connected")
        }
        let data = try JSONEncoder().encode(request)
        try await task.send(.data(data))
    }

    // MARK: - Connect Handshake

    private func sendConnectRequest(nonce: String?) async {
        guard let token = authToken else {
            continuation?.yield(.error(.connectionFailed("No auth token")))
            return
        }

        let requestId = UUID().uuidString
        pendingRequestId = requestId

        do {
            NSLog("[Pet] Loading device identity...")
            let identity = try OpenClawDeviceIdentity.loadOrCreate()
            NSLog("[Pet] Device identity loaded, building connect request...")
            let signedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            let normalizedNonce = nonce?.isEmpty == false ? nonce : nil
            let role = "operator"
            let scopes = ["operator.read", "operator.write", "operator.admin"]
            // The signed tuple and the advertised tuple must be the same values.
            let clientID = executionPurpose == nil ? "cli" : "gateway-client"
            let clientMode = executionPurpose == nil ? "cli" : "interactive"

            // Build signature payload
            let version = normalizedNonce != nil ? "v2" : "v1"
            var components = [version, identity.deviceId, clientID, clientMode, role,
                              scopes.joined(separator: ","), String(signedAtMs), token]
            if let n = normalizedNonce { components.append(n) }
            let payload = components.joined(separator: "|")
            let signature = try identity.signPayload(payload)

            let connectReq = ConnectRequest(
                type: "req", id: requestId, method: "connect",
                params: ConnectParams(
                    minProtocol: 3, maxProtocol: 4,
                    client: ClientInfo(id: clientID, version: "1.0.0", platform: "macos", mode: clientMode),
                    role: role, scopes: scopes,
                    auth: AuthParams(token: token),
                    locale: "ja-JP",
                    // The socket's purpose rides in the user agent because the
                    // protocol has nowhere else to put it: `role` here is the
                    // AUTH role ("operator", shadowed above) and is part of the
                    // signed payload, and `ClientInfo.id`/`mode` are matched by
                    // the Gateway for routing — none of the three can carry it.
                    // `userAgent` is not signed (see the components above) and
                    // is already transmitted, so this needs no contract change.
                    //
                    // Why it matters: this Mac opens TWO sockets under one
                    // device id (Pet and ambient ingest), and the Gateway's log
                    // could not tell them apart. Their closes interleave, so
                    // 72% of a day's inter-close gaps came out negative and
                    // nothing downstream could be attributed to one socket.
                    userAgent: "clawgate-macos/1.0 (\(self.role))",
                    device: ConnectDeviceParams(
                        id: identity.deviceId,
                        publicKey: identity.publicKeyRawBase64URL,
                        signature: signature,
                        signedAt: signedAtMs,
                        nonce: normalizedNonce
                    ),
                    executionPurpose: executionPurpose
                )
            )

            try await sendJSON(connectReq)
            NSLog("[Pet] Connect request sent, waiting for hello-ok...")
        } catch {
            NSLog("[Pet] Connect request FAILED: %@", "\(error)")
            continuation?.yield(.error(.connectionFailed("Connect request failed: \(error)")))
        }
    }

    // MARK: - Receive

    private func receiveLoop(generation gen: UInt64) async {
        guard connectionGeneration == gen, let task = webSocketTask else { return }

        while isConnected && connectionGeneration == gen {
            do {
                let message = try await task.receive()
                guard connectionGeneration == gen else { return }
                switch message {
                case .data(let data):
                    await handleData(data)
                case .string(let text):
                    if let data = text.data(using: .utf8) {
                        await handleData(data)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard connectionGeneration == gen else { return }
                if isConnected {
                    teardown(reason: "receive-failed")
                }
                break
            }
        }
    }

    private func handleData(_ data: Data) async {
        lastFrameReceivedAt = Date()
        // Try standard decode first
        if let msg = try? JSONDecoder().decode(IncomingMessage.self, from: data) {
            switch msg.type {
            case "event":
                guard let eventName = msg.event else { return }
                await handleEvent(eventName, payload: msg.payload)
            case "res":
                handleResponse(msg)
            default:
                break
            }
            return
        }

        // Fallback: try raw JSON parse for responses with unknown fields (e.g. chat.history)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String, type == "res",
              let ok = json["ok"] as? Bool, ok,
              let payload = json["payload"] as? [String: Any],
              let rawMessages = payload["messages"] as? [[String: Any]] else {
            // Bounded structural fact only — never the raw body. This is the
            // shared inbound decode path for ALL frames, including Pet Log
            // chat.send responses, which can carry private
            // ambient-transcript-derived content that must not leak into the
            // unified system log on a decode failure.
            NSLog("[Pet] Failed to decode message (%d bytes)", data.count)
            return
        }

        // Parse chat.history manually
        let messages: [OpenClawChatMessage] = rawMessages.compactMap { m in
            guard let role = m["role"] as? String else { return nil }
            var text = m["text"] as? String
            if text == nil, let content = m["content"] as? [[String: Any]] {
                text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n\n")
            }
            guard let text, !text.isEmpty else { return nil }
            let chatRole: OpenClawChatMessage.Role = role == "user" ? .user : .assistant
            let ts = Self.parseTimestamp(m["createdAt"] ?? m["timestamp"])
            return OpenClawChatMessage(id: m["id"] as? String ?? UUID().uuidString, role: chatRole, text: text, timestamp: ts)
        }
        if !messages.isEmpty {
            continuation?.yield(.history(messages))
        }
        return
    }

    private static func parseTimestamp(_ value: Any?) -> Date {
        if let str = value as? String {
            // Try ISO8601 with fractional seconds
            let f1 = ISO8601DateFormatter()
            f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f1.date(from: str) { return d }
            // Try ISO8601 without fractional seconds
            let f2 = ISO8601DateFormatter()
            f2.formatOptions = [.withInternetDateTime]
            if let d = f2.date(from: str) { return d }
            // Try epoch string
            if let ms = Int64(str) {
                return Date(timeIntervalSince1970: Double(ms) / (ms > 9_999_999_999 ? 1000.0 : 1.0))
            }
        }
        if let num = value as? NSNumber {
            let ms = num.int64Value
            return Date(timeIntervalSince1970: Double(ms) / (ms > 9_999_999_999 ? 1000.0 : 1.0))
        }
        return Date()
    }

    private func handleEvent(_ name: String, payload: IncomingPayload?) async {
        if name == "connect.challenge" {
            NSLog("[Pet] Received connect.challenge, sending connect request...")
            await sendConnectRequest(nonce: payload?.nonce)
            return
        }
        for event in Self.routeIncomingEvent(name: name, payload: payload,
                                             excludingRunIDs: minutesExecutionRunIDs) {
            continuation?.yield(event)
        }
    }

    static func routeIncomingEvent(name: String, payload: IncomingPayload?,
                                   excludingRunIDs: Set<String> = []) -> [OpenClawEvent] {
        // Dedicated minutes runs are request-local. Their correlated chat and
        // agent broadcasts must not reach PetModel's normal message/TTS UI;
        // events without an exact runId remain on the ordinary path.
        if (name == "chat" || name == "agent"),
           let runID = payload?.runId,
           excludingRunIDs.contains(runID) {
            return []
        }
        switch name {
        case "agent":
            guard payload?.stream == "assistant",
                  let delta = payload?.data?.delta,
                  let runId = payload?.runId,
                  let owner = OpenClawEventOwnerIdentity.fromPayload(messageId: runId, runId: runId, sessionKey: payload?.sessionKey) else { return [] }
            return [.delta(messageId: owner, text: delta)]

        case "chat":
            // A reminder readout is not a chat reply: it carries no assistant
            // text and may carry no runId, so it is taken off this event before
            // the guards that shape a message. Only the terminal state is read,
            // and a repeated id is dropped later by the readout itself.
            if payload?.kind == ReminderPayload.calendarImminent, payload?.state == "final",
               let reminder = payload?.reminder {
                return [.reminder(reminder)]
            }
            guard let state = payload?.state,
                  let runId = payload?.runId,
                  let owner = OpenClawEventOwnerIdentity.fromPayload(messageId: runId, runId: runId, sessionKey: payload?.sessionKey) else { return [] }
            if state == "error" || state == "aborted" {
                let reason = payload?.errorMessage.flatMap { $0.isEmpty ? nil : $0 } ?? state
                return [.runFailed(owner: owner, reason: reason)]
            }
            guard state == "final" else { return [] }
            let text = payload?.message?.content?
                .compactMap { $0.type == "text" ? $0.text : nil }
                .joined(separator: "\n\n")
            if let text, !text.isEmpty {
                let isProactive = payload?.sessionKey?.contains("proactive") == true
                let msg = OpenClawChatMessage(
                    id: owner.messageId, role: .assistant, text: text, isProactive: isProactive, owner: owner
                )
                return [.message(msg)]
            }
            // A minutes part sent while the previous turn is still settling is
            // queued by the Gateway, and that run's final carries no message:
            // the answer was only streamed. Without this the finished part is
            // thrown away after the full reply timeout. Other sessions keep
            // ignoring an empty final, which there also means a silent reply.
            if owner.sessionKey?.hasSuffix(":minutes") == true {
                return [.messageComplete(messageId: owner)]
            }
            return []

        case "assistant.message":
            guard let id = payload?.messageId,
                  let content = payload?.content else { return [] }
            let owner = OpenClawEventOwnerIdentity.fromPayload(messageId: id, runId: payload?.runId, sessionKey: payload?.sessionKey)
            return [.message(OpenClawChatMessage(id: id, role: .assistant, text: content, owner: owner))]

        case "assistant.delta":
            guard let id = payload?.messageId,
                  let delta = payload?.delta else { return [] }
            let owner = OpenClawEventOwnerIdentity.fromPayload(messageId: id, runId: payload?.runId, sessionKey: payload?.sessionKey)
            guard let owner else { return [] }
            return [.delta(messageId: owner, text: delta)]

        case "assistant.message_complete":
            guard let id = payload?.messageId else { return [] }
            let owner = OpenClawEventOwnerIdentity.fromPayload(messageId: id, runId: payload?.runId, sessionKey: payload?.sessionKey)
            guard let owner else { return [] }
            return [.messageComplete(messageId: owner)]

        case "health", "tick", "presence", "telemetry.ack":
            return []

        default:
            return []
        }
    }

    #if DEBUG
    /// INSTANCE, actor-owned test sink (D59): captures this client's transport
    /// response log lines instead of writing to NSLog. Instance-scoped so
    /// parallel clients never race a process-global or steal each other's lines;
    /// cleared per instance in tearDown.
    private var responseLogSinkForTesting: ((String) -> Void)?
    func setResponseLogSinkForTesting(_ sink: ((String) -> Void)?) { responseLogSinkForTesting = sink }
    /// Drive the real `handleResponse` callsite with a crafted message so the
    /// primary D59 guard captures exactly the line this instance emits.
    func handleResponseForTesting(_ msg: IncomingMessage) { handleResponse(msg) }
    #endif

    private func emitTransportLog(_ line: String) {
        #if DEBUG
        if let sink = responseLogSinkForTesting { sink(line); return }
        #endif
        NSLog("[Pet] handleResponse: %@", line)
    }

    private func handleResponse(_ msg: IncomingMessage) {
        let ok = msg.ok ?? false
        let responseId = msg.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // D59 transport privacy: build the line via the bounded formatter and
        // emit it through the single sink — every byte this callsite logs about
        // a response goes through here, so the runtime guard captures exactly
        // what ships (no wire-controlled content: error message, or raw response
        // id / payload type / error code).
        let knownResponseId = inFlightResponses[responseId] != nil
            || inFlightAcks[responseId] != nil
            || inFlightHealthAcks[responseId] != nil
            || (pendingRequestId.map { $0 == responseId } ?? false)
        emitTransportLog(TransportLog.responseLine(ok: ok, responseId: responseId, known: knownResponseId,
                                                   payloadType: msg.payload?.type, error: msg.error))

        // Payload-returning requests (ambient.ingest etc.)
        if !responseId.isEmpty, let cont = inFlightResponses.removeValue(forKey: responseId) {
            if ok {
                cont.resume(returning: msg.payload)
            } else if let err = msg.error {
                cont.resume(throwing: OpenClawError.serverError(code: err.code, message: err.message))
            } else {
                cont.resume(throwing: OpenClawError.unknown("Request failed"))
            }
            return
        }

        // Check in-flight ACKs
        if !responseId.isEmpty, let ack = inFlightAcks.removeValue(forKey: responseId) {
            if ok {
                ack.resume()
            } else if let err = msg.error {
                ack.resume(throwing: OpenClawError.serverError(code: err.code, message: err.message))
            } else {
                ack.resume(throwing: OpenClawError.unknown("Request failed"))
            }
            return
        }

        // Health round-trip liveness check
        if !responseId.isEmpty, inFlightHealthAcks[responseId] != nil {
            resumeHealthAckIfPending(requestId: responseId, ok: ok, error: msg.error)
            return
        }

        // Chat history response
        if ok, let historyMsgs = msg.payload?.messages {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let messages = historyMsgs.compactMap { hm -> OpenClawChatMessage? in
                guard let role = hm.role else { return nil }
                let text = hm.text ?? hm.content?.compactMap({ $0.type == "text" ? $0.text : nil }).joined(separator: "\n\n") ?? ""
                guard !text.isEmpty else { return nil }
                let chatRole: OpenClawChatMessage.Role = role == "user" ? .user : .assistant
                let ts = (hm.createdAt ?? hm.timestamp).flatMap { isoFormatter.date(from: $0) } ?? Date()
                return OpenClawChatMessage(id: hm.id ?? UUID().uuidString, role: chatRole, text: text, timestamp: ts)
            }
            if !messages.isEmpty {
                continuation?.yield(.history(messages))
            }
            return
        }

        // Connect response
        if let pendingId = pendingRequestId, responseId == pendingId {
            pendingRequestId = nil
            if ok, let p = msg.payload, p.type == "hello-ok" {
                guard Self.helloAccepted(p, purpose: executionPurpose) else { rejectUnconfirmedDedicatedHello(); return }
                advertisedGatewayMethods = Set(p.features?.methods ?? [])
                advertisedGatewayMethodsGeneration = connectionGeneration
                let sessionKey = p.snapshot?.sessionDefaults?.mainSessionKey ?? "agent:main:main"
                let sessionId = p.sessionId ?? p.sessionKey ?? responseId
                handshakeComplete = true
                continuation?.yield(.connected(sessionId: sessionId, sessionKey: sessionKey))
            } else if let err = msg.error {
                continuation?.yield(.error(.serverError(code: err.code, message: err.message)))
            }
            return
        }

        // Fallback for responses without matching id
        if ok, let p = msg.payload, p.type == "hello-ok" {
            guard Self.helloAccepted(p, purpose: executionPurpose) else { rejectUnconfirmedDedicatedHello(); return }
            advertisedGatewayMethods = Set(p.features?.methods ?? [])
            advertisedGatewayMethodsGeneration = connectionGeneration
            let sessionKey = p.snapshot?.sessionDefaults?.mainSessionKey ?? "agent:main:main"
            handshakeComplete = true
            continuation?.yield(.connected(sessionId: "unknown", sessionKey: sessionKey))
        } else if !ok, let err = msg.error {
            continuation?.yield(.error(.serverError(code: err.code, message: err.message)))
        }
    }

    private func failAllAcks(error: Error) {
        let pending = inFlightAcks
        inFlightAcks.removeAll()
        for (_, cont) in pending { cont.resume(throwing: error) }
        let pendingResponses = inFlightResponses
        inFlightResponses.removeAll()
        for (_, cont) in pendingResponses { cont.resume(throwing: error) }
        let pendingHealth = inFlightHealthAcks
        inFlightHealthAcks.removeAll()
        for (_, cont) in pendingHealth { cont.resume(throwing: error) }
    }

    // MARK: - Keep-Alive
    //
    // Mirrors VibeTerm OpenClawWebSocketClient.swift (untouchable-map U4):
    // raw protocol-level WS ping/pong is ignored by the Gateway per contract
    // (oc-general docs/contracts/ws-event-contract.md:60-69) — its completion
    // callback never fires with success, so a raw-ping deadline is a
    // guaranteed, self-inflicted disconnect. Liveness is a `health` req/res
    // round-trip instead, generation-guarded so a stale timeout/success from a
    // superseded connection can't act on the current one.

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        connectionGeneration == generation
    }

    private func shouldKeepHealthChecking(generation gen: UInt64) -> Bool {
        connectionGeneration == gen && isConnected
    }

    private func startHealthCheckTask(generation gen: UInt64) {
        healthLoopTask?.cancel()
        healthLoopTask = Task { [weak self] in
            while await self?.shouldKeepHealthChecking(generation: gen) == true {
                do {
                    // 8s interval, matching VibeTerm's foreground cadence.
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                    guard await self?.isCurrentGeneration(gen) == true else { return }
                    await self?.sendHealthCheck(generation: gen)
                } catch { break }
            }
        }
    }

    // MARK: - Frame Freshness Watchdog
    //
    // The Gateway terminates a socket it believes dead, and that termination
    // has been observed NOT to surface as a receive() failure — leaving this
    // client believing it is connected while nothing arrives, so nothing
    // reconnects (18- and 78-minute holes measured 2026-09-22, three
    // reminders lost). Frame age is the one signal that cannot lie: the
    // Gateway pings every 25s, so silence well past that means the socket is
    // gone whatever `isConnected` still says. This is independent of the
    // health req/res liveness check above — a stuck ack still relies on
    // `sendJSON` succeeding, which a truly dead socket may not even surface
    // as an error for.

    /// Pure predicate: is `lastFrameAge` old enough that the socket must be
    /// considered dead? `threshold` is a parameter (not a hidden wall-clock
    /// read) so this is deterministically testable.
    static func isStale(lastFrameAge: TimeInterval, threshold: TimeInterval = 45) -> Bool {
        lastFrameAge > threshold
    }

    private func startFrameWatchdogTask(generation gen: UInt64) {
        frameWatchdogTask?.cancel()
        frameWatchdogTask = Task { [weak self] in
            while await self?.shouldKeepHealthChecking(generation: gen) == true {
                do {
                    // 10s cadence, generation-guarded exactly like the health task.
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    guard await self?.isCurrentGeneration(gen) == true else { return }
                    await self?.checkFrameFreshness(generation: gen)
                } catch { break }
            }
        }
    }

    private func checkFrameFreshness(generation gen: UInt64) {
        guard connectionGeneration == gen, isConnected else { return }
        // Floor against connectedAt: a fresh connection has flowed zero
        // frames yet, so lastFrameReceivedAt may still hold a stale timestamp
        // from a previous connection on this same actor instance.
        let floor = max(lastFrameReceivedAt, connectedAt ?? .distantPast)
        let age = Date().timeIntervalSince(floor)
        guard Self.isStale(lastFrameAge: age) else { return }
        logger.warning("Frame watchdog stale — role=\(self.role, privacy: .public) gen=\(gen, privacy: .public) frameAgeSeconds=\(Int(age), privacy: .public) — tearing down")
        teardown(reason: "frame-watchdog")
    }

    private func sendHealthCheck(generation gen: UInt64) async {
        guard connectionGeneration == gen else { return }
        // A health req sent before hello-ok races the connect request on slow
        // handshakes. Stuck handshakes are already covered by the 10s
        // handshake-timeout task, so skipping here is safe.
        guard handshakeComplete else { return }

        let requestId = UUID().uuidString
        let request = GatewayRequest(
            type: "req", id: requestId, method: "health", params: HealthParams()
        )
        // 10s health deadline, matching VibeTerm cadence.
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                inFlightHealthAcks[requestId] = continuation
                healthDeadlineTask?.cancel()
                healthDeadlineTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    await self?.handleHealthTimeout(generation: gen, requestId: requestId)
                }
                Task {
                    do {
                        try await self.sendJSON(request)
                    } catch {
                        self.failHealthAckIfPending(requestId: requestId, error: error)
                    }
                }
            }
            handleHealthSuccess(generation: gen)
        } catch {
            guard connectionGeneration == gen else { return }
            if case .timeout = error as? OpenClawError { return }
            // Immediate send error means the socket is no longer viable.
            // Without teardown here, receiveLoop stays blocked on task.receive()
            // and the connection sits in a false-.connected state forever
            // (observed: 10h silent drop with CLOSED socket, no reconnect).
            logger.warning("Health check failed: \(error.localizedDescription, privacy: .public) — tearing down")
            teardown(reason: "health-send-failed")
        }
    }

    // internal (not private): test seam for OpenClawWSClientHealthLivenessTests.
    func handleHealthTimeout(generation gen: UInt64, requestId: String) {
        guard connectionGeneration == gen else { return }
        guard inFlightHealthAcks[requestId] != nil else { return }
        // Frames arriving within the last 5s prove the socket is alive — the
        // health ack is stuck behind inbound load, not a dead connection.
        let sinceLastFrameMs = Int(Date().timeIntervalSince(lastFrameReceivedAt) * 1000)
        if sinceLastFrameMs < 5000 {
            failHealthAckIfPending(requestId: requestId, error: OpenClawError.timeout)
            return
        }
        consecutiveHealthTimeouts += 1
        // Require 2 consecutive timeouts before killing: one slow ack must not
        // execute a live connection. Truly dead sockets are still detected in
        // ~2 health cycles (~28s worst case matching VibeTerm).
        guard consecutiveHealthTimeouts >= 2 else {
            failHealthAckIfPending(requestId: requestId, error: OpenClawError.timeout)
            return
        }
        logger.warning("Health timeout — tearing down connection")
        failHealthAckIfPending(requestId: requestId, error: OpenClawError.timeout)
        teardown(reason: "health-timeout")
    }

    // internal (not private): test seam for OpenClawWSClientHealthLivenessTests.
    func handleHealthSuccess(generation gen: UInt64) {
        guard connectionGeneration == gen else { return }
        consecutiveHealthTimeouts = 0
    }

    private func failHealthAckIfPending(requestId: String, error: Error) {
        guard let continuation = inFlightHealthAcks.removeValue(forKey: requestId) else { return }
        healthDeadlineTask?.cancel()
        healthDeadlineTask = nil
        continuation.resume(throwing: error)
    }

    private func resumeHealthAckIfPending(requestId: String, ok: Bool, error: IncomingError?) {
        guard let continuation = inFlightHealthAcks.removeValue(forKey: requestId) else { return }
        healthDeadlineTask?.cancel()
        healthDeadlineTask = nil
        if ok {
            continuation.resume()
        } else if let error {
            continuation.resume(throwing: OpenClawError.serverError(code: error.code, message: error.message))
        } else {
            continuation.resume(throwing: OpenClawError.unknown("health request failed"))
        }
    }

    func isHandshakeStuck() -> Bool {
        isConnected && !handshakeComplete
    }

    private func isHandshakeStuck(generation gen: UInt64) -> Bool {
        connectionGeneration == gen && isConnected && !handshakeComplete
    }

    // MARK: - Debug Snapshot

    /// Point-in-time view of one socket, for `/v1/debug/ws`. Never carries a
    /// token, URL, or payload body.
    struct WSClientSnapshot: Codable, Equatable {
        let role: String
        let connected: Bool
        let generation: UInt64
        let connectedAt: Date?
        let lastFrameAgeSeconds: Double?
        /// Every counter above restarts at zero when the app does, so each row
        /// carries who it was counted by. Without this, "the socket held all
        /// night" and "the app restarted an hour ago" read identically.
        /// `connectAttempts`/`closeFramesSent` are attempts by this client;
        /// whether they arrived is only answerable from the Gateway's side.
        let pid: Int32
        let processStartedAt: Date
        let connectAttempts: Int
        let closeFramesSent: Int
        /// nil when no teardown has seen a code yet. 1006 means the socket was
        /// already gone; 1001 means an intentional close was the last thing on
        /// it. This is the distinction `cause=n/a` on the Gateway side cannot
        /// make.
        let lastObservedCloseCode: Int?
    }

    func snapshot() -> WSClientSnapshot {
        let frameAge: Double?
        if let connectedAt, lastFrameReceivedAt >= connectedAt {
            frameAge = Date().timeIntervalSince(lastFrameReceivedAt)
        } else {
            // No frame has arrived on THIS connection yet (or there is no
            // connection at all) — reporting the previous connection's stale
            // lastFrameReceivedAt here would be misleading.
            frameAge = nil
        }
        return WSClientSnapshot(
            role: role,
            connected: isConnected,
            generation: connectionGeneration,
            connectedAt: connectedAt,
            lastFrameAgeSeconds: frameAge,
            pid: ProcessIdentity.pid,
            processStartedAt: ProcessIdentity.startedAt,
            connectAttempts: connectAttempts,
            closeFramesSent: closeFramesSent,
            lastObservedCloseCode: lastObservedCloseCode
        )
    }

    // MARK: - Process-Wide Debug Registry
    //
    // Exists ONLY to answer /v1/debug/ws — never read by any connect/reconnect
    // decision, which stays entirely inside each actor instance's own state.
    // A `let` holding a lock-protected Sendable box (not a bare static var),
    // so registration carries no concurrency-checking warnings.
    private static let registry = WSClientRegistryBox()

    /// Snapshots of every currently registered socket (both the Pet and the
    /// Ambient ingest client register themselves). A torn-down client is
    /// unregistered in teardown(), and even if unregistration raced a reader,
    /// its own `isConnected` is already false — a dead client can never be
    /// reported as connected.
    static func snapshots() async -> [WSClientSnapshot] {
        var result: [WSClientSnapshot] = []
        for client in registry.liveClients() {
            result.append(await client.snapshot())
        }
        return result
    }
}

/// Weak-referencing, lock-protected registry of live `OpenClawWSClient`
/// instances. A plain `weak` map so a registry entry never keeps a
/// torn-down/deallocated client alive; `@unchecked Sendable` because all
/// mutable state is behind `lock`.
private final class WSClientRegistryBox: @unchecked Sendable {
    private final class WeakBox {
        weak var client: OpenClawWSClient?
        init(_ client: OpenClawWSClient) { self.client = client }
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: WeakBox] = [:]

    func register(_ client: OpenClawWSClient) {
        lock.lock()
        entries[ObjectIdentifier(client)] = WeakBox(client)
        lock.unlock()
    }

    func unregister(_ client: OpenClawWSClient) {
        lock.lock()
        entries.removeValue(forKey: ObjectIdentifier(client))
        lock.unlock()
    }

    func liveClients() -> [OpenClawWSClient] {
        lock.lock()
        let clients = entries.values.compactMap { $0.client }
        lock.unlock()
        return clients
    }
}

// MARK: - Config Reader

/// Read OpenClaw Gateway config from ~/.openclaw/openclaw.json
func readOpenClawGatewayConfig() -> (token: String, port: Int, host: String)? {
    guard let info = OpenClawGatewayInfo.load() else { return nil }
    return (token: info.token, port: info.port, host: info.host ?? "127.0.0.1")
}
