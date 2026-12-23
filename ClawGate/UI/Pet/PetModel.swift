import AppKit
import Combine
import CryptoKit
import Foundation
import Network
import os

/// ViewModel for the pet character system
final class PetModel: NSObject, ObservableObject {
    private struct PetRenderMetrics {
        static let assetWidth: CGFloat = 688
        static let assetHeight: CGFloat = 768
        static let baselineCharacterSize: CGFloat = 128
        static let baselineWindowSize: CGFloat = baselineCharacterSize + 20
        static let baselineRenderedWidth: CGFloat = assetWidth * (baselineWindowSize / assetHeight)
        static let overlapRatio: CGFloat = (baselineCharacterSize * 0.15) / baselineRenderedWidth

        let windowSize: CGFloat
        let scale: CGFloat
        let renderedWidth: CGFloat
        let renderedHeight: CGFloat
        let horizontalInset: CGFloat
        let overlap: CGFloat

        init(windowSize: CGFloat) {
            self.windowSize = windowSize
            scale = windowSize / Self.assetHeight
            renderedWidth = Self.assetWidth * scale
            renderedHeight = Self.assetHeight * scale
            horizontalInset = (windowSize - renderedWidth) / 2.0
            overlap = renderedWidth * Self.overlapRatio
        }

        func hiddenPoseOffsetX(for expression: PetExpression, side: PlacementSide) -> CGFloat {
            // Asset-pixel horizontal shift applied on top of the flush-edge
            // position when Chi is in a hide-peek pose. Values tuned so the
            // peeking body sits flush against the window edge without biting
            // into the window content. Tweaked 2026-04-10 from 77/95 → 74/92
            // → 72/90 (pulled 5 asset px outward on all three peek variants).
            let deltaPx: CGFloat
            switch expression {
            case .hidePeek, .hidePeek3:
                deltaPx = 72
            case .hidePeek2:
                deltaPx = 90
            default:
                deltaPx = 0
            }
            let deltaPt = deltaPx * scale
            return side == .right ? -deltaPt : deltaPt
        }

        var clawFix: CGFloat {
            overlap - horizontalInset
        }
    }

    // MARK: - Persistence keys (UserDefaults)
    private enum PersistKey {
        static let isVisible           = "pet.isVisible"
        static let isTrackingEnabled   = "pet.isTrackingEnabled"
        static let isBubbleEnabled     = "pet.isBubbleEnabled"
        static let isWhisperEnabled    = "pet.isWhisperEnabled"
        static let characterSize       = "pet.characterSize"
        static let opacity             = "pet.opacity"
        static let hideAfterMinutes    = "pet.hideAfterMinutes"
    }

    @Published var messages: [OpenClawChatMessage] = []
    @Published var inputText: String = ""
    @Published var connectionState: ConnectionState = .disconnected
    @Published var isStreaming = false
    @Published var opacity: Double = PetModel.loadOpacity() {
        didSet { UserDefaults.standard.set(opacity, forKey: PersistKey.opacity) }
    }
    @Published var streamingText: String = ""
    @Published var whisperText: String?       // Layer 1: brief reaction text
    @Published var notificationMessage: OpenClawChatMessage?  // Independent notification
    @Published var pendingScreenshotOffer: ScreenshotOffer?
    @Published var petMode: PetMode = .secretary
    private var hasEverConnected = false
    @Published var isVisible: Bool = PetModel.loadBool(PersistKey.isVisible, default: true) {
        didSet { UserDefaults.standard.set(isVisible, forKey: PersistKey.isVisible) }
    }
    @Published var isTrackingEnabled: Bool = PetModel.loadBool(PersistKey.isTrackingEnabled, default: true) {
        didSet { UserDefaults.standard.set(isTrackingEnabled, forKey: PersistKey.isTrackingEnabled) }
    }
    @Published var isBubbleEnabled: Bool = PetModel.loadBool(PersistKey.isBubbleEnabled, default: true) {
        didSet { UserDefaults.standard.set(isBubbleEnabled, forKey: PersistKey.isBubbleEnabled) }
    }
    @Published var isWhisperEnabled: Bool = PetModel.loadBool(PersistKey.isWhisperEnabled, default: true) {
        didSet { UserDefaults.standard.set(isWhisperEnabled, forKey: PersistKey.isWhisperEnabled) }
    }
    @Published var characterSize: CGFloat = PetModel.loadCharacterSize() {
        didSet { UserDefaults.standard.set(Double(characterSize), forKey: PersistKey.characterSize) }
    }

    private static func loadBool(_ key: String, default defaultValue: Bool) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil { return defaultValue }
        return UserDefaults.standard.bool(forKey: key)
    }
    private static func loadOpacity() -> Double {
        if UserDefaults.standard.object(forKey: PersistKey.opacity) == nil { return 1.0 }
        let v = UserDefaults.standard.double(forKey: PersistKey.opacity)
        return (v > 0) ? v : 1.0
    }
    private static func loadCharacterSize() -> CGFloat {
        if UserDefaults.standard.object(forKey: PersistKey.characterSize) == nil { return 128 }
        let v = UserDefaults.standard.double(forKey: PersistKey.characterSize)
        return (v > 0) ? CGFloat(v) : 128
    }
    private static func loadHideAfterMinutes() -> Double {
        if UserDefaults.standard.object(forKey: PersistKey.hideAfterMinutes) == nil { return 0.5 }
        return UserDefaults.standard.double(forKey: PersistKey.hideAfterMinutes)
    }
    @Published var notificationHistory: [NotificationEntry] = []
    @Published var summonResults: [NotificationEntry] = []
    @Published var logReplies: [NotificationEntry] = []
    @Published var logSceneNames: [String: String] = [:]  // scene id -> ちー命名 (memory only)
    @Published var logThreadPaneOpen: Bool = true
    @Published var logAwaitingReply: Bool = false
    /// Durable, user-facing warnings that persisted history could not be fully
    /// read at load — whole-file corruption OR a partial drop of undecodable
    /// entries (which is silent loss in miniature: the next save rewrites
    /// without the dropped entries). Body-free, persisted across launches until
    /// the user acknowledges, and exposed as a Published status a future UI
    /// (rendering is Wave C) can bind to — NEVER injected into the conversation
    /// as a "ちー" (source == "log") entry.
    /// Typed, body-free Log dispatch status (D3/D110-form): surfaced instead of
    /// persisting a meaningless model body into the conversation. `nil` when
    /// there is nothing to show. Wave C renders it; it is never mixed into
    /// `logReplies`.
    @Published var logDispatchStatus: PetLogDispatchStatus?
    @Published var logRecoveryWarnings: [PetLogRecoveryWarning] = []
    /// True when the durable warning store itself could not be trusted — either
    /// its persisted state was unreadable at load (both primary and backup) or a
    /// write/acknowledge could not be committed. A fail-visible signal that the
    /// "warnings survive until acknowledged" guarantee is currently degraded.
    @Published var recoveryWarningPersistenceDegraded: Bool = false
    @Published var localResults: [NotificationEntry] = []
    @Published private(set) var pendingTabRequests: [PetTabRequest] = []
    @Published private(set) var summonScrollGeneration: UInt64 = 0
    private var nextTabRequestGeneration: UInt64 = 0
    static let maxPendingTabRequests = 32

    let stateMachine = PetStateMachine()
    let characterManager = CharacterManager()
    lazy var moveController = MoveController(stateMachine: stateMachine)

    private let wsClient = OpenClawWSClient(role: "pet")
    /// Independent, purpose-bound transport for the exact-job minutes pilot.
    /// It is inert until the explicit local pilot checkpoint is present.
    private let minutesWSClient = OpenClawWSClient(role: "minutes", executionPurpose: "retained-minutes")
    private var sessionKey: String?
    private var eventTask: Task<Void, Never>?
    private var minutesEventTask: Task<Void, Never>?
    private var minutesConnectionAttempted = false
    /// When `connectionState` last became `.connecting`. Cleared once it
    /// leaves `.connecting` (to `.connected`, `.disconnected`, or `.error`).
    /// Used by `shouldForceReconnect` to detect a connect attempt stuck
    /// forever in `.connecting` (measured 18- and 78-minute holes,
    /// 2026-09-22) — that state is otherwise invisible to the reconnect
    /// timer, which skips `.connecting` outright.
    private var connectingSince: Date?
    private var streamingMessageId: String?
    private var streamingRunId: String?
    private var whisperDismissTask: Task<Void, Never>?
    private var notificationDismissTask: Task<Void, Never>?
    private var speakTimeoutTask: Task<Void, Never>?
    private var deltaIdleTask: Task<Void, Never>?
    private var idleTimer: Timer?
    private var reconnectTimer: Timer?
    private var windowTrackingTimer: Timer?
    private var notificationObserver: NSObjectProtocol?
    private var didCleanup = false
    private var trackingTickCount = 0
    @Published var isPinned: Bool = false
    private(set) var lastTrackedApp: NSRunningApplication?
    /// The AX window element Chi is currently following (for context capture)
    private var lastTrackedWindow: AXUIElement?
    private(set) var lastTrackedWindowFrame: CGRect?
    enum PlacementSide { case left, right }
    private(set) var lastPlacementSide: PlacementSide = .right
    private var lockedPlacementSide: PlacementSide?
    private var lockedPlacementWindowFrame: CGRect?

    // MARK: - Hide behind window
    @Published var isHiding = false
    /// Minutes of idle before hiding. 0 = disabled. Min 0.5.
    var hideAfterMinutes: Double = PetModel.loadHideAfterMinutes() {
        didSet { UserDefaults.standard.set(hideAfterMinutes, forKey: PersistKey.hideAfterMinutes) }
    }
    private var lastActivityTime = Date()
    private var hideCheckTimer: Timer?
    private var clawWaveTimer: Timer?
    private var zzzTimer: Timer?
    private var lastZzzAt: Date?
    private var unhideWaveOnArrival = false

    /// Pet interaction mode (right-click menu)
    enum PetMode: String, CaseIterable {
        case secretary = "秘書"
        case watching = "見守り"
        case quiet = "静音"
    }

    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case error(String)
    }

    // MARK: - Connection

    func connect() {
        guard connectionState != .connecting && connectionState != .connected else { return }
        guard let gatewayConfig = readOpenClawGatewayConfig() else {
            NSLog("[Pet] Gateway config not found in ~/.openclaw/openclaw.json")
            connectionState = .disconnected
            return
        }

        let appConfig = ConfigStore().load()
        let host = appConfig.openclawHost.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        let port = appConfig.openclawPort
        guard !host.isEmpty,
              (1...65535).contains(port),
              let url = URL(string: "ws://\(host):\(port)/") else {
            connectionState = .error("Invalid URL")
            return
        }
        NSLog("[Pet] Connecting to Gateway: %@", url.absoluteString)

        connectionState = .connecting
        connectingSince = Date()

        eventTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await wsClient.connect(url: url, token: gatewayConfig.token)
                for await event in stream {
                    self.handleEvent(event)
                }
                // Stream ended
                await MainActor.run {
                    self.teardownMinutesConnection()
                    self.connectionState = .disconnected
                    self.connectingSince = nil
                    self.stateMachine.handle(.disconnected)
                }
            } catch {
                NSLog("[Pet] Connection error: %@", "\(error)")
                await MainActor.run {
                    self.teardownMinutesConnection()
                    self.connectionState = .error("\(error)")
                    self.connectingSince = nil
                    self.stateMachine.handle(.disconnected)
                }
            }
        }
    }

    func disconnect() {
        eventTask?.cancel()
        eventTask = nil
        Task { await wsClient.disconnect() }
        teardownMinutesConnection()
        connectionState = .disconnected
        stateMachine.handle(.disconnected)
    }

    /// Close the dedicated minutes socket with the ordinary Pet socket. Its
    /// stream is intentionally consumed and discarded; no event reaches the
    /// normal message, notification, or TTS pipeline.
    private func teardownMinutesConnection() {
        minutesEventTask?.cancel()
        minutesEventTask = nil
        minutesConnectionAttempted = false
        Task { await minutesWSClient.disconnect(reason: "pet-disconnect") }
    }

    private func connectMinutesIfNeeded() async throws {
        guard !minutesConnectionAttempted else {
            try await minutesWSClient.waitForDedicatedMinutesReadiness()
            return
        }
        guard let gatewayConfig = readOpenClawGatewayConfig() else {
            throw OpenClawError.connectionFailed("Gateway config not found")
        }
        let appConfig = ConfigStore().load()
        let host = appConfig.openclawHost.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(appConfig.openclawPort),
              let url = URL(string: "ws://\(host):\(appConfig.openclawPort)/") else {
            throw OpenClawError.connectionFailed("Invalid URL")
        }
        let stream = try await minutesWSClient.connect(url: url, token: gatewayConfig.token)
        guard !Task.isCancelled, !didCleanup, connectionState == .connected, sessionKey != nil else {
            await minutesWSClient.disconnect(reason: "minutes-owner-lost")
            throw CancellationError()
        }
        minutesConnectionAttempted = true
        minutesEventTask = Task { @MainActor [weak self] in
            for await _ in stream { }
            guard !Task.isCancelled else { return }
            self?.teardownMinutesConnection()
        }
        try await minutesWSClient.waitForDedicatedMinutesReadiness()
    }

    /// `disconnect()` for the one case where this process is about to stop
    /// existing: it waits for the socket to actually close instead of leaving it
    /// to a detached Task.
    ///
    /// On quit, `applicationWillTerminate` returns and the process exits, so a
    /// `Task { await ... }` started there usually never runs — the `.goingAway`
    /// close frame is composed and then dies with the process. The Gateway
    /// therefore learns nothing and only notices ~100s later when pings stop
    /// going unanswered. Measured 2026-09-22: across a whole day, neither this
    /// Mac nor the one on the Gateway's own loopback delivered a single code
    /// 1001 close. Not a relay problem — no intentional close was ever sent.
    ///
    /// Blocking the main thread is acceptable here and nowhere else: the app is
    /// exiting, and the wait is bounded. A timeout just proceeds to exit, which
    /// is exactly the old behaviour.
    func disconnectBlocking(timeout: TimeInterval = 1.0) {
        eventTask?.cancel()
        eventTask = nil
        let done = DispatchSemaphore(value: 0)
        Task {
            await wsClient.disconnect(reason: "quit")
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        connectionState = .disconnected
        stateMachine.handle(.disconnected)
    }

    // MARK: - Send

    func send() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let sessionKey else { return }

        let userMsg = OpenClawChatMessage(role: .user, text: text)
        messages.append(userMsg)
        inputText = ""

        Task { [weak self] in
            guard let self else { return }
            do {
                try await wsClient.sendMessage(text, sessionKey: sessionKey)
            } catch {
                await MainActor.run {
                    self.messages.append(OpenClawChatMessage(
                        role: .assistant, text: "Error: \(error)"))
                }
            }
        }
    }

    // MARK: - Event Handling

    /// Idle window after the last delta before an in-flight streaming reply is
    /// finalized with whatever text has accumulated so far. Overridable for tests.
    static var deltaIdleTimeoutNanos: UInt64 = 5_000_000_000

    /// How long to wait for a "質問まとめ" (Log summarize) reply before giving up.
    /// 600s (mitigation): a real answer can take many minutes (2026-08-09
    /// incident: a 9m9s reply was dropped by the old 180s deadline). This is a
    /// provisional mitigation, NOT a D61/D62 completion. Overridable for tests.
    static var logAwaitingReplyTimeoutSeconds: TimeInterval = 600

    /// Structured, retroactively-queryable telemetry for Pet Log envelope
    /// dispatch. Body-free: request/action ids, sizes, and policy only — never
    /// the instruction or transcript text. `log show --predicate
    /// 'subsystem == "com.clawgate" && category == "PetLog"'`.
    static let petLogTelemetry = Logger(subsystem: "com.clawgate", category: "PetLog")

    /// How long a shared-path summon (scene naming / omakase / ask / draft_pr)
    /// may wait for a reply before its slot is reclaimed. Overridable for tests.
    static var summonReplyTimeoutSeconds: TimeInterval = 180

    private enum SharedSummonPhase {
        case awaitingRunId
        case running
    }

    private struct SharedSummonOwner {
        let token: UUID
        let source: String
        var phase: SharedSummonPhase
        var runId: String?
        let omakaseContext: OmakaseContext?
    }

    private var sharedSummonOwner: SharedSummonOwner?
    private var draftPlacementOwnerToken: UUID?

    func handleEvent(_ event: OpenClawEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch event {
            case .connected(_, let key):
                let wasConnected = (self.connectionState == .connected)
                self.sessionKey = key
                self.connectionState = .connected
                self.connectingSince = nil
                self.stateMachine.handle(.reconnected)
                NSLog("[Pet] Connected to Gateway, sessionKey=%@", key)
                if self.hasEverConnected && !wasConnected {
                    self.showWhisper("Connected")
                }
                self.hasEverConnected = true
                if !wasConnected { self.prepareMinutesPublisherIdentity() }
                // Pending minutes are durable meeting records, not a timer
                // attempt. Reconnect is therefore a queue-drain trigger.
                if !wasConnected { self.recoverMinutesAfterConnection(connectionRestored: true) }
                self.drainPendingMinutes()
                Task { [weak self] in
                    guard let self, let key = self.sessionKey else { return }
                    try? await self.wsClient.subscribeToSession(sessionKey: key)
                    try? await self.wsClient.subscribeToSession(sessionKey: Self.minutesSessionKey(for: key))
                    // Subscribe to proactive heartbeat for realtime notifications
                    try? await self.wsClient.subscribeToSession(sessionKey: "agent:main:proactive:heartbeat")
                }

            case .reminder(let payload):
                ReminderReadoutService.shared.handle(payload)

            case .message(let msg):
                // Bounded, non-content metadata only — never the message body,
                // which for Pet Log answers can contain private
                // ambient-transcript-derived content (leaks into the unified
                // system log otherwise).
                NSLog("[Pet] message event: role=%@ proactive=%d id=%@",
                      msg.role == .assistant ? "assistant" : "user",
                      msg.isProactive ? 1 : 0, msg.id)

                // Proactive messages always go to Notifications, never
                // Summon — checked first and unconditionally, independent of
                // any pending summon's run correlation.
                if msg.isProactive {
                    if self.pendingSummonSource == nil {
                        self.isStreaming = false
                        self.streamingText = ""
                    }
                    self.showNotification(msg)
                    self.stateMachine.handle(.assistantFinished)
                    break
                }

                // Route summon responses to Summon tab — but only if it's
                // actually our run. A stale run's late final (e.g. a
                // superseded/duplicate chat.send) must not touch ANY state
                // belonging to a different, still-in-flight summon —
                // including isStreaming/streamingText — so this check runs
                // before any state mutation, not after.
                if msg.role == .assistant, let source = self.pendingSummonSource {
                    if !self.summonEventMatchesCurrentOwner(runId: msg.owner?.runId) {
                        break
                    }
                    let owner = self.sharedSummonOwner
                    let reply = source == Self.minutesSource
                        && self.streamingRunId == msg.owner?.runId
                        ? MeetingMinutesParser.completeReply(final: msg.text, streamed: self.streamingText)
                        : msg.text
                    self.isStreaming = false
                    self.streamingText = ""
                    if let owner {
                        self.releaseSharedSummon(owner)
                    } else {
                        self.summonWatchdogToken = nil
                        self.pendingSummonSource = nil
                        self.pendingSummonRunId = nil
                    }
                    self.addSummonResult(
                        text: reply,
                        source: source,
                        parseAsStructured: source == "log",
                        owner: owner)
                    self.stateMachine.handle(.assistantFinished)
                    break
                }

                self.isStreaming = false
                self.streamingText = ""
                let isNew: Bool
                if let idx = self.messages.firstIndex(where: { $0.id == msg.id }) {
                    self.messages[idx].text = msg.text
                    self.messages[idx].isStreaming = false
                    isNew = false
                } else {
                    self.messages.append(msg)
                    isNew = true
                }
                self.stateMachine.handle(.assistantFinished)
                // Show notification for new assistant messages (independent of state machine)
                if isNew && msg.role == .assistant {
                    self.showNotification(msg)
                }

            case .delta(let eventId, let text):
                let messageId = eventId.messageId
                if self.pendingSummonSource != nil,
                   !self.summonEventMatchesCurrentOwner(runId: eventId.runId) {
                    // Delta from a stale/different run — drop it rather than
                    // let it pollute the pending summon's accumulation or
                    // leak into the plain chat pane.
                    break
                }
                let isSummon = self.pendingSummonSource != nil
                if self.pendingSummonSource == Self.minutesSource
                    || self.pendingSummonSource == Self.minutesSummarySource {
                    self.minutesRunSawDelta = true
                }
                if self.streamingMessageId != messageId {
                    self.streamingMessageId = messageId
                    self.streamingRunId = eventId.runId
                    self.streamingText = text
                    self.isStreaming = true
                    if !isSummon {
                        let streamingMsg = OpenClawChatMessage(
                            id: messageId, role: .assistant, text: text, isStreaming: true)
                        self.messages.append(streamingMsg)
                    }
                    // Only show speak animation if chat is open
                    if self.stateMachine.isChatOpen {
                        self.stateMachine.handle(.assistantStarted)
                    }
                } else {
                    self.streamingText += text
                    if !isSummon, let idx = self.messages.firstIndex(where: { $0.id == messageId }) {
                        self.messages[idx].text = self.streamingText
                    }
                    // Reset idle timer on each delta — stop speak 5s after last delta
                    self.deltaIdleTask?.cancel()
                    // Long structured minutes may pause between chunks. Only
                    // an explicit terminal event may finalize their JSON.
                    if self.pendingSummonSource == Self.minutesSource
                        || self.pendingSummonSource == Self.minutesSummarySource { break }
                    self.deltaIdleTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: Self.deltaIdleTimeoutNanos)
                        guard !Task.isCancelled, let self else { return }
                        if self.isStreaming {
                            self.isStreaming = false
                            let mid = self.streamingMessageId
                            self.streamingMessageId = nil
                            self.finishStreamingMessage(messageId: mid, runId: self.streamingRunId)
                            self.stateMachine.handle(.assistantFinished)
                        }
                    }
                }

            case .messageComplete(let eventId):
                let messageId = eventId.messageId
                NSLog("[Pet] messageComplete: %@", messageId)
                if self.pendingSummonSource != nil,
                   !self.summonEventMatchesCurrentOwner(runId: eventId.runId) {
                    break
                }
                self.isStreaming = false
                self.streamingMessageId = nil
                self.finishStreamingMessage(messageId: messageId, runId: eventId.runId)
                self.stateMachine.handle(.assistantFinished)

            case .runFailed(let eventOwner, let reason):
                // Only minutes act on this so far; every other summon keeps
                // its existing timeout behavior.
                guard let owner = self.sharedSummonOwner,
                      owner.source == Self.minutesSource || owner.source == Self.minutesSummarySource,
                      owner.phase == .running else { break }
                // The Gateway's own run id for a failed turn need not be the
                // ACK run id, so a failure on this session before our run has
                // streamed anything is taken as ours. At worst a live run is
                // asked again after the backoff.
                let minutesKey = self.sessionKey.map(Self.minutesSessionKey(for:))
                let sameSession = eventOwner.sessionKey == nil || eventOwner.sessionKey == minutesKey
                    || (minutesKey.map { eventOwner.sessionKey?.hasSuffix($0) == true } ?? false)
                Self.petLogTelemetry.notice("minutesRunFailedEvent run=\(eventOwner.runId ?? "nil", privacy: .public) session=\(eventOwner.sessionKey ?? "nil", privacy: .public) mine=\(self.summonEventMatchesCurrentOwner(runId: eventOwner.runId), privacy: .public) streamed=\(self.minutesRunSawDelta, privacy: .public)")
                guard self.summonEventMatchesCurrentOwner(runId: eventOwner.runId)
                        || (sameSession && !self.minutesRunSawDelta) else { break }
                if owner.source == Self.minutesSummarySource {
                    self.releaseSharedSummon(owner)
                    // Retained final passes never consume ordinary run events.
                    break
                }
                NSLog("[Pet] minutes run failed: %@", reason)
                self.failMinutesPart(reason: "Chi が返事を書く前に処理を終えました（\(reason)）",
                                     waitForConnection: Self.isRecoverableMinutesServiceFailure(reason))

            case .history(let msgs):
                NSLog("[Pet] Loaded %d history messages", msgs.count)
                self.messages = msgs

            case .error(let err):
                switch err {
                case .connectionFailed(let msg):
                    self.connectionState = .error(msg)
                case .serverError(_, let msg):
                    self.connectionState = .error(msg)
                default:
                    self.connectionState = .error("\(err)")
                }
                self.connectingSince = nil

            case .disconnected:
                let wasConnected = (self.connectionState == .connected)
                Task { await MeetingMinutesPublisher.shared.disconnect() }
                self.connectionState = .disconnected
                self.connectingSince = nil
                self.stateMachine.handle(.disconnected)
                if self.hasEverConnected && wasConnected {
                    self.showWhisper("link lost")
                }
                // A mid-stream disconnect must not let the delta-idle timer
                // finalize the in-flight reply with whatever partial text has
                // accumulated so far. Cancel it and keep log in-flight state
                // intact so the real final — delivered via reconnect +
                // resubscribe — can still route correctly.
                // For non-log summons (scene naming / omakase / draft), clear
                // the slot on disconnect to prevent a stale pending state from
                // permanently blocking new Log actions.
                self.deltaIdleTask?.cancel()
                self.deltaIdleTask = nil
                self.isStreaming = false
                self.streamingMessageId = nil
                self.streamingRunId = nil
                self.streamingText = ""
                if let summary = self.pendingSummaryPass {
                    // Reopen the durable final-pass owner on reconnect; never
                    // redispatch an uncertain request under a fresh key.
                    self.minutesFinalTask?.cancel()
                    self.pendingSummaryPass = nil
                    self.summaryPassQueue.insert(summary.id, at: 0)
                }
                if self.pendingSummonSource == Self.minutesSource {
                    // The durable record remains pending; only the in-flight
                    // transport ownership is discarded so reconnect can drain
                    // it again without treating the disconnect as a failure.
                    if let id = self.pendingMinutesMeetingID {
                        self.minutesAttempts[id] = 0
                        self.minutesNotBefore[id] = nil
                    }
                    self.pendingMinutesMeetingID = nil
                }
                if self.pendingSummonSource != "log" {
                    self.releaseSharedSummonIfPresent()
                    self.summonWatchdogToken = nil
                    self.pendingSummonSource = nil
                    self.pendingSummonRunId = nil
                    self.pendingLogRequest = nil
                    self.pendingSceneNamingIDs = []
                }
            }
        }
    }

    // MARK: - History

    func loadHistory() {
        guard let sessionKey else { return }
        Task { [weak self] in
            guard let self else { return }
            try? await self.wsClient.chatHistory(sessionKey: sessionKey, limit: 50)
        }
    }

    // MARK: - Notification (independent of state machine)

    func showNotification(_ msg: OpenClawChatMessage) {
        NSLog("[Pet] showNotification: bubbleEnabled=%d chatOpen=%d id=%@", isBubbleEnabled ? 1 : 0, stateMachine.isChatOpen ? 1 : 0, msg.id)

        // Always save to history
        addNotificationEntry(text: msg.text, source: msg.isProactive ? "proactive" : "gateway")

        guard isBubbleEnabled, !stateMachine.isChatOpen else {
            NSLog("[Pet] showNotification suppressed")
            return
        }
        notificationMessage = msg
        notificationDismissTask?.cancel()
        notificationDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notificationMessage = nil
        }
    }

    func dismissNotification() {
        notificationDismissTask?.cancel()
        notificationMessage = nil
    }

    func showScreenshotOffer(_ offer: ScreenshotOffer) {
        addLocalEntry(text: offer.mentionText, source: offer.sourceKind.rawValue)
        showWhisper("Screenshot ready.", duration: 2.5)

        guard isBubbleEnabled, !stateMachine.isChatOpen else {
            NSLog("[Pet] screenshot offer suppressed")
            return
        }
        pendingScreenshotOffer = offer
    }

    func dismissScreenshotOffer() {
        pendingScreenshotOffer = nil
    }

    func toggleChat() {
        noteActivity()
        if stateMachine.isChatOpen {
            stateMachine.isChatOpen = false
        } else {
            stateMachine.isChatOpen = true
            dismissNotification()
        }
    }

    // MARK: - Layer 1: Whisper (brief reaction)

    func showWhisper(_ text: String, duration: TimeInterval = 3.0) {
        guard petMode != .quiet, isWhisperEnabled else { return }
        whisperText = text
        whisperDismissTask?.cancel()
        whisperDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.whisperText = nil
        }
    }

    func dismissWhisper() {
        whisperDismissTask?.cancel()
        whisperText = nil
    }

    // MARK: - Idle Variation Timer

    private var cycleWorkItem: DispatchWorkItem?

    private func startIdleTimer() {
        idleTimer?.invalidate()
        cycleWorkItem?.cancel()
        runCycle()
    }

    private var randomActions: [PetExpression] {
        var base: [PetExpression] = [.wave, .react, .blush, .idleBreathe, .funny, .secretary]
        if characterManager.selectedName == "chi-claw" {
            base += [.clawProud, .clawSnap, .clawGuard, .clawBye,
                     .clawShy, .clawClack, .clawThink, .clawPump,
                     .clawBeckon, .clawSurprise, .clawCombo]
        }
        return base
    }

    /// Randomized idle cycle — varying length, random blink timing, more action slots
    private func runCycle() {
        cycleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }

            let cycleLength = Double.random(in: 25...35)
            var events: [(Double, PetExpression, Double)] = []

            // 6-8 random blinks — frequent, natural
            for _ in 0..<Int.random(in: 6...8) {
                let t = Double.random(in: 1...(cycleLength - 1))
                let style: PetExpression = Bool.random() ? .blinkA : .blinkB
                events.append((t, style, Double.random(in: 0.3...0.5)))
            }

            // 2-4 random actions from the pool
            let actions = self.randomActions
            for _ in 0..<Int.random(in: 2...4) {
                let t = Double.random(in: 3...(cycleLength - 3))
                let action = actions.randomElement() ?? .wave
                events.append((t, action, Double.random(in: 3.5...6.0)))
            }

            // 1-2 body sway
            for _ in 0..<Int.random(in: 1...2) {
                let t = Double.random(in: 3...(cycleLength - 3))
                let body: PetExpression = Bool.random() ? .bodyA : .bodyB
                events.append((t, body, Double.random(in: 0.5...1.0)))
            }

            // Sort by time, remove overlaps (minimum 0.8s gap)
            events.sort { $0.0 < $1.0 }
            var filtered: [(Double, PetExpression, Double)] = []
            var lastEnd = 0.0
            for e in events {
                if e.0 > lastEnd + 0.8 {
                    filtered.append(e)
                    lastEnd = e.0 + e.2
                }
            }

            for (time, state, duration) in filtered {
                self.scheduleCycleAction(at: time, state: state, duration: duration)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + cycleLength) { [weak self] in
                self?.runCycle()
            }
        }
        cycleWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    private func scheduleCycleAction(at seconds: Double, state: PetExpression, duration: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.stateMachine.expression == .idle, !self.isHiding else { return }
            // NOTE: idle cycle animations are NOT activity — don't reset lastActivityTime
            self.stateMachine.expression = state
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                guard let self, self.stateMachine.expression == state else { return }
                self.stateMachine.expression = .idle
            }
        }
    }

    // MARK: - Window Tracking (follow active window)

    func onPetDragged() {
        isPinned = true
        clearPlacementLock()
        noteActivity()
    }

    func startWindowTracking() {
        windowTrackingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.isHiding {
                self.updateTargetPosition()
            } else {
                // Normal: throttle to every 5th tick (0.5s)
                self.trackingTickCount += 1
                if self.trackingTickCount >= 5 {
                    self.trackingTickCount = 0
                    self.updateTargetPosition()
                }
            }
        }
    }

    private func clearPlacementLock() {
        lockedPlacementSide = nil
        lockedPlacementWindowFrame = nil
    }

    private func releasePinIfNeeded() {
        guard isPinned else { return }
        isPinned = false
        noteActivity()
    }

    func unpinFromClickIfNeeded() -> Bool {
        guard isPinned else { return false }
        releasePinIfNeeded()
        return true
    }

    private func pinnedFrameIsOnAnyScreen() -> Bool {
        guard let origin = moveController.currentOrigin else { return true }
        let petSize: CGFloat = characterSize + 20
        let frame = CGRect(x: origin.x, y: origin.y, width: petSize, height: petSize)
        return NSScreen.screens.contains { $0.frame.intersects(frame) }
    }

    private func setPlacementLock(side: PlacementSide, frame: CGRect) {
        lockedPlacementSide = side
        lockedPlacementWindowFrame = frame
    }

    private func setHiddenSide(_ side: PlacementSide, resetPeekPose: Bool = false) {
        hidingSide = side
        lastPlacementSide = side
        stateMachine.hideAnimationSuffix = side == .left ? "-left" : ""

        guard resetPeekPose else { return }
        switch stateMachine.expression {
        case .hidePeek, .hidePeek2, .hidePeek3:
            stateMachine.expression = .hideClaw
        default:
            break
        }
    }

    private func appKitRectForTrackedFrame(_ frame: CGRect) -> CGRect {
        let desktopMaxY = NSScreen.screens.map(\.frame.maxY).max() ?? (NSScreen.main?.frame.maxY ?? frame.maxY)
        return PetGeometry.appKitRect(forTrackedFrame: frame, desktopMaxY: desktopMaxY)
    }

    private func screenForTrackedFrame(_ frame: CGRect) -> NSScreen? {
        func area(_ rect: CGRect) -> CGFloat {
            guard !rect.isNull, !rect.isEmpty else { return 0 }
            return rect.width * rect.height
        }

        let appKitRect = appKitRectForTrackedFrame(frame)
        return NSScreen.screens.max { lhs, rhs in
            let lhsArea = area(lhs.frame.intersection(appKitRect))
            let rhsArea = area(rhs.frame.intersection(appKitRect))
            return lhsArea < rhsArea
        } ?? NSScreen.main
    }

    private enum TrackedWindowResolution {
        case accepted(element: AXUIElement?, frame: CGRect, appKitFrame: CGRect, screen: NSScreen)
        case ignored
        case unavailable
    }

    private func resolveTrackedWindow(for app: NSRunningApplication) -> TrackedWindowResolution {
        // Resolve the actual frontmost normal window first. A small front
        // window is still the visual truth; hold placement instead of falling
        // through to a larger window behind it.
        guard let cgBounds = AXQuery.topmostWindowBounds(pid: app.processIdentifier, minSize: .zero) else {
            return .unavailable
        }
        guard PetGeometry.isSubstantiveWindow(cgBounds, minimumSize: AXQuery.substantiveWindowMinimumSize) else {
            return .ignored
        }

        let appElement = AXQuery.applicationElement(pid: app.processIdentifier)
        // AX reads are synchronous at this call site (the tracking timer is
        // main-queue owned), so cap each cross-process message. This keeps a
        // wedged target app from turning one tracking tick into an unbounded
        // UI stall while preserving the existing placement decisions.
        let probeStart = DispatchTime.now().uptimeNanoseconds
        func remainingProbeBudget() -> TimeInterval {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - probeStart) / 1_000_000_000
            return max(0, AXActions.petTrackingAXBudget - elapsed)
        }
        let initialRemaining = remainingProbeBudget()
        guard initialRemaining > 0.001 else {
            let screen = screenForTrackedFrame(cgBounds)
            return .accepted(element: nil, frame: cgBounds, appKitFrame: appKitRectForTrackedFrame(cgBounds), screen: screen ?? NSScreen.main ?? NSScreen.screens.first!)
        }
        AXUIElementSetMessagingTimeout(appElement, Float(min(AXActions.mainCallbackTimeout, initialRemaining)))
        let windows = AXQuery.windows(appElement: appElement)
        let focused: AXUIElement?
        let afterWindows = remainingProbeBudget()
        if afterWindows > 0.001 {
            AXUIElementSetMessagingTimeout(appElement, Float(min(AXActions.mainCallbackTimeout, afterWindows)))
            focused = AXQuery.focusedWindow(appElement: appElement)
        } else {
            focused = nil
        }

        var candidates: [AXUIElement] = []
        for window in [focused].compactMap({ $0 }) + windows {
            if candidates.contains(where: { CFEqual($0, window) }) { continue }
            candidates.append(window)
        }
        for candidate in candidates.prefix(8) {
            let remaining = remainingProbeBudget()
            guard remaining > 0.001 else { break }
            let axFrame = AXQuery.copyFrameAttribute(candidate, beforeEachMessage: {
                let budget = remainingProbeBudget()
                guard budget > 0.001 else { return false }
                AXUIElementSetMessagingTimeout(candidate, Float(min(AXActions.mainCallbackTimeout, budget)))
                return true
            })
            guard let axFrame, PetGeometry.roughlySameFrame(axFrame, cgBounds) else { continue }
            let afterFrame = remainingProbeBudget()
            guard afterFrame > 0.001 else { break }
            AXUIElementSetMessagingTimeout(candidate, Float(min(AXActions.mainCallbackTimeout, afterFrame)))
            let subrole = AXQuery.copyStringAttribute(candidate, attribute: kAXSubroleAttribute as String)
                let rejectedSubroles: Set<String> = [
                    kAXFloatingWindowSubrole as String,
                    kAXSystemFloatingWindowSubrole as String,
                    kAXDialogSubrole as String,
                    kAXSystemDialogSubrole as String,
                ]
            let afterSubrole = remainingProbeBudget()
            guard afterSubrole > 0.001 else { break }
            AXUIElementSetMessagingTimeout(candidate, Float(min(AXActions.mainCallbackTimeout, afterSubrole)))
            if (subrole.map(rejectedSubroles.contains) ?? false)
                    || AXQuery.copyBoolAttribute(candidate, attribute: kAXModalAttribute as String) == true {
                    return .ignored
            }
            if let screen = screenForTrackedFrame(axFrame) {
                return .accepted(element: candidate, frame: axFrame, appKitFrame: appKitRectForTrackedFrame(axFrame), screen: screen)
            }
            return .accepted(element: candidate, frame: axFrame, appKitFrame: appKitRectForTrackedFrame(axFrame), screen: NSScreen.main ?? NSScreen.screens.first!)
        }

        if let screen = screenForTrackedFrame(cgBounds) {
            return .accepted(element: nil, frame: cgBounds, appKitFrame: appKitRectForTrackedFrame(cgBounds), screen: screen)
        }
        return .accepted(element: nil, frame: cgBounds, appKitFrame: appKitRectForTrackedFrame(cgBounds), screen: NSScreen.main ?? NSScreen.screens.first!)
    }

    /// Teleport to normal position without walk animation
    private func updateTargetPositionImmediate() {
        let saved = isHiding
        isHiding = false  // temporarily to get normal position
        // Calculate where we should be, then teleport
        guard isTrackingEnabled else { isHiding = saved; return }
        guard let app = lastTrackedApp else { isHiding = saved; return }
        guard case let .accepted(element, frame, appKitFrame, screen) = resolveTrackedWindow(for: app) else { isHiding = saved; return }
        lastTrackedWindow = element
        lastTrackedWindowFrame = frame
        let visibleScreen = screen.visibleFrame
        let petSize: CGFloat = characterSize + 20
        let appKitY = appKitFrame.origin.y
        let metrics = PetRenderMetrics(windowSize: petSize)
        let overlap = metrics.overlap
        let rightX = frame.origin.x + frame.width - overlap
        let leftX = frame.origin.x - petSize + overlap
        let bottomY = appKitY
        var target: NSPoint
        if lastPlacementSide == .right && rightX + petSize <= visibleScreen.maxX {
            target = NSPoint(x: rightX, y: bottomY)
        } else if leftX >= visibleScreen.minX {
            target = NSPoint(x: leftX, y: bottomY)
        } else {
            moveController.stop()
            isHiding = saved
            return
        }
        target.x = max(visibleScreen.minX, min(target.x, visibleScreen.maxX - petSize))
        target.y = max(visibleScreen.minY, min(target.y, visibleScreen.maxY - petSize))
        moveController.moveTo(target, waveOnArrival: false, style: .immediate)
        isHiding = saved
    }

    private func updateTargetPosition(forceSide: PlacementSide? = nil) {
        guard isTrackingEnabled else { return }
        if isPinned {
            if !pinnedFrameIsOnAnyScreen() {
                isPinned = false
            } else {
                return
            }
        }

        let frontmost = NSWorkspace.shared.frontmostApplication
        var waveOnArrival = unhideWaveOnArrival
        unhideWaveOnArrival = false
        var resolutionForPlacement: TrackedWindowResolution?

        // Track last non-ClawGate frontmost app (ClawGate becomes frontmost on pet click)
        if let app = frontmost, app.bundleIdentifier != Bundle.main.bundleIdentifier,
           lastTrackedApp?.processIdentifier != app.processIdentifier {
            let candidateResolution = resolveTrackedWindow(for: app)
            switch candidateResolution {
            case let .accepted(element, frame, _, _):
                clearPlacementLock()
                lastTrackedApp = app
                lastTrackedWindow = element
                lastTrackedWindowFrame = frame
                resolutionForPlacement = candidateResolution
                if isHiding {
                    // Stay hidden — just teleport to the new window's edge
                    noteActivity(unhideIfNeeded: false)
                    // Fall through to the hiding branch below for immediate repositioning
                } else {
                    waveOnArrival = true
                    noteActivity(unhideIfNeeded: true)
                }
            case .ignored:
                clearPlacementLock()
                moveController.stop()
                return
            case .unavailable:
                resolutionForPlacement = .unavailable
                break
            }
        }

        guard let app = lastTrackedApp else { return }

        let resolution = resolutionForPlacement ?? resolveTrackedWindow(for: app)
        guard case let .accepted(focusedWin, frame, appKitFrame, hostScreen) = resolution else {
            if case .ignored = resolution {
                clearPlacementLock()
                moveController.stop()
                return
            }
            if isHiding {
                NSLog("[PetHide] No on-screen window for tracked app — unhiding")
                unhide()
            } else {
                moveController.stop()
            }
            lastTrackedWindow = nil
            lastTrackedWindowFrame = nil
            clearPlacementLock()
            return
        }

        // Track the specific window Chi is following (for context capture)
        lastTrackedWindow = focusedWin
        lastTrackedWindowFrame = frame

        if let lockFrame = lockedPlacementWindowFrame, !PetGeometry.roughlySameFrame(lockFrame, frame) {
            clearPlacementLock()
        }

        let screen = hostScreen.visibleFrame
        let petSize: CGFloat = characterSize + 20  // match actual window size

        // Skip fullscreen apps — but clear walk first
        if abs(frame.width - hostScreen.frame.width) < 10 && abs(frame.height - hostScreen.frame.height) < 40 {
            clearPlacementLock()
            moveController.stop()
            return
        }

        // Use desktop-global AppKit coordinates derived from the tracked frame.
        let appKitY = appKitFrame.origin.y

        let metrics = PetRenderMetrics(windowSize: petSize)
        let overlap = metrics.overlap
        let rightX = frame.origin.x + frame.width - overlap
        let leftX = frame.origin.x - petSize + overlap
        let bottomY = appKitY

        // Candidate positions: always bottom, left or right
        var candidates: [(point: NSPoint, side: PlacementSide)] = []
        if rightX + petSize <= screen.maxX {
            candidates.append((NSPoint(x: rightX, y: bottomY), .right))
        }
        if leftX >= screen.minX {
            candidates.append((NSPoint(x: leftX, y: bottomY), .left))
        }

        guard !candidates.isEmpty else {
            if isHiding {
                unhide()
                clearPlacementLock()
            }
            moveController.stop()
            return
        }

        // Hidden: stick to the side we entered hiding on, immediate move + pose offset
        if isHiding {
            var activeSide = hidingSide
            if candidates.first(where: { $0.side == activeSide }) == nil {
                if let opposite = candidates.first(where: { $0.side != activeSide }) {
                    setHiddenSide(opposite.side, resetPeekPose: true)
                    activeSide = opposite.side
                } else {
                    unhide()
                    clearPlacementLock()
                    moveController.stop()
                    return
                }
            }

            if let fixed = candidates.first(where: { $0.side == activeSide }) {
                var t = fixed.point
                // Claw-only: compensate for overlap + height-fit inset.
                // Peek variants use hiddenPoseOffsetX() below for their own
                // asset-pixel tuning (see PetRenderMetrics).
                if stateMachine.expression == .hideClaw {
                    if activeSide == .right {
                        t.x += metrics.clawFix
                    } else {
                        t.x -= metrics.clawFix
                    }
                }
                t.x += metrics.hiddenPoseOffsetX(for: stateMachine.expression, side: activeSide)
                t.x = max(screen.minX, min(t.x, screen.maxX - petSize))
                t.y = max(screen.minY, min(t.y, screen.maxY - petSize))
                moveController.moveTo(t, waveOnArrival: false, style: .immediate)
            }
            return
        }

        // Normal: pick candidate
        var target: NSPoint
        var bestSide: PlacementSide

        let effectiveForcedSide: PlacementSide?
        if let forced = forceSide {
            effectiveForcedSide = forced
        } else if moveController.isMoving, let locked = lockedPlacementSide {
            effectiveForcedSide = locked
        } else {
            clearPlacementLock()
            effectiveForcedSide = nil
        }

        if let forced = effectiveForcedSide, let match = candidates.first(where: { $0.side == forced }) {
            target = match.point
            bestSide = match.side
        } else {
            let petPos = moveController.currentOrigin ?? NSPoint(x: screen.maxX - petSize, y: screen.minY)
            target = candidates[0].point
            var bestDist = Double.infinity
            bestSide = candidates[0].side
            for c in candidates {
                let bonus: Double = c.side == lastPlacementSide ? -50 : 0
                let d = sqrt(pow(c.point.x - petPos.x, 2) + pow(c.point.y - petPos.y, 2)) + bonus
                if d < bestDist {
                    bestDist = d
                    target = c.point
                    bestSide = c.side
                }
            }
        }
        lastPlacementSide = bestSide

        target.x = max(screen.minX, min(target.x, screen.maxX - petSize))
        target.y = max(screen.minY, min(target.y, screen.maxY - petSize))
        moveController.moveTo(target, waveOnArrival: waveOnArrival)
    }

    /// Move to opposite side of tracked window
    func moveToOppositeSide() {
        guard isTrackingEnabled, !isHiding else { return }
        releasePinIfNeeded()
        let opposite: PlacementSide = lastPlacementSide == .right ? .left : .right
        lastPlacementSide = opposite
        if let frame = lastTrackedWindowFrame {
            setPlacementLock(side: opposite, frame: frame)
        }
        noteActivity()
        updateTargetPosition(forceSide: opposite)
    }

    // MARK: - Lifecycle

    /// Loads one persisted log file through the hardened store, mapping its
    /// outcome onto the visible corrupt status. Corruption is reported as a
    /// Published status flag ONLY — never as a conversation entry.
    /// Restores all four persisted log files through the hardened outcome API,
    /// surfacing any corruption / partial-drop as durable recovery warnings.
    /// `start()` calls this; a ForTesting wrapper exercises the same path (the
    /// full `start()` isn't unit-testable — it opens a WS connection and arms
    /// timers).
    /// Uniform outcome->state rule for every warnings-store persist (F2/K).
    /// `.committed` publishes the set and marks persistence healthy;
    /// `.committedBackupDegraded` publishes (the primary IS durable) but flags
    /// degraded redundancy; `.failed` does not publish and flags degraded.
    /// Returns whether the primary is durable.
    @discardableResult
    private func commitRecoveryWarnings(_ set: [PetLogRecoveryWarning]) -> Bool {
        switch PetLogStore.saveRecoveryWarnings(set) {
        case .committed:
            logRecoveryWarnings = set
            recoveryWarningPersistenceDegraded = false
            return true
        case .committedBackupDegraded:
            logRecoveryWarnings = set
            recoveryWarningPersistenceDegraded = true
            return true
        case .failed:
            recoveryWarningPersistenceDegraded = true
            return false
        }
    }

    #if DEBUG
    // Instance-only: a diagnostic model must never overwrite the live Pet stores.
    var persistenceDisabledForFixture = false
    #endif

    /// Persists a main store, surfacing a promote failure as a durable
    /// `backupDegraded` warning rather than swallowing it. Returns whether the
    /// primary is durable (the append landed).
    @discardableResult
    private func persistStore(_ entries: [NotificationEntry], file: String) -> Bool {
        #if DEBUG
        guard !persistenceDisabledForFixture else { return true }
        #endif
        switch PetLogStore.saveOutcome(entries, file: file) {
        case .committed:
            return true
        case .committedBackupDegraded:
            upsertRecoveryWarning(file: file, kind: "backupDegraded", droppedCount: 0, quarantine: nil)
            commitRecoveryWarnings(logRecoveryWarnings)
            return true
        case .failed:
            return false
        }
    }

    private func restorePersistedLogs() {
        // Carry forward warnings persisted from a prior launch (durable until
        // the user acknowledges), then layer on anything this load detects.
        let loaded = PetLogStore.loadRecoveryWarnings()
        logRecoveryWarnings = loaded.warnings
        recoveryWarningPersistenceDegraded = loaded.degraded
        // Track which files' perms converged cleanly this launch, so a repaired
        // insecurePermissions status can be DERIVED-cleared under commit
        // discipline (I) — the warnings store itself included.
        restoreConvergedPermissions = loaded.permissionsInsecure ? [] : [PetLogStore.recoveryWarningsFile]
        if loaded.permissionsInsecure {
            // The warnings store's own perms couldn't be tightened. Surface it as
            // a typed status this launch; it re-derives every launch (perms are
            // re-checked) until actually repaired, so it never silently vanishes.
            upsertRecoveryWarning(file: PetLogStore.recoveryWarningsFile,
                                  kind: "insecurePermissions", droppedCount: 0, quarantine: nil)
        }
        if loaded.degraded {
            // Both copies of the warning store were unreadable. A clean empty
            // would let the very next launch (which reads the rewritten valid
            // store) erase the evidence — so commit a durable synthetic marker
            // that survives restart until the user acknowledges it.
            upsertRecoveryWarning(file: PetLogStore.recoveryWarningsFile,
                                  kind: "warningStoreCorrupt", droppedCount: 0, quarantine: nil)
        }
        notificationHistory = restorePersistedLog(file: "notifications.json")
        summonResults = restorePersistedLog(file: "summon.json")
        logReplies = restorePersistedLog(file: "log.json")
        localResults = restorePersistedLog(file: "local.json")
        // Derived clear (I) with commit discipline: build a candidate that drops
        // stale insecurePermissions for every file whose perms converged cleanly
        // this launch. Applied only via commitRecoveryWarnings, so the clear is
        // published/durable ONLY on a successful persist; a failed clear leaves
        // the warning visible and flags degraded.
        var candidate = logRecoveryWarnings
        candidate.removeAll { $0.kind == "insecurePermissions" && restoreConvergedPermissions.contains($0.file) }
        // Derived reconcile of writeBlocked (L): an ACTIVE block is exactly a
        // current poison incident. A stale writeBlocked on a now-healthy file
        // (e.g. a resolve whose warning-clear commit failed, or the store fixed
        // out-of-band) is cleared under commit discipline so it can't become an
        // unresolvable dead-end.
        candidate.removeAll { $0.kind == "writeBlocked" && !PetLogStore.isPoisoned($0.file) }
        commitRecoveryWarnings(candidate)
    }

    /// Files whose permission convergence succeeded during the current restore —
    /// used to derive-clear their stale insecurePermissions warnings.
    private var restoreConvergedPermissions: Set<String> = []

    /// Test seam: run the real restore path without the rest of `start()`.
    func restorePersistedLogsForTesting() { restorePersistedLogs() }

    /// Clears ALL durable recovery warnings once the user has seen them —
    /// treated as a commit: the in-memory/published state is only cleared after
    /// the empty set is persisted. On failure the warnings are kept visible and
    /// the durability-degraded flag is raised, so acknowledgement can't silently
    /// drop state ahead of disk.
    func acknowledgeLogRecoveryWarnings() {
        // Only kind == "writeBlocked" is an ACTIVE block that ack must not clear
        // (H) — every other kind, even on a poisoned file, is informational and
        // acknowledgeable. Only resolveLogStoreCorruption() recovers a block.
        let remaining = logRecoveryWarnings.filter { $0.kind == "writeBlocked" }
        commitRecoveryWarnings(remaining)
    }

    /// Explicit recover/start-fresh for a write-blocked (poisoned) store — the
    /// action a UI "Resolve" control (Wave C) drives, kept separate from
    /// acknowledgement (D99). Requires the corrupt original to be preserved in a
    /// quarantine copy; on success the store is writable again and its warnings
    /// clear. Returns whether recovery succeeded.
    @discardableResult
    func resolveLogStoreCorruption(file: String) -> Bool {
        let outcome = PetLogStore.resolveLogStoreCorruption(file: file)
        guard outcome != .failed else { return false }
        // The store is recovered; surface a stale fresh-store backup as its own
        // durable warning (L point 4) rather than collapsing it into the Bool.
        if outcome == .committedBackupDegraded {
            upsertRecoveryWarning(file: file, kind: "backupDegraded", droppedCount: 0, quarantine: nil)
        }
        // Resolve clears ONLY the writeBlocked warning for this file (H); other
        // kinds coexist. TRANSACTIONAL (L): the clear is only durable on a
        // successful warnings-store commit — if it fails, return false and flag
        // degraded so the caller knows the visible warning didn't clear. The
        // stale writeBlocked is then reconciled on the next restore (the store is
        // healthy, so it derive-clears) — no ack/resolve dead-end.
        let remaining = logRecoveryWarnings.filter { !($0.file == file && $0.kind == "writeBlocked") }
        return commitRecoveryWarnings(remaining)
    }

    /// Acknowledges a SINGLE issue independently (identity = file + kind), so
    /// e.g. a resolved permission problem can be dismissed without dropping a
    /// still-open partial-drop warning on the same file. Same commit discipline.
    /// Refuses (returns false) ONLY for kind == "writeBlocked" — the active
    /// write-block D99 protects; only resolveLogStoreCorruption clears it. Every
    /// other kind (even on the same poisoned file) is independently ackable.
    @discardableResult
    func acknowledgeLogRecoveryWarning(file: String, kind: String) -> Bool {
        if kind == "writeBlocked" { return false }
        let remaining = logRecoveryWarnings.filter { !($0.file == file && $0.kind == kind) }
        return commitRecoveryWarnings(remaining)
    }

    /// Warning identity is (file, kind): distinct failure kinds for the same
    /// file are independent issues that coexist — a permission problem and a
    /// partial drop on the same file must BOTH stay visible, neither erasing
    /// the other. Only a re-detection of the SAME kind refreshes in place.
    private func upsertRecoveryWarning(file: String, kind: String, droppedCount: Int, quarantine: String?) {
        logRecoveryWarnings.removeAll { $0.file == file && $0.kind == kind }
        logRecoveryWarnings.append(PetLogRecoveryWarning(
            file: file, kind: kind, droppedCount: droppedCount,
            quarantine: quarantine, detectedAt: Date()))
    }

    private func restorePersistedLog(file: String) -> [NotificationEntry] {
        // Converge existing perms to owner-only BEFORE reading, so the dir is
        // 0700 when a corrupt load writes a quarantine copy and older 0644/0755
        // files are tightened even on a load-only startup. Never touches bytes;
        // a chmod failure surfaces as a durable security warning.
        if PetLogStore.convergePermissionsOnLoad(file: file) {
            restoreConvergedPermissions.insert(file)  // derive-clear candidate (I)
        } else {
            upsertRecoveryWarning(file: file, kind: "insecurePermissions", droppedCount: 0, quarantine: nil)
        }
        let outcome = PetLogStore.loadOutcome(file: file)
        // The single expression of an ACTIVE write-block is a writeBlocked
        // warning (H): raise it for any poisoned file, carrying the current
        // incident's quarantine reference. Only resolve clears it — informational
        // kinds (corrupt/partialDrop/insecurePermissions) coexist and are
        // independently acknowledgeable.
        if let incident = PetLogStore.poisonIncident(file) {
            upsertRecoveryWarning(file: file, kind: "writeBlocked", droppedCount: 0, quarantine: incident.quarantineName)
        }
        switch outcome {
        case .missing:
            return []
        case let .success(entries, dropped, quarantine):
            // A partial drop is silent loss in miniature — surface it durably.
            if dropped > 0 {
                upsertRecoveryWarning(file: file, kind: "partialDrop", droppedCount: dropped, quarantine: quarantine)
            }
            return entries
        case let .corrupt(entries, _, quarantine):
            // A poisoned corrupt is already represented by the writeBlocked
            // warning above; only a RECOVERED corrupt (from backup, not poisoned)
            // needs a separate informational "corrupt" note.
            if !PetLogStore.isPoisoned(file) {
                upsertRecoveryWarning(file: file, kind: "corrupt", droppedCount: 0, quarantine: quarantine)
            }
            return entries
        }
    }

    func start() {
        guard !didCleanup else { return }
        // Restore persisted logs. Each goes through the hardened outcome API so
        // an unreadable file surfaces as a durable recovery warning (and holds
        // its writes fail-closed) instead of silently loading as [] and letting
        // the next append overwrite the real history (2026-08 data-loss path).
        restorePersistedLogs()

        characterManager.scan()
        _ = try? OpenClawDeviceIdentity.loadOrCreate()
        connect()
        startMinutesNetworkMonitor()
        startIdleTimer()
        startReconnectTimer()
        startWindowTracking()
        startClipboardWatcher()
        startScreenshotWatcher()
        startHideCheck()

        // Listen for bubble_notify from bridge
        notificationObserver = NotificationCenter.default.addObserver(forName: .petBubbleNotify, object: nil, queue: .main) { [weak self] notif in
            guard let self, !self.didCleanup else { return }
            guard let text = notif.userInfo?["text"] as? String else {
                NSLog("[Pet] bubble_notify: missing text")
                return
            }
            NSLog("[Pet] bubble_notify received (%d chars)", text.count)
            let source = notif.userInfo?["source"] as? String ?? "bridge"
            let msg = OpenClawChatMessage(role: .assistant, text: text)
            self.messages.append(msg)
            self.addNotificationEntry(text: text, source: source)
            self.showNotification(msg)
        }
    }

    /// True only when a connect attempt has sat in `.connecting` past `limit`
    /// without resolving to `.connected`/`.disconnected`/`.error` — the
    /// Gateway-side termination this guards against never surfaces as a
    /// receive() failure, so `connectionState` alone never leaves
    /// `.connecting` on its own (measured 18- and 78-minute holes,
    /// 2026-09-22; a real calendar reminder was lost in one). Pure and
    /// deterministically testable: no wall-clock read inside.
    static func shouldForceReconnect(
        isConnecting: Bool,
        connectingSince: Date?,
        now: Date,
        limit: TimeInterval = 90
    ) -> Bool {
        guard isConnecting, let connectingSince else { return false }
        return now.timeIntervalSince(connectingSince) > limit
    }

    /// Retry connection every 15s if not connected (handles Gateway-after-ClawGate startup
    /// and recovers from stuck .error states after transient failures like /ready timeout).
    private func startReconnectTimer() {
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            switch self.connectionState {
            case .connected:
                return
            case .connecting:
                if Self.shouldForceReconnect(
                    isConnecting: true,
                    connectingSince: self.connectingSince,
                    now: Date()
                ) {
                    self.disconnect()
                    self.connect()
                }
                return
            case .disconnected, .error:
                self.connect()
            }
        }
    }

    func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true
        minutesNetworkMonitor?.cancel()
        minutesNetworkMonitor = nil
        minutesPreparationTickets.values.forEach { $0.cancel() }
        minutesDrainTicket?.cancel()
        minutesPreparationTickets.removeAll()
        preparingMinutesIDs.removeAll()
        minutesPilotTask?.cancel()
        minutesPilotTask = nil
        minutesFinalTask?.cancel()
        minutesFinalTask = nil
        minutesFinalOwner = nil
        teardownMinutesConnection()
        meetingSourcesTimer?.invalidate()
        meetingSourcesTimer = nil
        // cleanup() runs only from the app's teardown on quit/terminate, so the
        // socket gets the blocking close — see `disconnectBlocking`.
        disconnectBlocking()
        moveController.stop()
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        idleTimer?.invalidate()
        idleTimer = nil
        cycleWorkItem?.cancel()
        cycleWorkItem = nil
        windowTrackingTimer?.invalidate()
        windowTrackingTimer = nil
        hideCheckTimer?.invalidate()
        hideCheckTimer = nil
        clawWaveTimer?.invalidate()
        clawWaveTimer = nil
        zzzTimer?.invalidate()
        zzzTimer = nil
        whisperDismissTask?.cancel()
        whisperDismissTask = nil
        notificationDismissTask?.cancel()
        notificationDismissTask = nil
        speakTimeoutTask?.cancel()
        speakTimeoutTask = nil
        deltaIdleTask?.cancel()
        deltaIdleTask = nil
        streamingMessageId = nil
        streamingRunId = nil
        isStreaming = false
        streamingText = ""
        whisperText = nil
        notificationMessage = nil
        pendingClipboardOffer = nil
        pendingScreenshotOffer = nil
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
            self.notificationObserver = nil
        }
        ClipboardWatcher.shared.onOffer = nil
        ClipboardWatcher.shared.stop()
        ScreenshotWatcher.shared.onScreenshot = nil
        ScreenshotWatcher.shared.stop()
        releaseSharedSummonIfPresent()
        sharedSummonOwner = nil
        draftPlacementOwnerToken = nil
        pendingSummonSource = nil
        pendingSummonRunId = nil
        summonWatchdogToken = nil
        pendingLogRequest = nil
        pendingSceneNamingIDs = []
        pendingTabRequests = []
        sessionKey = nil
    }

    // MARK: - Hide Behind Window

    func noteActivity(unhideIfNeeded: Bool = true) {
        lastActivityTime = Date()
        if unhideIfNeeded && isHiding {
            unhide()
        }
    }

    private func startHideCheck() {
        hideCheckTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.hideAfterMinutes > 0, !self.isHiding else { return }
            let elapsed = Date().timeIntervalSince(self.lastActivityTime)
            if elapsed >= self.hideAfterMinutes * 60 {
                self.enterHiding()
            }
        }
    }

    /// Which side the pet is hiding on (for sprite selection)
    private(set) var hidingSide: PlacementSide = .right

    private func enterHiding() {
        guard !isPinned, !isHiding, characterManager.selectedName == "chi-claw" else { return }
        isHiding = true
        setHiddenSide(lastPlacementSide)

        // Instant: lock expression, stop cycle, switch sprite
        cycleWorkItem?.cancel()
        moveController.stop()
        stateMachine.isExpressionLocked = true
        stateMachine.hideAnimationSuffix = hidingSide == .left ? "-left" : ""
        stateMachine.expression = .hideClaw

        // Micro-loop: occasional peek while hiding
        startHideMicroLoop()
        scheduleNextZzz(initial: true)
        NSLog("[PetHide] Entered hiding (side=%@)", hidingSide == .left ? "left" : "right")
    }

    /// Schedule the next sleep whisper attempt while Chi is hiding.
    /// Fires only if still in `.hideClaw` (not peeking), with 25% `zzz…`, 15% `mm…`, 8-15s cadence, and 30s shared cooldown.
    private func scheduleNextZzz(initial: Bool) {
        zzzTimer?.invalidate()
        let delay: Double = initial ? Double.random(in: 8...12) : Double.random(in: 8...15)
        zzzTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.isHiding, !self.isPinned else { return }
            // Face visible (peek variants) — never whisper sleep whispers with face showing
            guard self.stateMachine.expression == .hideClaw else {
                self.scheduleNextZzz(initial: false)
                return
            }
            // Cooldown: at least 30s since the last sleep whisper
            if let last = self.lastZzzAt, Date().timeIntervalSince(last) < 30 {
                self.scheduleNextZzz(initial: false)
                return
            }
            let roll = Double.random(in: 0..<1)
            if roll < 0.25 {
                self.showWhisper("zzz…")
                self.lastZzzAt = Date()
            } else if roll < 0.40 {
                self.showWhisper("mm…")
                self.lastZzzAt = Date()
            }
            self.scheduleNextZzz(initial: false)
        }
    }

    private func startHideMicroLoop() {
        clawWaveTimer?.invalidate()
        clawWaveTimer = Timer.scheduledTimer(withTimeInterval: Double.random(in: 6...12), repeats: true) { [weak self] _ in
            guard let self, self.isHiding else { return }
            if self.stateMachine.expression == .hideClaw {
                if self.whisperText == "zzz…" || self.whisperText == "mm…" {
                    self.dismissWhisper()
                }
                let peeks: [PetExpression] = [.hidePeek, .hidePeek2, .hidePeek3]
                let peek = peeks.randomElement() ?? .hidePeek
                self.stateMachine.expression = peek
                self.updateTargetPosition()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self, self.isHiding else { return }
                    self.stateMachine.expression = .hideClaw
                    self.updateTargetPosition()
                }
            }
        }
    }

    func unhide() {
        guard isHiding else { return }
        isHiding = false
        clawWaveTimer?.invalidate()
        clawWaveTimer = nil
        zzzTimer?.invalidate()
        zzzTimer = nil
        lastActivityTime = Date()
        stateMachine.isExpressionLocked = false
        // Keep hideAnimationSuffix for emerge animation (cleared after emerge finishes)
        updateTargetPositionImmediate()
        stateMachine.expression = .hideEmerge
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.stateMachine.hideAnimationSuffix = ""
            self.stateMachine.expression = .idle
            self.runCycle()
        }
        NSLog("[PetHide] Unhidden")
    }

    // MARK: - Screen Context Capture (on-demand AX)

    func captureScreenContext() -> ScreenContext {
        guard let app = lastTrackedApp else {
            return ScreenContext(
                appName: "Unknown", bundleId: "", windowTitle: "", visibleText: "",
                isTerminal: false, paneCwd: "", windowIdentifier: nil, windowFrame: nil
            )
        }
        let appName = app.localizedName ?? "Unknown"
        let bundleId = app.bundleIdentifier ?? ""

        let terminalBundles: Set<String> = [
            "com.mitchellh.ghostty", "com.apple.Terminal",
            "com.googlecode.iterm2", "net.kovidgoyal.kitty",
        ]
        let isTerminal = terminalBundles.contains(bundleId)
        let isBrowser = DraftPlacer.browserBundles.contains(bundleId)

        var windowTitle = ""
        var windowIdentifier: String?
        var windowFrame: CGRect? = lastTrackedWindowFrame
        var visibleText = ""

        if let targetWin = lastTrackedWindow {
            windowTitle = AXQuery.copyStringAttribute(targetWin, attribute: kAXTitleAttribute as String) ?? ""
            windowIdentifier = AXQuery.copyStringAttribute(targetWin, attribute: "AXIdentifier")
            windowFrame = AXQuery.copyFrameAttribute(targetWin) ?? lastTrackedWindowFrame

            // Browser AX trees are deeper — increase search depth for Gmail etc.
            let maxDepth = isBrowser ? 7 : 3
            let maxNodes = isBrowser ? 1000 : 100
            let nodes = AXQuery.descendants(of: targetWin, maxDepth: maxDepth, maxNodes: maxNodes)
            let textRoles: Set<String> = isBrowser
                ? ["AXStaticText", "AXTextField", "AXTextArea", "AXCell",
                   "AXHeading", "AXLink", "AXListItem"]
                : ["AXStaticText", "AXTextField", "AXTextArea", "AXCell"]
            var parts: [String] = []
            var seen = Set<String>()
            for node in nodes {
                guard let role = node.role, textRoles.contains(role) else { continue }
                let text = node.value ?? node.title ?? node.description ?? ""
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
                seen.insert(trimmed)
                parts.append(trimmed)
            }
            visibleText = parts.joined(separator: "\n")
            if visibleText.count > 2000 {
                visibleText = String(visibleText.prefix(2000))
            }
        }

        // OCR is bounded by the accepted CG frame; never fall back to an arbitrary first window.
        if visibleText.count < 50, let frame = lastTrackedWindowFrame {
            let windowID = Self.findWindowIDByFrame(pid: app.processIdentifier, targetFrame: frame)
            if let windowID {
                let ocrText = VisionOCR.extractText(
                    from: frame, windowID: windowID,
                    config: .init(confidenceAccept: 0.35, candidateCount: 3)
                )
                if let ocr = ocrText, ocr.count > visibleText.count {
                    visibleText = String(ocr.prefix(2000))
                    NSLog("[Pet] captureScreenContext: OCR fallback used (%d chars)", visibleText.count)
                }
            }
        }

        // For terminal apps, try to get tmux pane content (richer than AX)
        var paneContent = ""
        var paneCwd = ""
        if isTerminal {
            if let info = captureTmuxPaneInfo() {
                paneContent = info.content
                paneCwd = info.cwd
                // Tmux pane content is usually better than AX for terminals
                if !paneContent.isEmpty { visibleText = paneContent }
            }
        }

        return ScreenContext(
            appName: appName, bundleId: bundleId,
            windowTitle: windowTitle, visibleText: visibleText,
            isTerminal: isTerminal, paneCwd: paneCwd,
            windowIdentifier: windowIdentifier, windowFrame: windowFrame
        )
    }

    /// Find CGWindowID matching a specific AX window frame (for multi-window apps like LINE).
    /// Returns nil if no matching window found.
    private static func findWindowIDByFrame(pid: pid_t, targetFrame: CGRect?) -> CGWindowID? {
        guard let target = targetFrame else { return nil }
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let w = bounds["Width"], let h = bounds["Height"] else { continue }
            // Match by frame position (within tolerance for coordinate system differences)
            if abs(x - target.origin.x) < 5 && abs(y - target.origin.y) < 5
                && abs(w - target.width) < 5 && abs(h - target.height) < 5 {
                return number
            }
        }
        return nil
    }

    /// Capture active tmux pane content and cwd
    private func captureTmuxPaneInfo() -> (content: String, cwd: String)? {
        // Get active pane's content via capture-pane
        let captureProc = Process()
        captureProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        captureProc.arguments = ["tmux", "capture-pane", "-p", "-S", "-50"]
        let capturePipe = Pipe()
        captureProc.standardOutput = capturePipe
        captureProc.standardError = Pipe()
        try? captureProc.run()
        captureProc.waitUntilExit()
        guard captureProc.terminationStatus == 0 else { return nil }
        var content = String(data: capturePipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if content.count > 2000 { content = String(content.suffix(2000)) }

        // Get active pane's cwd
        let cwdProc = Process()
        cwdProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        cwdProc.arguments = ["tmux", "display-message", "-p", "#{pane_current_path}"]
        let cwdPipe = Pipe()
        cwdProc.standardOutput = cwdPipe
        cwdProc.standardError = Pipe()
        try? cwdProc.run()
        cwdProc.waitUntilExit()
        let cwd = String(data: cwdPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return (content: content, cwd: cwd)
    }

    // MARK: - Summon (right-click actions)

    func summonOmakase() {
        guard sessionKey != nil else {
            showWhisper("Not connected")
            return
        }
        let ctx = captureScreenContext()
        NSLog("[Pet] Omakase context: app=%@, title=%@, textLen=%d", ctx.appName, ctx.windowTitle, ctx.visibleText.count)
        guard !ctx.visibleText.isEmpty || !ctx.windowTitle.isEmpty else {
            showWhisper("Nothing to read on screen")
            return
        }
        let cwdLine = ctx.paneCwd.isEmpty ? "" : "\nWorking directory: \(ctx.paneCwd)"
        let prompt = """
        [Summon:Omakase]
        [Context]
        App: \(ctx.appName)
        Window: \(ctx.windowTitle)\(cwdLine)
        Screen text:
        \(ctx.visibleText)

        Based on what I'm looking at, give me the most useful response.
        If it's an error, explain the cause and fix.
        If it's a message/email, summarize and draft a reply.
        If it's code, point out issues or suggest improvements.
        If it's an article, summarize the key points.
        Keep it concise.
        If it's a message or email and you draft a reply, wrap ONLY the reply text in <draft_reply>...</draft_reply> tags.
        Do NOT use this tag for summaries, explanations, or code suggestions.
        """

        // Capture target app context for post-response draft placement.
        let omakaseContext: OmakaseContext?
        if let app = lastTrackedApp {
            let isMessaging: Bool = {
                if Self.messagingBundles.contains(ctx.bundleId) { return true }
                if DraftPlacer.browserBundles.contains(ctx.bundleId) {
                    let title = ctx.windowTitle.lowercased()
                    return title.contains("gmail") || title.contains("outlook.live")
                        || title.contains("outlook.office") || title.contains("yahoo mail")
                        || title.contains("slack") || title.contains("messenger.com")
                        || title.contains("web.whatsapp") || title.contains("discord")
                }
                return false
            }()
            omakaseContext = OmakaseContext(
                bundleId: ctx.bundleId,
                appName: ctx.appName,
                pid: app.processIdentifier,
                isMessagingApp: isMessaging,
                target: ctx.windowFrame.map { frame in
                    AXAppWindow.WindowIdentity(
                        pid: app.processIdentifier,
                        bundleIdentifier: ctx.bundleId,
                        windowIdentifier: ctx.windowIdentifier,
                        frame: frame,
                        title: ctx.windowTitle
                    )
                }
            )
        } else {
            omakaseContext = nil
        }

        sendSummon(prompt, source: "omakase", omakaseContext: omakaseContext)
    }

    func summonAsk(instruction: String) {
        guard sessionKey != nil else {
            showWhisper("Not connected")
            return
        }
        let ctx = captureScreenContext()
        NSLog("[Pet] Ask context: app=%@, title=%@, textLen=%d", ctx.appName, ctx.windowTitle, ctx.visibleText.count)
        guard !ctx.visibleText.isEmpty || !ctx.windowTitle.isEmpty else {
            showWhisper("Nothing to read on screen")
            return
        }
        let cwdLine = ctx.paneCwd.isEmpty ? "" : "\nWorking directory: \(ctx.paneCwd)"
        let prompt = """
        [Summon:Ask]
        [Context]
        App: \(ctx.appName)
        Window: \(ctx.windowTitle)\(cwdLine)
        Screen text:
        \(ctx.visibleText)

        User instruction: \(instruction)
        """
        sendSummon(prompt, source: "ask")
    }

    func summonDraftPR() {
        guard sessionKey != nil else {
            showWhisper("Not connected")
            return
        }

        // Claim before starting the blocking worker. A late worker completion
        // must not overwrite a newer summon owner.
        guard let ownerToken = acquireSharedSummon(source: "draft_pr", omakaseContext: nil) else { return }

        // Get tmux pane cwd via tty mapping
        BlockingWork.queue.async { [weak self] in
            guard let self else { return }
            let cwd = self.detectTmuxPaneCwd()
            guard let cwd, !cwd.isEmpty else {
                DispatchQueue.main.async {
                    guard self.isCurrentSharedSummon(ownerToken) else { return }
                    self.releaseSharedSummonIfCurrent(ownerToken)
                    self.showWhisper("No git repo found")
                }
                return
            }

            // Check if git repo
            let gitCheck = Process()
            gitCheck.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            gitCheck.arguments = ["-C", cwd, "rev-parse", "--is-inside-work-tree"]
            gitCheck.standardOutput = Pipe()
            gitCheck.standardError = Pipe()
            try? gitCheck.run()
            gitCheck.waitUntilExit()
            guard gitCheck.terminationStatus == 0 else {
                DispatchQueue.main.async {
                    guard self.isCurrentSharedSummon(ownerToken) else { return }
                    self.releaseSharedSummonIfCurrent(ownerToken)
                    self.showWhisper("Not a git repo")
                }
                return
            }

            // Get git diff
            let diffProc = Process()
            diffProc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            diffProc.arguments = ["-C", cwd, "diff", "--stat", "--unified=3"]
            let diffPipe = Pipe()
            diffProc.standardOutput = diffPipe
            diffProc.standardError = Pipe()
            try? diffProc.run()
            diffProc.waitUntilExit()
            let diffData = diffPipe.fileHandleForReading.readDataToEndOfFile()
            var diffText = String(data: diffData, encoding: .utf8) ?? ""
            if diffText.count > 4000 { diffText = String(diffText.prefix(4000)) }

            guard !diffText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DispatchQueue.main.async {
                    guard self.isCurrentSharedSummon(ownerToken) else { return }
                    self.releaseSharedSummonIfCurrent(ownerToken)
                    self.showWhisper("No changes to diff")
                }
                return
            }

            let prompt = """
            [Summon:DraftPR]
            Here's the git diff for this project. Write a PR description.

            \(diffText)

            Format:
            ## Summary
            - bullet points

            ## Changes
            - file-by-file summary
            """

            DispatchQueue.main.async {
                guard self.isCurrentSharedSummon(ownerToken) else { return }
                self.sendSummon(prompt, source: "draft_pr", ownerToken: ownerToken)
            }
        }
    }

    /// Handle streaming message completion — route to summon or regular chat
    private func finishStreamingMessage(messageId: String?, runId: String? = nil) {
        // If this was a summon response, route to summon results — but only
        // if it's actually OUR run. A stale run's late completion (e.g. a
        // superseded/duplicate chat.send) must not resolve a different,
        // still-in-flight summon.
        if let source = pendingSummonSource {
            guard summonEventMatchesCurrentOwner(runId: runId) else { return }
            let owner = sharedSummonOwner
            if let owner {
                releaseSharedSummon(owner)
            } else {
                summonWatchdogToken = nil
                pendingSummonSource = nil
                pendingSummonRunId = nil
            }
            let text = streamingText.isEmpty ? "(empty response)" : streamingText
            streamingText = ""
            // Remove from messages if it leaked there
            if let messageId, let idx = messages.firstIndex(where: { $0.id == messageId }) {
                messages.remove(at: idx)
            }
            addSummonResult(
                text: text,
                source: source,
                parseAsStructured: source == "log",
                owner: owner)
            return
        }

        guard let messageId else { return }
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            messages[idx].isStreaming = false
        }
    }

    var pendingSummonSource: String?
    /// The Gateway `runId` (from chat.send's ACK payload) for the in-flight
    /// summon, once resolved. nil until the ACK returns, or if this summon
    /// was started via a path that doesn't track it (kept nil = "any run
    /// accepted", preserving prior best-effort routing for those callers).
    var pendingSummonRunId: String?

    /// Per-request state for the in-flight "log" summon, carried from
    /// `sendLogInstruction` through to the reply so the parser can validate the
    /// model's segment claims against exactly what was sent, and the persisted
    /// `logMetadata` can record the client's own completeness signal. Tracks
    /// 1:1 with whether a Log summon is actually in flight — set when the
    /// summon starts, cleared everywhere the summon terminates.
    private struct PendingLogRequest {
        let requestId: String
        let segmentIds: [String]
        let completeBeforeAnchor: Bool
        let dispatch: PetLogDispatchAck?
        // Correlation metadata (D7) captured from the originating envelope, so
        // the persisted reply/user entries record the exact request behind them.
        let actionId: String
        let anchor: Date
        let selectedDay: Date?
        let segmentCount: Int
        let scopeOverride: [String]?
        let selectionMode: String
        let coverageStart: Date?
        let coverageEnd: Date?
        // D153: the REQUEST-side truncation bit. The parser branches on THIS
        // (not the model's self-reported response) so a model can't fake the
        // relaxed truncated-answer path. Default false covers non-Log/test paths.
        var retrievalTruncatedBeforeCoverage: Bool = false

        /// The correlation metadata to stamp onto a persisted log entry.
        func entryMetadata(contextDecision: PetLogContextDecision? = nil,
                           completeBeforeAnchor: Bool? = nil,
                           dispatch: PetLogDispatchMetadata? = nil) -> PetLogEntryMetadata {
            PetLogEntryMetadata(
                contextDecision: contextDecision,
                completeBeforeAnchor: completeBeforeAnchor,
                dispatch: dispatch,
                requestId: requestId,
                actionId: actionId,
                anchor: anchor,
                selectedDay: selectedDay,
                segmentCount: segmentCount,
                scopeOverride: scopeOverride,
                selectionMode: selectionMode,
                coverageStart: coverageStart,
                coverageEnd: coverageEnd,
                policyVersion: PetLogPromptBuilder.policyVersion,
                sourceFingerprint: PetLogSourceFingerprint.make(
                    policyVersion: PetLogPromptBuilder.policyVersion, segmentIds: segmentIds),
                retrievalTruncatedBeforeCoverage: retrievalTruncatedBeforeCoverage
            )
        }
    }
    private var pendingLogRequest: PendingLogRequest?

    private enum PetLogAdmissionEvent {
        case actionReceived(requestId: String, actionId: String, segmentCount: Int)
        case busyRefused(requestId: String)
        case disconnectedRefused(requestId: String)
        case envelopeAccepted(requestId: String)
        case dispatchAttempted(requestId: String)
        case persistenceFailure(file: String, requestId: String?)
        /// D16/D20 fail-closed: the history could not be dispatched intact (sanity
        /// cap or over budget) — refused before any side-effect. `reason` records
        /// the specific cause (sanityCap / automaticScopeOverBudget /
        /// explicitScopeOverBudget) for forensics.
        case historyIncompleteRefused(requestId: String, reason: String)
    }

    /// Emits admission-lifecycle events through the same os.Logger as
    /// `envelopeSent` (D139) — so `log show` can retroactively query the whole
    /// Pet Log lifecycle by requestId, which NSLog never allowed. Body-free:
    /// only bounded request/action/count/file metadata; never the instruction,
    /// STT, or any error body.
    private func recordPetLogAdmissionEvent(_ event: PetLogAdmissionEvent) {
        let log = Self.petLogTelemetry
        // D139: the request lifecycle events (received/accepted/attempted/sent)
        // are logged at .notice, not .info — .info is not retained in the unified
        // log by default, so a live incident could not be reconstructed after the
        // fact (2026-08-09: a 180s timeout left zero retrievable local records).
        // .notice persists and stays body-free (ids/counts only).
        switch event {
        case let .actionReceived(requestId, actionId, segmentCount):
            log.notice("actionReceived request=\(requestId, privacy: .public) action=\(actionId, privacy: .public) segments=\(segmentCount, privacy: .public)")
        case let .busyRefused(requestId):
            log.notice("actionBusyRefused request=\(requestId, privacy: .public)")
        case let .disconnectedRefused(requestId):
            log.notice("actionDisconnectedRefused request=\(requestId, privacy: .public)")
        case let .envelopeAccepted(requestId):
            log.notice("envelopeAccepted request=\(requestId, privacy: .public)")
        case let .dispatchAttempted(requestId):
            log.notice("dispatchAttempted request=\(requestId, privacy: .public)")
        case let .persistenceFailure(file, requestId):
            log.error("persistenceFailure file=\(file, privacy: .public) request=\(requestId ?? "unknown", privacy: .public)")
        case let .historyIncompleteRefused(requestId, reason):
            log.notice("historyIncompleteRefused request=\(requestId, privacy: .public) reason=\(reason, privacy: .public)")
        }
    }

    var isSummonBusy: Bool { pendingSummonSource != nil }

    #if DEBUG
    /// Test seam: inject a session key so the connected-path Log summon logic
    /// runs without a live Gateway handshake (`sessionKey` is otherwise private).
    func setSessionKeyForTesting(_ key: String?) { sessionKey = key }
    func setConnectionStateForTesting(_ state: ConnectionState) { connectionState = state }
    func setMeetingStoreForTesting(_ store: MeetingStore) {
        meetingStoreOverrideForTesting = store
        minutesSessionsRootForTesting = store.root.appendingPathComponent("sessions")
    }
    var pendingMinutesMeetingIDForTesting: String? { pendingMinutesMeetingID }
    var minutesActivityPhaseStartedAtForTesting: (dispatch: Date?, generation: Date?) {
        (minutesActivityStartedAt, minutesGenerationStartedAt)
    }
    var minutesAttemptsForTesting: [String: Int] { minutesAttempts }
    func setMinutesAttemptsForTesting(_ attempts: Int, id: String) { minutesAttempts[id] = attempts }
    func setMinutesNetworkAvailableForTesting(_ available: Bool) { updateMinutesNetworkAvailability(available) }
    var minutesRecoveryDidFinishForTesting: (() -> Void)?
    var missingMinutesScanDidFinishForTesting: (() -> Void)?
    var minutesPreparationDidFinishForTesting: (() -> Void)?
    var minutesPreparationDidBuildForTesting: (() -> Void)?
    var minutesDrainDidFinishForTesting: (() -> Void)?
    var minutesDrainDidBuildForTesting: (() -> Void)?
    var minutesDrainInFlightForTesting: Bool { minutesDrainInFlight }
    func drainMinutesForTesting() { drainPendingMinutes() }
    var minutesSessionsRootForTesting: URL?
    func afterMinutesPreparationForTesting(_ completion: @escaping () -> Void) {
        minutesPreparationQueue.async { DispatchQueue.main.async(execute: completion) }
    }
    func requestMissingMinutesForTesting() { requestMissingMinutes() }
    func completeMinutesReplyForTesting(_ text: String) {
        appendSummonEntry(text: text, source: Self.minutesSource)
    }
    func releaseCurrentSharedSummonForTesting() {
        releaseSharedSummonIfPresent()
    }
    /// Test seam: when true, `sendLogSummon` and the shared `sendSummon` both
    /// claim the summon slot but skip the real WS send, so their reply-timeout
    /// watchdogs ("send succeeded, reply never arrived") can be exercised
    /// deterministically without a live-or-failing socket racing the watchdog.
    var suppressLogSendForTesting = false
    private var sharedSummonDispatchCount = 0
    /// Test seam: force a small D16 request budget so the enforcer engages on a
    /// tiny envelope (production always uses `PetLogRequestBudget.maxRequestBytes`).
    var petLogRequestBudgetForTesting: Int?
    /// Test seam: drive the shared-path summon claim (`sendSummon`) with an
    /// arbitrary source, exercising the real slot-claim + watchdog-arming path
    /// (`sendSummon` is otherwise private). Pair with `suppressLogSendForTesting`
    /// and a session key to make the shared watchdog the sole release mechanism.
    func claimSharedSummonForTesting(source: String) {
        _ = startSharedSummonForTesting(source: source)
    }

    /// Test seam: start one network-free shared summon through the same
    /// admission path used by Ask, Omakase, and Draft PR.
    func startSharedSummonForTesting(source: String) -> UUID? {
        guard sharedSummonOwner == nil, pendingSummonSource == nil else { return nil }
        sendSummon("test prompt", source: source)
        guard var owner = sharedSummonOwner else { return nil }
        // This seam models an already-dispatched request for the legacy
        // watchdog tests. Production sends remain awaiting-ACK until the real
        // `sendMessageAwaitingRunId` result arrives.
        if suppressLogSendForTesting {
            owner.phase = .running
            sharedSummonOwner = owner
        }
        return owner.token
    }

    var sharedSummonDispatchCountForTesting: Int { sharedSummonDispatchCount }

    /// Test seam: the Gateway ACK for the in-flight summon arrived with `runId`.
    func acknowledgeSharedSummonForTesting(runId: String) {
        guard let token = sharedSummonOwner?.token else { return }
        acceptSharedSummonRun(runId: runId, token: token)
    }

    func acknowledgeSharedSummonForTesting(runId: String, token: UUID) {
        acceptSharedSummonRun(runId: runId, token: token)
    }

    func releaseSharedSummonForTesting(token: UUID) {
        releaseSharedSummonIfCurrent(token)
    }

    /// Test seam for a prepared Draft PR worker completing after its owner has
    /// potentially been replaced. It uses the production owner-token guard at
    /// the actual dispatch boundary.
    func completeDraftPRWorkerForTesting(token: UUID) {
        guard isCurrentSharedSummon(token) else { return }
        sendSummon("test draft prompt", source: "draft_pr", ownerToken: token)
    }

    /// Test seam for the Omakase placement handoff after the summon itself has
    /// finished. The real placement callback uses the same token guard.
    func beginOmakaseDraftPlacementForTesting(token: UUID) {
        guard let owner = sharedSummonOwner, owner.token == token else { return }
        draftPlacementOwnerToken = token
        releaseSharedSummon(owner)
    }

    func completeOmakaseDraftPlacementForTesting(token: UUID) {
        guard draftPlacementOwnerToken == token else { return }
        draftPlacementOwnerToken = nil
        handleDraftResult(.placed, fullText: "test draft", appName: "Test", source: "omakase")
    }
    /// Test seam for the actual pre-ACK state used by shared summon routing.
    func beginSharedSummonAwaitingAckForTesting(source: String) -> UUID? {
        acquireSharedSummon(source: source, omakaseContext: nil)
    }
    /// Test seam: read-only view of the scene-naming in-flight ids (private), so
    /// a test can assert a wedged naming request's ids were reclaimed on timeout.
    var pendingSceneNamingIDsForTesting: [String] { pendingSceneNamingIDs }
    /// Test seam: establish the pending log request that a structured "log"
    /// reply is validated against, without going through `sendLogInstruction`
    /// (which also arms the reply-timeout watchdog). Mirrors what a real
    /// in-flight Log summon leaves behind (`pendingLogRequest` is private).
    func setPendingLogRequestForTesting(segmentIds: [String], completeBeforeAnchor: Bool,
                                        dispatch: PetLogDispatchAck? = nil,
                                        actionId: String = "test-action",
                                        anchor: Date = Date(),
                                        selectedDay: Date? = nil,
                                        scopeOverride: [String]? = nil,
                                        selectionMode: String = "automatic",
                                        coverageStart: Date? = nil,
                                        coverageEnd: Date? = nil) {
        pendingLogRequest = PendingLogRequest(
            requestId: UUID().uuidString,
            segmentIds: segmentIds,
            completeBeforeAnchor: completeBeforeAnchor,
            dispatch: dispatch,
            actionId: actionId,
            anchor: anchor,
            selectedDay: selectedDay,
            segmentCount: segmentIds.count,
            scopeOverride: scopeOverride,
            selectionMode: selectionMode,
            coverageStart: coverageStart,
            coverageEnd: coverageEnd
        )
    }
    /// Test seam: the CURRENT shared-path watchdog token (private), so a test can
    /// drive `invokeSummonSendFailureForTesting` with a matching (current) token
    /// vs a stale one.
    var summonWatchdogTokenForTesting: UUID? { summonWatchdogToken }
    /// Test seam: drive the shared summon send-failure cleanup directly. The real
    /// catch body is otherwise unreachable without a live socket throw racing the
    /// test, so this exposes the same `handleSummonSendFailure` the catch calls —
    /// letting the token+source guard be exercised deterministically.
    func invokeSummonSendFailureForTesting(token: UUID, source: String, error: Error) {
        handleSummonSendFailure(token: token, source: source, error: error)
    }
    #endif
    private var pendingSceneNamingIDs: [String] = []
    private var logAwaitingReplyToken: UUID?
    /// Identity of the CURRENT shared-path summon's watchdog. Regenerated on
    /// every claim and invalidated (nil) at every normal termination, so a
    /// stale watchdog firing late can never release a newer summon's slot.
    private var summonWatchdogToken: UUID?

    private static let messagingBundles: Set<String> = [
        "jp.naver.line.mac",
        "com.apple.MobileSMS",
        "net.whatsapp.WhatsApp",
        "com.tinyspeck.slackmacgap",
        "com.microsoft.teams2",
        "ru.keepcoder.Telegram",
        "com.hnc.Discord",
    ]

    private func acquireSharedSummon(source: String, omakaseContext: OmakaseContext?) -> UUID? {
        guard sharedSummonOwner == nil, pendingSummonSource == nil else { return nil }
        // A new owner invalidates a late placement completion from the previous
        // owner without blocking the new request from being admitted.
        draftPlacementOwnerToken = nil
        let token = UUID()
        sharedSummonOwner = SharedSummonOwner(
            token: token,
            source: source,
            phase: .awaitingRunId,
            runId: nil,
            omakaseContext: omakaseContext)
        pendingSummonSource = source
        pendingSummonRunId = nil
        summonWatchdogToken = token
        return token
    }

    private func isCurrentSharedSummon(_ token: UUID) -> Bool {
        sharedSummonOwner?.token == token
    }

    private func releaseSharedSummonIfCurrent(_ token: UUID) {
        guard let owner = sharedSummonOwner, owner.token == token else { return }
        releaseSharedSummon(owner)
    }

    private func releaseSharedSummonIfPresent() {
        if let owner = sharedSummonOwner {
            releaseSharedSummon(owner)
        }
    }

    private func releaseSharedSummon(_ owner: SharedSummonOwner) {
        guard sharedSummonOwner?.token == owner.token else { return }
        sharedSummonOwner = nil
        summonWatchdogToken = nil
        pendingSummonSource = nil
        pendingSummonRunId = nil
        if owner.source == Self.minutesSource || owner.source == Self.minutesSummarySource {
            minutesActivityStartedAt = nil
            minutesGenerationStartedAt = nil
        }
        if owner.source == "log_scene_naming" {
            pendingSceneNamingIDs = []
        }
        // A slot release is the other queue-drain trigger besides reconnect.
        // The current minutes reply still owns pendingMinutesMeetingID until
        // its parser runs, so this is naturally a no-op for that reply.
        drainPendingMinutes()
    }

    private func summonEventMatchesCurrentOwner(runId: String?) -> Bool {
        if let owner = sharedSummonOwner {
            let expectedRunId = owner.runId ?? pendingSummonRunId
            guard let expectedRunId else {
                return owner.phase == .running && runId == nil
            }
            return runId == expectedRunId
        }
        // Log requests do not use SharedSummonOwner. Until the Gateway ACK
        // assigns their runId, no event can prove ownership and must be dropped.
        guard let expectedRunId = pendingSummonRunId else {
            return pendingSummonSource == nil
        }
        return runId == expectedRunId
    }

    private func sendSummon(
        _ prompt: String,
        source: String,
        omakaseContext: OmakaseContext? = nil,
        ownerToken: UUID? = nil
    ) {
        guard let sessionKey else {
            if let ownerToken { releaseSharedSummonIfCurrent(ownerToken) }
            return
        }

        let token: UUID
        if let ownerToken {
            guard isCurrentSharedSummon(ownerToken) else { return }
            token = ownerToken
        } else {
            guard let acquired = acquireSharedSummon(source: source, omakaseContext: omakaseContext) else {
                return
            }
            token = acquired
        }
        #if DEBUG
        sharedSummonDispatchCount += 1
        #endif
        showWhisper("Working on it...")

        // Arm a self-release watchdog: if the send succeeds but no terminal WS
        // event ever arrives (e.g. the reply was emitted during a connection-down
        // window and reconnect never replays missed events), this slot would
        // otherwise stay claimed forever and refuse every subsequent Log action.
        // The token+source double match below guarantees a stale watchdog can
        // never release a newer summon that reused the slot.
        // D139: emit the START of a shared summon with the same bounded owner
        // token as the timeout, so started/timeout correlate in log show. Body-
        // free: fixed source + owner prefix only (no prompt/STT).
        Self.petLogTelemetry.info("sharedSummonStarted source=\(source, privacy: .public) owner=\(token.uuidString.prefix(8), privacy: .public)")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replyTimeout(for: source)) { [weak self] in
            guard let self else { return }
            guard let owner = self.sharedSummonOwner,
                  owner.token == token, owner.source == source else { return }
            self.releaseSharedSummon(owner)
            if source == "log_scene_naming" {
                // Scene naming also gates on pendingSceneNamingIDs — a wedged
                // naming request must not block tomorrow's auto-naming. It is a
                // background nicety, so its failure gets telemetry only and never
                // surfaces into the Log conversation pane.
                self.pendingSceneNamingIDs = []
                Self.petLogTelemetry.notice("summonReplyTimeout source=\(source, privacy: .public) owner=\(token.uuidString.prefix(8), privacy: .public) slotReclaimed=1")
            } else {
                Self.petLogTelemetry.notice("summonReplyTimeout source=\(source, privacy: .public) owner=\(token.uuidString.prefix(8), privacy: .public) slotReclaimed=1")
                let timeout = "返事が \(Int(Self.replyTimeout(for: source))) 秒以内に返りませんでした"
                if source == Self.minutesSource, self.pendingMinutesMeetingID != nil {
                    self.failMinutesPart(reason: timeout)
                } else {
                    self.addSummonResult(text: "Error: no reply received within \(Int(Self.replyTimeout(for: source)))s",
                                         source: source, owner: owner)
                }
            }
        }

        #if DEBUG
        // Test seam: claim the slot + arm the watchdog but skip the real WS send,
        // so the reply-timeout watchdog ("send succeeded, reply never arrived")
        // can be exercised deterministically without a socket racing it.
        if suppressLogSendForTesting { return }
        #endif

        Task { [weak self] in
            guard let self else { return }
            do {
                let runId: String
                if source == Self.minutesSource || source == Self.minutesSummarySource {
                    runId = try await wsClient.sendMinutesAwaitingModelRunID(
                        prompt, sessionKey: Self.minutesSessionKey(for: sessionKey), idempotencyKey: token.uuidString)
                    Self.petLogTelemetry.info("minutesModelAck source=\(source, privacy: .public) owner=\(token.uuidString.prefix(8), privacy: .public) model=gpt-6.1-sol thinking=high")
                } else {
                    runId = try await wsClient.sendMessageAwaitingRunId(prompt, sessionKey: sessionKey)
                }
                await MainActor.run {
                    self.acceptSharedSummonRun(runId: runId, token: token)
                }
            } catch {
                await MainActor.run {
                    self.handleSummonSendFailure(token: token, source: source, error: error)
                }
            }
        }
    }

    /// Accept a run id only for the still-current summon owner. This is shared
    /// by the production ACK callback and the deterministic test seam so a
    /// stale ACK cannot move the generation clock.
    private func acceptSharedSummonRun(runId: String, token: UUID) {
        guard var owner = sharedSummonOwner, owner.token == token else { return }
        owner.runId = runId
        owner.phase = .running
        sharedSummonOwner = owner
        pendingSummonRunId = runId
        if owner.source == Self.minutesSource || owner.source == Self.minutesSummarySource {
            minutesGenerationStartedAt = Date()
        }
    }

    /// Clean up after a shared-path summon's async send throws. A late throw
    /// from a SUPERSEDED send — its slot already released by a disconnect and
    /// possibly re-claimed by a newer summon — must not touch the current
    /// summon's state. The token+source double match mirrors the watchdog's
    /// invariant: only when this send still owns the slot do we release it and
    /// surface the error.
    private func handleSummonSendFailure(token: UUID, source: String, error: Error) {
        guard let owner = sharedSummonOwner,
              owner.token == token, owner.source == source else { return }
        if source == Self.minutesSource, pendingMinutesMeetingID != nil {
            if error is MinutesExecutionTransportError, let id = pendingMinutesMeetingID {
                // A wrong/missing resolution is not a transient generation
                // failure. Keep all checkpoints; do not repeatedly ask an
                // unverified model to regenerate this part.
                releaseSharedSummon(owner)
                pendingMinutesMeetingID = nil
                finishMinutes(id: id, state: "failed", error: "指定モデル \(MinutesExecutionSendParams.model) / \(MinutesExecutionSendParams.thinking) での受付を確認できませんでした。完成済みのパートは保持しています。")
                drainPendingMinutes()
                return
            }
            let networkError = error as? URLError
            let recoverable = networkError.map { Self.isRecoverableMinutesNetworkError($0.code) } ?? false
            failMinutesPart(reason: "送信に失敗しました: \(error)", waitForConnection: recoverable)
        } else {
            releaseSharedSummon(owner)
            addSummonResult(text: "Error: \(error)", source: source, owner: owner)
        }
    }

    /// Log-specific summon send. Threads `requestId` through as the
    /// Gateway's `idempotencyKey` and captures the returned `runId` so
    /// `.message`/`.delta`/`finishStreamingMessage` can correlate against it
    /// — a stale/different run's late event can't resolve or corrupt this
    /// in-flight Log request. Other summon sources (omakase, scene naming,
    /// ask, draft_pr) keep using the plain `sendSummon` above, unchanged.
    private func sendLogSummon(_ prompt: String, requestId: String) {
        guard let sessionKey else { return }

        recordPetLogAdmissionEvent(.dispatchAttempted(requestId: requestId))
        pendingSummonSource = "log"
        pendingSummonRunId = nil
        showWhisper("Working on it...")

        #if DEBUG
        if suppressLogSendForTesting { return }
        #endif

        Task { [weak self] in
            guard let self else { return }
            do {
                let ack = try await wsClient.sendMessageAwaitingPetLogDispatchAck(
                    prompt, sessionKey: sessionKey, idempotencyKey: requestId)
                await MainActor.run {
                    // Only claim the runId if we're still the same in-flight
                    // summon — a fast completion (or a newer summon starting)
                    // could have already resolved/replaced this one.
                    guard self.pendingSummonSource == "log",
                          let pending = self.pendingLogRequest,
                          pending.requestId == requestId else { return }
                    self.pendingSummonRunId = ack.runId
                    self.pendingLogRequest = PendingLogRequest(
                        requestId: pending.requestId,
                        segmentIds: pending.segmentIds,
                        completeBeforeAnchor: pending.completeBeforeAnchor,
                        dispatch: ack,
                        actionId: pending.actionId,
                        anchor: pending.anchor,
                        selectedDay: pending.selectedDay,
                        segmentCount: pending.segmentCount,
                        scopeOverride: pending.scopeOverride,
                        selectionMode: pending.selectionMode,
                        coverageStart: pending.coverageStart,
                        coverageEnd: pending.coverageEnd
                    )
                }
            } catch {
                    await MainActor.run {
                        self.summonWatchdogToken = nil
                        self.pendingSummonSource = nil
                        self.pendingSummonRunId = nil
                        self.pendingLogRequest = nil
                        self.addSummonResult(text: "Error: Pet Log request could not be dispatched", source: "log")
                    }
                }
            }
        }

    /// Single entry point for every Log action (preset/custom slot/free
    /// text). `envelope` carries the full query-time raw history (not the
    /// display-capped transcript) plus anchor/scope metadata — see
    /// PetLogContext.swift and AmbientLogModel.buildQueryEnvelope.
    /// `selectedDay` is the Ambient-log day the query was scoped to — sourced
    /// from the caller rather than derived from the anchor (an empty past day's
    /// anchor lands on the next day's start), and persisted for forensics.
    @discardableResult
    func sendLogInstruction(envelope requestedEnvelope: PetLogQueryEnvelope, selectedDay: Date? = nil) -> Bool {
        recordPetLogAdmissionEvent(
            .actionReceived(
                requestId: requestedEnvelope.requestId,
                actionId: requestedEnvelope.actionId,
                segmentCount: requestedEnvelope.segments.count
            )
        )
        // D159/D163 fail-closed — source incompleteness wins over stale/empty
        // scope so corruption is never misreported as "no logs".
        guard !requestedEnvelope.sourceReadIncomplete else {
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(
                .historyIncompleteRefused(requestId: requestedEnvelope.requestId, reason: "sourceReadIncomplete"))
            logDispatchStatus = .sourceReadIncompleteRefused(requestId: requestedEnvelope.requestId)
            return false
        }
        // D156: an explicit selection that went stale was cleared (not silently
        // widened to the full day). Cancel THIS action with a distinct typed
        // status — the chip is already cleared, so the next click is automatic.
        // Checked before the generic empty-scope refusal so the remedy is clear.
        guard !requestedEnvelope.staleScopeCleared else {
            logThreadPaneOpen = true
            logDispatchStatus = .staleScopeRefused(requestId: requestedEnvelope.requestId)
            return false
        }
        // D3 fail-fast: an empty-scope envelope (e.g. a stale explicit scene
        // selection) has nothing to summarize — refuse before building/dispatch
        // as a TYPED status, never a conversation entry or a fake watchdog wait.
        guard !requestedEnvelope.segments.isEmpty else {
            logThreadPaneOpen = true
            logDispatchStatus = .emptyScopeRefused(requestId: requestedEnvelope.requestId)
            return false
        }
        // D153 client invariant — before any admission side-effect. Explicit
        // scope is always non-truncated (day-scoped exact-all); a truncated
        // explicit envelope is a client bug, so refuse it before dispatch rather
        // than sending a contradictory envelope. Automatic truncation does NOT
        // refuse here (A案): it dispatches with the wire flag set, and the model
        // decides answer-with-boundary vs typed insufficient.
        if requestedEnvelope.scopeOverride != nil && requestedEnvelope.retrievalTruncatedBeforeCoverage {
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(
                .historyIncompleteRefused(requestId: requestedEnvelope.requestId, reason: "explicitTruncatedInvariant"))
            logDispatchStatus = .historyIncompleteRefused(requestId: requestedEnvelope.requestId)
            return false
        }
        // D16 budget fail-closed — a pure envelope property, evaluated ahead of
        // busy/not-connected admission so an over-budget request refuses with a
        // TYPED status only (no log_user entry, no slot claim, no watchdog, no
        // "Error" marker) and the draft is preserved (D60) even while busy/offline.
        let requestBudget: Int
        #if DEBUG
        requestBudget = petLogRequestBudgetForTesting ?? PetLogRequestBudget.maxRequestBytes
        #else
        requestBudget = PetLogRequestBudget.maxRequestBytes
        #endif
        let envelope: PetLogQueryEnvelope
        switch PetLogRequestEnforcer.enforce(requestedEnvelope, budget: requestBudget) {
        case .fits(let e):
            envelope = e
        case .refused(let reason):
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(
                .historyIncompleteRefused(requestId: requestedEnvelope.requestId, reason: reason.rawValue))
            logDispatchStatus = .historyIncompleteRefused(requestId: requestedEnvelope.requestId)
            return false
        }
        // Scene naming is a background nicety triggered shortly after the Log
        // pane opens. A deliberate user Log action must take priority rather
        // than waiting for that background request's watchdog.
        if let owner = sharedSummonOwner, owner.source == "log_scene_naming" {
            Self.petLogTelemetry.notice(
                "sharedSummonPreempted source=log_scene_naming owner=\(owner.token.uuidString.prefix(8), privacy: .public) by=log")
            releaseSharedSummon(owner)
        }
        // Admission control follows the envelope-level fail-closed checks, before
        // any user-visible entry, save, or watchdog timer is created:
        //  - Busy: a previous Chi summon (scene naming or anything else) is
        //    still in flight. Starting a Log summon here would silently
        //    overwrite pendingSummonSource/RunId/pendingLogRequest out from
        //    under it, so refuse with a bounded, immediate marker instead.
        //  - Not connected: sendLogSummon silently no-ops without a sessionKey,
        //    which previously left a saved log_user entry and a fake
        //    180s watchdog wait before any error surfaced. Surface the error
        //    immediately instead.
        guard !isSummonBusy else {
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(.busyRefused(requestId: requestedEnvelope.requestId))
            appendLogErrorEntry("Error: busy — a previous Chi request is still in progress")
            return false
        }
        guard connectionState == .connected else {
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(.disconnectedRefused(requestId: requestedEnvelope.requestId))
            appendLogErrorEntry("Error: not connected")
            return false
        }
        guard sessionKey != nil else {
            logThreadPaneOpen = true
            recordPetLogAdmissionEvent(.disconnectedRefused(requestId: requestedEnvelope.requestId))
            appendLogErrorEntry("Error: not connected")
            return false
        }
        recordPetLogAdmissionEvent(.envelopeAccepted(requestId: requestedEnvelope.requestId))
        // D3: a newly accepted Log request supersedes any prior dispatch status
        // (e.g. a previous "ログ不足"). Owner-scoped clear — unrelated summon
        // successes never touch it.
        logDispatchStatus = nil

        let selectionMode = envelope.scopeOverride == nil ? "automatic" : "explicit"
        let sourceFingerprint = PetLogSourceFingerprint.make(
            policyVersion: PetLogPromptBuilder.policyVersion,
            segmentIds: envelope.segments.map(\.id))
        // Correlation metadata stamped onto both the request-side (`log_user`)
        // entry and, later, its answer — so the two pair up and the exact
        // envelope behind the answer is reconstructable after the fact. The
        // request side carries `completeBeforeAnchor` too: if the answer never
        // arrives (crash/timeout), the request entry is the sole evidence of
        // whether retrieval could vouch for the anchor cutoff.
        let correlation = PetLogEntryMetadata(
            completeBeforeAnchor: envelope.completeBeforeAnchor,
            requestId: envelope.requestId,
            actionId: envelope.actionId,
            anchor: envelope.anchorTimestamp,
            selectedDay: selectedDay,
            segmentCount: envelope.segments.count,
            scopeOverride: envelope.scopeOverride,
            selectionMode: selectionMode,
            coverageStart: envelope.coverageStart,
            coverageEnd: envelope.coverageEnd,
            policyVersion: PetLogPromptBuilder.policyVersion,
            sourceFingerprint: sourceFingerprint,
            retrievalTruncatedBeforeCoverage: envelope.retrievalTruncatedBeforeCoverage
        )
        let userEntry = NotificationEntry(
            id: UUID().uuidString, text: envelope.instruction,
            source: "log_user", timestamp: Date(),
            logMetadata: correlation
        )
        appendPersistentLogReplyEntry(userEntry)
        logThreadPaneOpen = true
        let token = UUID()
        logAwaitingReplyToken = token
        logAwaitingReply = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.logAwaitingReplyTimeoutSeconds) { [weak self] in
            guard let self, self.logAwaitingReplyToken == token, self.logAwaitingReply else { return }
            // No terminal WS event (message/messageComplete/idle-finalize) ever
            // arrived for this request — e.g. a sustained ping-timeout/reconnect
            // loop (OpenClawWSClient) can tear the connection down before the
            // server's response is received, with no replay-on-reconnect to
            // recover it (2026-07-15 incident: log_user prompt with no matching
            // reply in log.json). Release the summon slot and leave a visible
            // marker instead of leaving pendingSummonSource wedged forever with
            // no user-facing signal.
            self.logAwaitingReply = false
            self.logAwaitingReplyToken = nil
            if self.pendingSummonSource == "log" {
                self.summonWatchdogToken = nil
                self.pendingSummonSource = nil
                self.pendingSummonRunId = nil
                self.pendingLogRequest = nil
            }
            // D139: body-free .notice so the Log reply timeout is retroactively
            // reconstructable from the unified log (the shared summon path already
            // emits summonReplyTimeout; the Log path previously emitted nothing).
            Self.petLogTelemetry.notice(
                "logReplyTimeout request=\(envelope.requestId, privacy: .public) owner=\(token.uuidString.prefix(8), privacy: .public) deadlineSeconds=\(Int(Self.logAwaitingReplyTimeoutSeconds), privacy: .public) transportDown=\(self.connectionState != .connected, privacy: .public)")
            // D110-neutral: no answer was observed within the deadline. Do NOT
            // assert a transport cause unless there is actual evidence (the
            // connection is currently down); a slow-but-fine reply must not be
            // mislabeled as a connection problem.
            let transportDown = self.connectionState != .connected
            let connectionNote = transportDown ? "（接続が不安定な可能性があります）" : ""
            self.appendSummonEntry(
                text: "応答を確認できませんでした（requestId: \(envelope.requestId.prefix(8))）\(connectionNote)",
                source: "log")
        }
        guard let message = try? PetLogPromptBuilder.buildMessage(envelope: envelope) else {
            logAwaitingReply = false
            logAwaitingReplyToken = nil
            appendSummonEntry(text: "Error: failed to build log query", source: "log")
            return false
        }
        // Envelope telemetry: structured, queryable, and body-free (never the
        // instruction or any transcript text). os.Logger — NSLog is not
        // retroactively queryable via `log show`. D139: .notice (not .info) so it
        // is retained in the unified log for post-hoc incident reconstruction.
        Self.petLogTelemetry.notice(
            "envelopeSent request=\(envelope.requestId, privacy: .public) action=\(envelope.actionId, privacy: .public) bytes=\(message.utf8.count, privacy: .public) segments=\(envelope.segments.count, privacy: .public) selection=\(selectionMode, privacy: .public) policyVersion=\(PetLogPromptBuilder.policyVersion, privacy: .public) fingerprint=\(sourceFingerprint, privacy: .public)"
        )
        pendingLogRequest = PendingLogRequest(
            requestId: envelope.requestId,
            segmentIds: envelope.segments.map(\.id),
            completeBeforeAnchor: envelope.completeBeforeAnchor,
            dispatch: nil,
            actionId: envelope.actionId,
            anchor: envelope.anchorTimestamp,
            selectedDay: selectedDay,
            segmentCount: envelope.segments.count,
            scopeOverride: envelope.scopeOverride,
            selectionMode: selectionMode,
            coverageStart: envelope.coverageStart,
            coverageEnd: envelope.coverageEnd,
            retrievalTruncatedBeforeCoverage: envelope.retrievalTruncatedBeforeCoverage
        )
        // Shadow-score the day's transcript blocks for relevance to this
        // instruction, off the main thread — measurement only, runs after
        // every admission/budget guard has already accepted the envelope for
        // dispatch, and never affects `message` or the dispatch below.
        let shadowEnvelope = envelope
        DispatchQueue.global(qos: .utility).async {
            let blocks = JevLogRelevanceLayout.groupBlocks(segments: shadowEnvelope.segments)
            let record = JevLogRelevance().shadow(envelope: shadowEnvelope, blocks: blocks)
            JevLogRelevanceStore.append(record)
        }
        sendLogSummon(message, requestId: envelope.requestId)
        return true
    }

    /// Appends a bounded, immediate, persisted "log"-sourced error/status
    /// marker straight into the Log pane, bypassing the structured-parse and
    /// awaiting-reply machinery. Used for admission-control refusals (busy /
    /// not connected) that must be visible without ever creating a `log_user`
    /// entry or arming the reply watchdog.
    private func appendLogErrorEntry(_ text: String) {
        appendPersistentLogReplyEntry(
            NotificationEntry(id: UUID().uuidString, text: text, source: "log", timestamp: Date())
        )
    }

    private func appendPersistentLogReplyEntry(_ entry: NotificationEntry) {
        logReplies.append(entry)
        if logReplies.count > 100 {
            logReplies.removeFirst(logReplies.count - 100)
        }
        guard persistStore(logReplies, file: "log.json") else {
            appendLogPersistenceFailureMarker(requestId: entry.logMetadata?.requestId)
            return
        }
    }

    private func appendLogPersistenceFailureMarker(requestId: String?) {
        let marker = NotificationEntry(
            id: UUID().uuidString,
            text: "Error: failed to persist log entry to disk",
            source: "log",
            timestamp: Date()
        )
        logReplies.append(marker)
        if logReplies.count > 100 {
            logReplies.removeFirst(logReplies.count - 100)
        }
        recordPetLogAdmissionEvent(.persistenceFailure(file: "log.json", requestId: requestId))
    }

    func requestSceneNaming(scenes: [(id: String, timeLabel: String, excerpt: String)]) {
        guard !scenes.isEmpty else { return }
        guard !isSummonBusy else { return }
        guard pendingSceneNamingIDs.isEmpty else { return }
        pendingSceneNamingIDs = scenes.map { $0.id }
        var prompt = "今日の会話ログは以下のシーンに分かれている。私個人のカレンダーの予定だけを使って（他の人のカレンダーや共有カレンダーは参照しないで）、各シーンに短い名前を付けて。個人カレンダーに一致する予定が見つからないシーンは、その番号の行を出力しないで（予定なし/不明/該当なし等のプレースホルダーも出力しない）。出力は各行 \"番号: 名前\" のみ（説明文なし）。"
        for (index, scene) in scenes.enumerated() {
            let excerpt = String(scene.excerpt.prefix(200))
            prompt += "\n\(index + 1). [\(scene.timeLabel)] 抜粋: \(excerpt)"
        }
        sendSummon(prompt, source: "log_scene_naming")
    }

    static func parseSceneNaming(_ text: String) -> [Int: String] {
        var result: [Int: String] = [:]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let firstChar = line.first, firstChar.isNumber else { continue }
            var digits = ""
            var rest = Substring(line)
            for char in line {
                if char.isNumber {
                    digits.append(char)
                    rest = rest.dropFirst()
                } else {
                    break
                }
            }
            guard let number = Int(digits) else { continue }
            let separators: Set<Character> = [":", "：", ".", "、", ")", "）", " ", "\t", "-"]
            while let head = rest.first, separators.contains(head) {
                rest = rest.dropFirst()
            }
            let name = rest.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !isNegativeSceneNamingPlaceholder(name) else { continue }
            result[number] = name
        }
        return result
    }

    private static func isNegativeSceneNamingPlaceholder(_ name: String) -> Bool {
        let normalized = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
        let placeholders: Set<String> = [
            "なし", "無し", "予定なし", "予定無し", "該当なし", "該当無し",
            "該当予定なし", "該当予定無し", "予定該当なし", "予定該当無し",
            "カレンダー予定なし", "カレンダー予定無し", "個人予定なし", "個人予定無し",
            "不明", "未定", "n/a", "na", "none", "unknown", "-", "—", "–",
        ]
        return placeholders.contains(normalized)
    }

    func addSummonResult(text: String, source: String, parseAsStructured: Bool = false) {
        addSummonResult(text: text, source: source, parseAsStructured: parseAsStructured, owner: nil)
    }

    private func addSummonResult(
        text: String,
        source: String,
        parseAsStructured: Bool = false,
        owner: SharedSummonOwner?
    ) {
        // Draft reply detection: if messaging app + <draft_reply> tag → place in input field
        if source == "omakase",
           let ctx = owner?.omakaseContext,
           ctx.isMessagingApp,
           let draftText = TagExtractor.extractDraftReply(from: text) {
            draftPlacementOwnerToken = owner?.token
            BlockingWork.queue.async { [weak self] in
                let result = DraftPlacer.placeDraft(text: draftText, context: ctx)
                DispatchQueue.main.async {
                    guard let self,
                          let token = owner?.token,
                          self.draftPlacementOwnerToken == token else { return }
                    self.draftPlacementOwnerToken = nil
                    self.handleDraftResult(result, fullText: text, appName: ctx.appName, source: source)
                }
            }
            return
        }
        appendSummonEntry(text: text, source: source, parseAsStructured: parseAsStructured)
    }

    private func handleDraftResult(
        _ result: DraftPlacer.PlaceResult,
        fullText: String, appName: String, source: String
    ) {
        switch result {
        case .placed:
            showWhisper("Draft placed in \(appName)")
            appendSummonEntry(text: fullText, source: "omakase_draft")
        case .fallback, .appNotRunning:
            appendSummonEntry(text: fullText, source: source)
        }
    }

    // MARK: - Meeting minutes

    /// Supplies a meeting's transcript when minutes are about to be asked for.
    /// Set by the app, which owns the ambient controller.
    var meetingTranscriptProvider: ((MeetingRecord) -> [TranscriptSegment])?
    var archivedMeetingCreator: ((Date, Date, String?, MeetingCandidate?, MeetingRecord?, @escaping (Result<MeetingRecord, Error>) -> Void) -> Void)?
    @Published private(set) var transcribingMeetingIDs: Set<String> = []
    /// Bumped whenever a meeting record changes, so the Minutes tab reloads.
    @Published private(set) var meetingsRevision = 0
    @Published private(set) var meetingCandidates: [MeetingCandidate] = []
    @Published private(set) var meetingSourcesBusy = false
    @Published private(set) var meetingSourcesError: String?
    private var meetingSourcesTimer: Timer?
    private let missingMinutesQueue = DispatchQueue(label: "com.clawgate.minutes.candidates", qos: .utility)
    private var missingMinutesScanInFlight = false
    private var missingMinutesScanPending = false
    private let minutesPreparationQueue = DispatchQueue(label: "com.clawgate.minutes.preparation", qos: .userInitiated)
    private var minutesPublisherIdentityInFlight = false
    private var minutesNetworkMonitor: NWPathMonitor?
    private var minutesNetworkAvailable = true
    private var minutesPreparationTickets: [String: MeetingMinutesPreparation.Ticket] = [:]
    private var minutesDrainInFlight = false
    private var minutesDrainPending = false
    private var minutesDrainTicket: MeetingMinutesPreparation.Ticket?
    @Published private(set) var preparingMinutesIDs: Set<String> = []
    @Published private(set) var minutesPreparationErrors: [String: String] = [:]
    @Published var minutesRecallPickerRecord: MeetingRecord?

    func recallSelection(for record: MeetingRecord) async throws -> MeetingRecallSelectionStore.Snapshot {
        let store = minutesStore()
        return try await Task.detached {
            try MeetingRecallSelectionStore(store: store).load(meetingID: record.id)
        }.value
    }

    func saveRecallSelection(_ items: [MeetingRecallSelectionStore.Item], for record: MeetingRecord,
                             expectedFingerprint: String?) async throws {
        let store = minutesStore()
        _ = try await Task.detached {
            try MeetingRecallSelectionStore(store: store).save(items: items, record: record,
                expectedFingerprint: expectedFingerprint)
        }.value
        await MainActor.run { self.meetingsRevision += 1 }
    }

    func recallCandidates(kind: MeetingRecallReadBridge.Kind, start: Date, end: Date,
                          cursor: String?) async throws -> MeetingRecallReadBridge.Candidates {
        guard start < end else { throw MeetingRecallReadBridge.Failure.invalidResponse }
        let source = try await MeetingMinutesPublisher.shared.sourceUUID()
        let formatter = ISO8601DateFormatter()
        return try await wsClient.minutesRecallCandidates(.init(sourceUUID: source, kind: kind,
            start: formatter.string(from: start), end: formatter.string(from: end), cursor: cursor))
    }

    func resolveRecallOriginal(_ id: String) async throws -> MeetingRecallReadBridge.Resolution {
        let source = try await MeetingMinutesPublisher.shared.sourceUUID()
        return try await wsClient.minutesRecallResolve(.init(sourceUUID: source, originalEventId: id))
    }

    /// Called only after preparation discovers saved explicit selections. The
    /// ticket stays live across network reads, so cleanup/coalescing still apply.
    private func hydrateSelectedRecall(_ input: MeetingMinutesPreparation.Input,
                                       ticket: MeetingMinutesPreparation.Ticket) {
        let id = input.record.id
        minutesPreparationTickets[id] = ticket
        preparingMinutesIDs.insert(id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<MeetingMinutesPreparation.RecallInput, Error>
            do {
                let selection = try await self.recallSelection(for: input.record)
                try ticket.check()
                guard !selection.items.isEmpty, let fingerprint = selection.fingerprint else {
                    throw MeetingMinutesPreparation.Failure.changed
                }
                let source = try await MeetingMinutesPublisher.shared.sourceUUID()
                let socket = self.wsClient
                let recall = try await MeetingRecallReadBridge.readSelection(items: selection.items,
                    selectionFingerprint: fingerprint, sourceUUID: source,
                    resolve: { try ticket.check(); return try await socket.minutesRecallResolve($0) },
                    read: { try ticket.check(); return try await socket.minutesRecallRead($0) })
                try ticket.check()
                result = .success(recall)
            } catch { result = .failure(error) }
            guard !self.didCleanup, self.minutesPreparationTickets[id] === ticket else { return }
            self.minutesPreparationTickets[id] = nil
            self.preparingMinutesIDs.remove(id)
            self.meetingsRevision += 1
            guard input.store.load(id: id) == input.record else { return }
            switch result {
            case .success(let recall):
                self.prepareMinutes(for: input.record, preservingMaterials: input.preservingMaterials,
                    markUserRequested: ticket.requestedAt != nil, refreshPreparedInput: input.refreshPreparedInput,
                    regenerate: input.regenerate, forceFull: input.forceFull, recall: recall)
            case .failure(MeetingRecallReadBridge.Failure.selectionRequired):
                self.minutesPreparationErrors[id] = "使用するRecallの文字起こしを選んでください。旧議事録は保持しています。"
                self.minutesRecallPickerRecord = input.record
            case .failure:
                self.minutesPreparationErrors[id] = "選択したRecallを最後まで読み取れませんでした。接続・読取許可・選択した版を確認してください。旧議事録は保持しています。"
            }
        }
    }
    private var meetingMaterials: [String: MeetingGoogleMaterials.Snapshot] = [:]
    @Published private var refreshingMaterialIDs: Set<String> = []

    private func prepareMinutesPublisherIdentity() {
        guard !minutesPublisherIdentityInFlight,
              let deviceID = OpenClawDeviceIdentity.cachedPublicDeviceID else { return }
        minutesPublisherIdentityInFlight = true
        let store = minutesStore()
        // Explicit installation assembly quota, not a token budget or a limit
        // on accepted minutes. Capacity errors never discard authoritative data.
        let metadataBytes = 16 * 1024 * 1024
        missingMinutesQueue.async { [weak self] in
            do {
                _ = try MeetingMinutesPublisherIdentity.prepare(store: store,
                    existingDeviceID: deviceID, maxMetadataBytes: metadataBytes)
                NSLog("[MinutesPublication] private publisher candidate ready; registration unverified")
                Task { [weak self] in
                    guard let self else { return }
                    let admission = await MeetingMinutesPublicationAdmission.runIfAvailable(store: store, client: self.wsClient)
                    if admission == .confirmedDocumentRejection,
                       await self.wsClient.supportsMinutesPublication() {
                        let client = self.wsClient
                        await MeetingMinutesPublisher.shared.connect { try await client.publishMinutes($0) }
                    }
                }
            } catch {
                // Fixed, body-free diagnostic. Never log identity or key material.
                NSLog("[MinutesPublication] private publisher candidate unavailable")
            }
            DispatchQueue.main.async { self?.minutesPublisherIdentityInFlight = false }
        }
    }

    func startMeetingSources() {
        guard meetingSourcesTimer == nil else { return }
        meetingCandidates = MeetingWorkspace.cachedCandidates()
        for candidate in meetingCandidates {
            meetingMaterials[candidate.id] = MeetingGoogleMaterials.load(candidateID: candidate.id)
        }
        refreshMeetingSources()
        requestMissingMinutes()
        meetingSourcesTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.refreshMeetingSources()
            self?.requestMissingMinutes()
        }
    }

    /// The one request made 90s after a call ends is lost when the app
    /// restarts inside that window, which left three real meetings of
    /// 2026-09-30 without minutes. Meetings that ended a while ago with a
    /// usable transcript and no request yet are queued here; parked meetings
    /// and merged fragments are skipped by `requestMinutes` and the filter.
    func requestMissingMinutes() {
        guard !didCleanup else { return }
        missingMinutesScanPending = true
        guard !missingMinutesScanInFlight else { return }
        missingMinutesScanPending = false
        missingMinutesScanInFlight = true
        let store = minutesStore()
        let provider = meetingTranscriptProvider
        let cutoff = Date().addingTimeInterval(-600)
        missingMinutesQueue.async { [weak self] in
            let candidates = store.all().filter { record in
                guard record.minutesState == "none", record.mergedIntoMeetingID == nil,
                      record.source != "calendar", let end = record.endedAt,
                      Date(timeIntervalSince1970: end) < cutoff else { return false }
                return (provider?(record) ?? []).count >= 10
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.missingMinutesScanInFlight = false
                guard !self.didCleanup else { return }
                for record in candidates {
                    guard store.load(id: record.id) == record else { continue }
                    self.requestMinutes(for: record, markUserRequested: false)
                }
                #if DEBUG
                self.missingMinutesScanDidFinishForTesting?()
                #endif
                if self.missingMinutesScanPending { self.requestMissingMinutes() }
            }
        }
    }

    func googleMaterial(for candidate: MeetingCandidate) -> MeetingGoogleMaterials.Snapshot? {
        meetingMaterials[candidate.id]
    }

    func googleMaterial(for record: MeetingRecord) -> MeetingGoogleMaterials.Snapshot? {
        guard let id = record.materialCandidateID else { return nil }
        return meetingMaterials[id] ?? MeetingGoogleMaterials.load(candidateID: id)
    }

    func googleMaterialBusy(for record: MeetingRecord) -> Bool {
        record.materialCandidateID.map { refreshingMaterialIDs.contains($0) } ?? false
    }

    func refreshGoogleMaterial(for record: MeetingRecord) {
        guard let id = record.materialCandidateID,
              let candidate = (meetingCandidates + MeetingWorkspace.cachedCandidates()).first(where: { $0.id == id }),
              refreshingMaterialIDs.insert(id).inserted else { return }
        meetingsRevision += 1
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try MeetingGoogleMaterials.sync(candidate: candidate) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingMaterialIDs.remove(id)
                switch result {
                case .success(let material): self.meetingMaterials[id] = material
                case .failure: self.meetingSourcesError = "資料を再取得できませんでした。保存済みの資料は保持しています。"
                }
                self.meetingsRevision += 1
            }
        }
    }

    func supplementalMaterialsChanged(for record: MeetingRecord) -> Bool {
        let current = Self.selectedSupplementalMaterials(store: minutesStore(), id: record.id)
        let accepted = minutesStore().loadAcceptedMinutes(id: record.id)
        let previous = accepted?.supplementalInput ?? accepted?.supplementalMaterials ?? []
        return current != previous
    }

    func minutesInputsChanged(for record: MeetingRecord) -> Bool {
        guard let accepted = minutesStore().loadAcceptedMinutes(id: record.id) else { return false }
        return MeetingMinutesJob.fingerprint(minutesEnvelope(for: record)) != accepted.fingerprint
    }

    private static func selectedSupplementalMaterials(store: MeetingStore, id: String) -> [MeetingSupplementalMaterial] {
        MeetingSupplementalMaterials(store: store).load(meetingID: id)
            .filter { $0.included && $0.status != .failed && !$0.sections.isEmpty }
    }

    /// File-revision fences protect generation; this also refreshes list/detail
    /// input indicators and invalidates work prepared before the selection save.
    func minutesIntegrationSelectionDidChange() { meetingsRevision += 1 }

    func regenerateMinutesWithSupplementalMaterials(for record: MeetingRecord) {
        guard record.minutesState != "pending", pendingSummaryPass?.id != record.id else { return }
        regenerateMinutes(for: record)
    }

    /// Explicit selected-version publication; never share a newer file that
    /// replaced the accepted minutes while the owner was looking at this one.
    func shareMinutesKnowledge(for record: MeetingRecord, expectedRevision: String,
                               completion: @escaping (String?) -> Void) {
        let store = minutesStore()
        guard store.root.standardizedFileURL == MeetingStore().root.standardizedFileURL else {
            completion("この保存先は共有対象の登録先ではありません。")
            return
        }
        missingMinutesQueue.async {
            do {
                let selection = try MeetingMinutesKnowledgeSelection(store: store, record: record,
                    expectedRevision: expectedRevision)
                Task {
                    let staged = await MeetingMinutesPublisher.shared.accept(record: record,
                        acceptedData: selection.data, explicitlySelected: selection.historical)
                    DispatchQueue.main.async {
                        completion(staged ? nil : "保存待ちに登録できませんでした。元の議事録は保持しています。")
                    }
                }
            } catch MeetingMinutesKnowledgeSelection.SelectionError.changed {
                DispatchQueue.main.async { completion("議事録が更新されました。新しい版を確認してから選んでください。") }
            } catch {
                DispatchQueue.main.async { completion("議事録を読み取れませんでした。元の議事録は変更していません。") }
            }
        }
    }

    func refreshMeetingSources(force: Bool = false) {
        guard !meetingSourcesBusy else { return }
        meetingSourcesBusy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { () throws -> ([MeetingCandidate], [String: MeetingGoogleMaterials.Snapshot]) in
                let candidates = try MeetingCandidateSource.candidates()
                try MeetingWorkspace.saveCandidates(candidates)
                var material: [String: MeetingGoogleMaterials.Snapshot] = [:]
                for candidate in candidates {
                    let cached = MeetingGoogleMaterials.load(candidateID: candidate.id)
                    // Permission failures require an explicit reconnect/refresh,
                    // not another network request for every timer tick.
                    if let cached, MeetingGoogleMaterials.shouldReuseFailure(cached, force: force) {
                        material[candidate.id] = cached
                        continue
                    }
                    if !force, let cached, cached.updatedAt.timeIntervalSinceNow > -300 {
                        material[candidate.id] = cached
                        continue
                    }
                    material[candidate.id] = try MeetingGoogleMaterials.sync(candidate: candidate)
                    let snapshot = material[candidate.id]
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.didCleanup else { return }
                        self.meetingCandidates = candidates
                        self.meetingMaterials[candidate.id] = snapshot
                        self.meetingsRevision += 1
                    }
                }
                return (candidates, material)
            }
            DispatchQueue.main.async {
                guard let self, !self.didCleanup else { return }
                self.meetingSourcesBusy = false
                switch result {
                case .failure:
                    self.meetingSourcesError = "予定・資料を更新できませんでした。保存済みの情報を表示しています。"
                case .success(let (candidates, materials)):
                    self.meetingSourcesError = nil
                    self.meetingCandidates = candidates
                    self.meetingMaterials = materials
                    let store = self.minutesStore()
                    for candidate in candidates {
                        let existing = MeetingWorkspace.associatedRecord(candidate: candidate, records: store.all())
                        guard existing?.mergedIntoMeetingID == nil else { continue }
                        let source = materials[candidate.id]
                        guard existing != nil || !(source?.notes.isEmpty ?? true) || !(source?.segments.isEmpty ?? true) else { continue }
                        if existing == nil && MeetingWorkspace.holdsForReview(candidate: candidate) { continue }
                        let record = MeetingWorkspace.record(candidate: candidate, existing: existing)
                        store.save(record)
                        guard candidate.end < Date(), !self.supplementalMaterialsChanged(for: record), source?.status == .available,
                              !(source?.segments.isEmpty ?? true), record.minutesState != "pending" else { continue }
                        let envelope = self.minutesEnvelope(for: record)
                        let fingerprint = MeetingMinutesJob.fingerprint(envelope)
                        if store.loadAcceptedMinutes(id: record.id)?.fingerprint != fingerprint &&
                           record.minutesState != "failed" {
                            self.requestMinutes(for: record, markUserRequested: false)
                        }
                    }
                    self.meetingsRevision += 1
                }
            }
        }
    }

    private func minutesEnvelope(for record: MeetingRecord) -> MeetingMinutesEnvelope {
        let local = record.source == "calendar" ? (minutesStore().loadBackfill(id: record.id) ?? []) :
            (meetingTranscriptProvider?(record) ?? [])
        return Self.minutesEnvelope(for: record, store: minutesStore(), local: local, material: googleMaterial(for: record))
    }

    static func minutesEnvelope(for record: MeetingRecord, store: MeetingStore,
                                local: [TranscriptSegment], material: MeetingGoogleMaterials.Snapshot?,
                                recall: MeetingMinutesPreparation.RecallInput? = nil) -> MeetingMinutesEnvelope {
        do { return try minutesEnvelope(for: record, store: store, local: local, material: material, recall: recall, checkingCancellation: {}) }
        catch {
            var envelope = MeetingMinutesEnvelope.build(record: record, sourceSegments: [])
            envelope.unresolvedNotes = ["統合資料を確認できません。現在の議事録は保持しています"]
            return envelope
        }
    }

    static func minutesEnvelope(for record: MeetingRecord, store: MeetingStore,
                                local: [TranscriptSegment], material: MeetingGoogleMaterials.Snapshot?,
                                recall: MeetingMinutesPreparation.RecallInput? = nil,
                                checkingCancellation: () throws -> Void) throws -> MeetingMinutesEnvelope {
        if let selection = try MeetingMinutesIntegrationSelection.load(targetID: record.id, store: store) {
            try checkingCancellation()
            let imported = try selection.segments()
            let fused = try MeetingTranscriptFusion.fuse(sourceSegments: imported + (recall?.segments ?? []),
                checkingCancellation: checkingCancellation)
            var envelope = MeetingMinutesEnvelope.build(record: record, sourceSegments: fused.segments)
            envelope.unresolvedNotes = fused.unresolvedNotes
            envelope.coverageHints = ["選択した会議の保存版を統合。元音声の追加認識は行っていません"] + (recall?.coverageHints ?? [])
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            envelope.integrationSelectionFingerprint = MeetingMinutesPublication.digest(try encoder.encode(selection))
            envelope.recallSelectionFingerprint = recall?.selectionFingerprint
            let materials = Self.selectedSupplementalMaterials(store: store, id: record.id)
            envelope.supplementalMaterials = materials.isEmpty ? nil : materials
            return envelope
        }
        let external = try (material?.segments ?? []).map {
            try checkingCancellation()
            return MeetingTranscriptSourceSegment(id: "meet-" + $0.id, source: "meet", text: $0.text,
                speaker: $0.speakerName, capturedAt: $0.capturedAt,
                sourceURL: $0.sourceURL, sourceLocator: $0.locator)
        }
        let secondary = MeetingMinutesSecondaryEvidence.segments(material?.notes ?? [])
        let fused = try MeetingTranscriptFusion.fuse(local: local,
            external: external + (recall?.segments ?? []) + secondary,
            checkingCancellation: checkingCancellation)
        try checkingCancellation()
        var envelope = MeetingMinutesEnvelope.build(record: record, sourceSegments: fused.segments)
        envelope.unresolvedNotes = fused.unresolvedNotes
        let windows = MeetingConflictReview.windows(times: fused.conflictTimes, record: record)
        let key = MeetingConflictReview.fingerprint(record: record, windows: windows)
        if !windows.isEmpty, let review = MeetingConflictReview.load(record: record, fingerprint: key, store: store) {
            let extra = review.segments.enumerated().map { index, segment in
                MeetingMinutesSegment(sourceSegment: MeetingTranscriptSourceSegment(
                    id: "recheck-\(index + 1)", source: "audio-recheck", text: segment.text,
                    capturedAt: segment.capturedAt, sourceLocator: "保存音声の限定再認識"))
            }
            envelope = envelope.replacingSegments(envelope.segments + extra)
            if let error = review.error { envelope.unresolvedNotes = (envelope.unresolvedNotes ?? []) + [error] }
        }
        let coverage = recall?.coverageHints ?? []
        envelope.coverageHints = coverage.isEmpty ? nil : coverage
        envelope.recallSelectionFingerprint = recall?.selectionFingerprint
        let materials = Self.selectedSupplementalMaterials(store: store, id: record.id)
        envelope.supplementalMaterials = materials.isEmpty ? nil : materials
        return envelope
    }
    /// The meeting whose minutes are in flight, if any.
    private var conflictReviewInFlight = Set<String>()
    @Published private var minutesActivityStartedAt: Date?
    /// Set when the Gateway ACK transitions a minutes summon from dispatch to
    /// active generation. Kept separate so the UI does not carry send wait
    /// time into the model-generation phase.
    private var minutesGenerationStartedAt: Date?
    private var minutesPilotTask: Task<Void, Never>?
    private var minutesPilotLabels: [String: String] = [:]
    private var minutesExplicitRetryTickets: [String: [MeetingMinutesExecutor.RetryTicket]] = [:]
    private var pendingMinutesMeetingID: String?
    private var pendingMinutesJobFingerprint: String?
    /// Attempts per meeting, so a permanently busy slot gives up instead of
    /// retrying forever.
    private var minutesAttempts: [String: Int] = [:]
    /// A meeting waiting out a retry backoff or the pause between parts is
    /// skipped by the drain until this time.
    private var minutesNotBefore: [String: Date] = [:]
    /// Opens the minutes window (set by the menu bar app).
    var onOpenMinutesWindow: (() -> Void)?
    /// Pending completed-part jobs awaiting their final rewrite. This queue is
    /// reconstructed from durable pending jobs after restart; accepted minutes
    /// remain unchanged until the final response passes validation.
    private var summaryPassQueue: [String] = []
    private var summaryPassCorrectionRequests: Set<String> = []
    /// Whether the in-flight minutes run has streamed anything yet. A Gateway
    /// run failure is attributed to it only while it has not.
    private var minutesRunSawDelta = false
    /// No minutes request of any meeting goes out before this: the pause
    /// after a reply applies to the shared main session, not per meeting
    /// (2026-09-29: another meeting's part went out 5s after a reply).
    private var minutesSessionNotBefore = Date.distantPast
    private var pendingSummaryPass: (id: String, job: MeetingMinutesJob)?
    private var minutesFinalTask: Task<Void, Never>?
    private var minutesFinalOwner: UUID?
#if DEBUG
    var minutesFinalTransportForTesting: (send: MeetingMinutesOverviewExecutor.Send, read: MeetingMinutesOverviewExecutor.Read)?
    var minutesFinalDidFinishForTesting: (() -> Void)?
    private var meetingStoreOverrideForTesting: MeetingStore?
#endif

    static let minutesSource = "minutes"
    /// The one overview rewrite after a multi-part generation.
    static let minutesSummarySource = "minutes-summary"
    /// Minutes requests and replies are long; they get their own conversation so
    /// they neither appear in the chat nor collide with its turns.
    static func minutesSessionKey(for chatSessionKey: String) -> String {
        guard let colon = chatSessionKey.lastIndex(of: ":") else { return "agent:main:minutes" }
        return chatSessionKey[..<colon] + ":minutes"
    }
    static let minutesMaxAttempts = 3
    static let minutesRetrySeconds: TimeInterval = 120
    /// Backoff before re-sending a part that failed, by attempts already made.
    static let minutesRetryBackoff: [TimeInterval] = [30, 120, 300]
    /// Pause between one part's reply and sending the next. On 2026-09-29 the
    /// Gateway failed every second part that arrived ~6s after the first
    /// reply ("Current-turn transcript admission is no longer a visible
    /// message"), while the main session was still settling the first turn.
    static var minutesPartGapSeconds: TimeInterval = 20
    static let minutesServiceRecoverySeconds: TimeInterval = 300
    /// Minutes are a long read of a whole meeting; the shared 180s watchdog is
    /// sized for a one-line summon and would reclaim the slot mid-thought.
    static let minutesReplyTimeoutSeconds: TimeInterval = 600

    static func replyTimeout(for source: String) -> TimeInterval {
        source == minutesSource || source == minutesSummarySource ? minutesReplyTimeoutSeconds : summonReplyTimeoutSeconds
    }

    private func minutesStore() -> MeetingStore {
#if DEBUG
        if let meetingStoreOverrideForTesting { return meetingStoreOverrideForTesting }
#endif
        return MeetingStore()
    }

    func minutesIndexedProgress(for record: MeetingRecord, job: MeetingMinutesJob?) -> MeetingMinutesExecutionProgress? {
        guard let job else { return nil }
        return try? MeetingMinutesExecutionProgress.load(store: minutesStore(), id: record.id, job: job)
    }

    /// An indexed owner is never resumed through ordinary sequential chat.
    /// Unreadable records also retain ownership until explicitly recovered.
    private func hasIndexedMinutesOwner(id: String) -> Bool {
        let store = minutesStore()
        do {
            if let job = MeetingMinutesJob.load(store: store, id: id) {
                return try MeetingMinutesExecutionState.load(store: store, id: id, job: job) != nil
            }
            let directory = store.directory(for: id)
            guard FileManager.default.fileExists(atPath: directory.path) else { return false }
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).contains {
                $0.hasPrefix("minutes-execution-") && $0.hasSuffix(".json")
            }
        } catch { return true }
    }

    /// Why a meeting is parked outside ordinary sequential generation, or nil.
    /// Every automatic entry already skips such a meeting; this makes the hold
    /// visible instead of looking like a stalled "作成中".
    func minutesHoldReason(for record: MeetingRecord) -> String? {
        guard !activeMinutesOverviewIDs.contains(record.id) else { return nil }
        guard record.minutesState == "pending" || record.minutesState == "failed" else { return nil }
        guard hasIndexedMinutesOwner(id: record.id) || isMinutesPilotTarget(id: record.id) else { return nil }
        return minutesPilotLabels[record.id]
            ?? "専用の実行経路の対応待ちのため保留中です。この会議は再送しません。Chi 側の対応を確認してから再開します。"
    }

    private func isMinutesPilotTarget(id: String) -> Bool {
        let store = minutesStore()
        guard let pilot = MeetingMinutesPilot.load(),
              let job = MeetingMinutesJob.load(store: store, id: id) else { return false }
        return pilot.matches(store: store, id: id, job: job)
    }

    /// The private rollout selects one exact revision. Single-part admission
    /// precedes explicit bounded-meeting activation; ordinary owners stay separate.
    /// Retained execution uses the Gateway-advertised canonical main key and
    /// nonprojection, not the ordinary minutes chat suffix. Existing reservations
    /// retain their exact stored session/key for read-only recovery.
    private func startMinutesPilotIfNeeded() {
        guard minutesPilotTask == nil, minutesFinalTask == nil, !didCleanup,
              connectionState == .connected, let key = sessionKey,
              pendingMinutesMeetingID == nil, pendingSummaryPass == nil else { return }
        let store = minutesStore()
        guard let pilot = MeetingMinutesPilot.load(),
              let record = store.load(id: pilot.meetingID), record.minutesState == "pending",
              let job = MeetingMinutesJob.load(store: store, id: record.id),
              pilot.matches(store: store, id: record.id, job: job) else { return }
        minutesPilotLabels[record.id] = "専用実行経路の準備を確認中"
        let client = minutesWSClient
        minutesPilotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.minutesPilotTask = nil; self.meetingsRevision += 1 }
            do { try await self.connectMinutesIfNeeded() }
            catch {
                self.minutesPilotLabels[record.id] = "専用実行経路の準備待ち（未送信）"
                return
            }
            do {
                let executor = try MeetingMinutesExecutor(job: job, store: store, id: record.id,
                    sessionKey: key, send: { try await client.sendMinutesExecution($0) },
                    read: { try await client.minutesExecutionResult($0) })
                var handledExplicitRetry = false
                while !Task.isCancelled {
                    guard self.connectionState == .connected,
                          await client.supportsDedicatedMinutesExecution() else {
                        self.minutesPilotLabels[record.id] = "接続の回復待ち（保存済み実行の結果を確認します）"
                        return
                    }
                    // Do not let a changed revision or withdrawn checkpoint
                    // admit work from a task captured before that change.
                    guard self.isMinutesPilotTarget(id: record.id),
                          let current = MeetingMinutesJob.load(store: store, id: record.id),
                          try MeetingMinutesExecutionState.fileURL(store: store, id: record.id, job: current) ==
                              MeetingMinutesExecutionState.fileURL(store: store, id: record.id, job: job) else { return }
                    // Consume observed failure tickets only after current
                    // revision/readiness checks, never on a reconnect alone.
                    if !handledExplicitRetry {
                        handledExplicitRetry = true
                        if pilot.mode == .boundedMeeting,
                           let tickets = self.minutesExplicitRetryTickets.removeValue(forKey: record.id) {
                            for ticket in tickets { _ = try await executor.retryConfirmedFailure(ticket: ticket) }
                        }
                    }
                    let progress = try await executor.step(
                        maxConcurrentParts: pilot.mode == .singlePart ? 1 : 2,
                        maximumStartedParts: pilot.mode == .singlePart ? 1 : nil)
                    self.meetingsRevision += 1
                    if !progress.admissionRejectedIndices.isEmpty && progress.live == 0 {
                        self.finishMinutes(id: record.id, state: "failed",
                            error: MeetingMinutesExecutionProgress.admissionRejectedMessage)
                        return
                    }
                    if progress.failed > 0 && progress.live == 0 {
                        self.finishMinutes(id: record.id, state: "failed", error: "専用実行が停止しました。再開では再試行可能と確認できたパートだけを扱い、完成分は保持します")
                        return
                    }
                    if !progress.retainedUnavailableIndices.isEmpty {
                        self.minutesPilotLabels[record.id] = "保存済み結果を取得できません。期限切れ・未確認の実行は再送しません"
                        return
                    }
                    if pilot.mode == .boundedMeeting && progress.completed == progress.total {
                        let prepared = try await executor.completedResult(record: record)
                        if !MeetingMinutesSummaryPass.needed(for: prepared.completedJob) {
                            _ = try await executor.finalize(record: record)
                            self.finishMinutes(id: record.id, state: "ready", error: nil)
                            return
                        }
                        let overview = try MeetingMinutesOverviewExecutor(frozenJob: job,
                            completedJob: prepared.completedJob, record: record, store: store,
                            id: record.id, sessionKey: key,
                            send: { try await client.sendMinutesExecution($0) },
                            read: { try await client.minutesExecutionResult($0) })
                        while !Task.isCancelled {
                            guard self.connectionState == .connected,
                                  await client.supportsDedicatedMinutesExecution() else { return }
                            self.minutesPilotLabels[record.id] = "会議全体の論点・決定・担当を専用経路で統合中"
                            self.meetingsRevision += 1
                            switch try await overview.step() {
                            case .completed:
                                self.finishMinutes(id: record.id, state: "ready", error: nil)
                                return
                            case .failed:
                                self.finishMinutes(id: record.id, state: "failed", error: "全体の統合を採用できませんでした。旧議事録と完成済みパートは保持しています")
                                return
                            case .unavailable:
                                self.minutesPilotLabels[record.id] = "全体統合の復旧待ち（結果が出ていないと確認できれば自動で出し直します）"
                                return
                            case .recovering:
                                self.minutesPilotLabels[record.id] = "全体統合の受付を確認中（結果が出ていないと確認できれば自動で出し直します）"
                            case .pending: break
                            }
                            try await Task.sleep(nanoseconds: 5_000_000_000)
                        }
                        return
                    }
                    if progress.live == 0 && progress.admissionLimitReached {
                        self.minutesPilotLabels[record.id] = "専用実行の1パート確認済み（次段階の受入待ち）"
                        return
                    }
                    self.minutesPilotLabels[record.id] = progress.unresolvedIndices.isEmpty
                        ? "専用実行の結果待ち（\(progress.live)パート）"
                        : "保存済み実行の復旧確認待ち（再送しません）"
                    // No resend: subsequent steps only read the reserved key.
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                }
            } catch is CancellationError {
                // Durable owners survive teardown; no ordinary-chat fallback.
            } catch MeetingMinutesExecutionFinalizer.FinalizationError.noMinutes {
                self.finishMinutes(id: record.id, state: "failed", error: "根拠となる発言が足りませんでした。旧議事録は保持しています")
            } catch {
                self.minutesPilotLabels[record.id] = "実行記録を確認できません。安全のため再送していません"
            }
        }
    }

    /// The actual scheduler phase, not an estimate based on a pending record.
    func minutesActivity(for record: MeetingRecord, now: Date = Date()) -> (label: String, elapsedSeconds: Int?)? {
        if preparingMinutesIDs.contains(record.id) { return ("議事録の入力を準備中", nil) }
        guard record.minutesState == "pending" || pendingSummaryPass?.id == record.id else { return nil }
        if let label = minutesPilotLabels[record.id] { return (label, nil) }
        if record.minutesState == "pending", let job = MeetingMinutesJob.load(store: minutesStore(), id: record.id) {
            do {
                if let progress = try MeetingMinutesExecutionProgress.load(store: minutesStore(), id: record.id, job: job) {
                    return (connectionState == .connected ? progress.phaseLabel : "接続の回復待ち（保存済み実行の結果を確認します）", nil)
                }
            } catch { return ("実行記録を確認できません。安全のため再送していません", nil) }
        }
        return minutesLiveActivity(for: record, now: now)
    }

    private func minutesLiveActivity(for record: MeetingRecord, now: Date) -> (label: String, elapsedSeconds: Int?)? {
        if preparingMinutesIDs.contains(record.id) { return ("議事録の入力を準備中", nil) }
        guard record.minutesState == "pending" || pendingSummaryPass?.id == record.id else { return nil }
        if let label = minutesPilotLabels[record.id] { return (label, nil) }
        if !minutesNetworkAvailable || connectionState != .connected { return ("接続の回復待ち（完成済みパートは保持しています）", nil) }
        if pendingSummaryPass?.id == record.id {
            let awaitingRunId = sharedSummonOwner?.phase == .awaitingRunId
            let startedAt = (awaitingRunId ? minutesActivityStartedAt :
                (minutesGenerationStartedAt ?? minutesActivityStartedAt))
            let elapsed = startedAt.map {
                max(0, Int(now.timeIntervalSince($0)))
            }
            return (awaitingRunId ? "全体統合の生成依頼を送信中" : "会議全体を段階統合中", elapsed)
        }
        guard record.minutesState == "pending" else { return nil }
        if pendingMinutesMeetingID == record.id {
            let awaitingRunId = sharedSummonOwner?.phase == .awaitingRunId
            let startedAt = (awaitingRunId ? minutesActivityStartedAt :
                (minutesGenerationStartedAt ?? minutesActivityStartedAt))
            let elapsed = startedAt.map { max(0, Int(now.timeIntervalSince($0))) }
            let label = awaitingRunId ? "生成依頼を送信中" : "AIがこのパートの議事録を生成中"
            return (label, elapsed)
        }
        if conflictReviewInFlight.contains(record.id) { return ("食い違う区間の音声を再認識中", nil) }
        if let until = minutesNotBefore[record.id], until > now {
            let seconds = max(1, Int(ceil(until.timeIntervalSince(now))))
            return (record.minutesError?.contains("再試行") == true ? "再試行まであと\(seconds)秒" : "次のパート開始まであと\(seconds)秒", nil)
        }
        if pendingMinutesMeetingID != nil || pendingSummaryPass != nil { return ("別の議事録処理の完了待ち", nil) }
        if isSummonBusy { return ("他の依頼の完了待ち", nil) }
        if minutesSessionNotBefore > now {
            return ("次のパート開始まであと\(max(1, Int(ceil(minutesSessionNotBefore.timeIntervalSince(now)))))秒", nil)
        }
        return ("生成の開始準備中（順番待ち）", nil)
    }

    func minutesWorkspaceContext(for record: MeetingRecord) -> MeetingWorkspaceContext {
        MeetingWorkspaceContext(record: record, store: minutesStore(),
            material: record.materialCandidateID.flatMap { meetingMaterials[$0] },
            pilotLabel: minutesPilotLabels[record.id], connected: connectionState == .connected,
            activity: minutesLiveActivity(for: record, now: Date()), sourceRevision: meetingsRevision,
            overviewActive: activeMinutesOverviewIDs.contains(record.id))
    }

    private var activeMinutesOverviewIDs: Set<String> {
        guard minutesFinalTask != nil, let id = pendingSummaryPass?.id else { return [] }
        return [id]
    }

    func minutesWorkspaceSidebarContext() -> (store: MeetingStore, labels: [String: String], activeOverviewIDs: Set<String>) {
        (minutesStore(), minutesPilotLabels, activeMinutesOverviewIDs)
    }

    /// Ask for minutes of one meeting. Waits its turn rather than preempting:
    /// a Log question the owner just asked matters more than a background write.
    func requestMinutes(for record: MeetingRecord, preservingMaterials: Bool = false,
                        markUserRequested: Bool = true, refreshPreparedInput: Bool = false,
                        recall: MeetingMinutesPreparation.RecallInput? = nil) {
        prepareMinutes(for: record, preservingMaterials: preservingMaterials,
            markUserRequested: markUserRequested, refreshPreparedInput: refreshPreparedInput, recall: recall)
    }

    private func prepareMinutes(for record: MeetingRecord, preservingMaterials: Bool = false,
                                markUserRequested: Bool = true, refreshPreparedInput: Bool = false,
                                regenerate: Bool = false, forceFull: Bool = false,
                                recall: MeetingMinutesPreparation.RecallInput? = nil) {
        guard !didCleanup, pendingMinutesMeetingID != record.id else { return }
        if let existing = minutesPreparationTickets[record.id] {
            guard markUserRequested, existing.requestedAt == nil else { return }
            existing.cancel()
        }
        let ticket = MeetingMinutesPreparation.Ticket(requestedAt: markUserRequested ? Date() : nil)
        minutesPreparationTickets[record.id] = ticket
        preparingMinutesIDs.insert(record.id)
        minutesPreparationErrors[record.id] = nil
        meetingsRevision += 1
        #if DEBUG
        let sessionsRoot = minutesSessionsRootForTesting ?? AmbientStorage.sessionsRoot
        #else
        let sessionsRoot = AmbientStorage.sessionsRoot
        #endif
        let input = MeetingMinutesPreparation.Input(record: record, store: minutesStore(), sessionsRoot: sessionsRoot,
            material: record.materialCandidateID.flatMap { meetingMaterials[$0] }, transcript: meetingTranscriptProvider,
            preservingMaterials: preservingMaterials, refreshPreparedInput: refreshPreparedInput,
            regenerate: regenerate, forceFull: forceFull, recall: recall)
        #if DEBUG
        let didBuild = minutesPreparationDidBuildForTesting
        #else
        let didBuild: (() -> Void)? = nil
        #endif
        minutesPreparationQueue.async { [weak self] in
            let originalFiles = try? MeetingMinutesSourceRevision.files(in: input.store.directory(for: record.id))
            let result = Result { try MeetingMinutesPreparation.run(input, ticket: ticket) }
            didBuild?()
            DispatchQueue.main.async {
                guard let self, !self.didCleanup, self.minutesPreparationTickets[record.id] === ticket else { return }
                self.minutesPreparationTickets[record.id] = nil
                self.preparingMinutesIDs.remove(record.id)
                self.meetingsRevision += 1
                #if DEBUG
                defer { self.minutesPreparationDidFinishForTesting?() }
                #endif
                guard input.store.load(id: record.id) == record else { return }
                if case .failure = result {
                    guard let originalFiles,
                          (try? MeetingMinutesSourceRevision.files(in: input.store.directory(for: record.id))) == originalFiles else {
                        self.minutesPreparationErrors[record.id] = "入力または実行状態が変わったため準備を取り消しました。旧議事録は保持しています。"
                        return
                    }
                }
                switch result {
                case .success(let output):
                    guard (try? MeetingMinutesSourceRevision.files(in: input.store.directory(for: record.id))) == output.files else {
                        self.minutesPreparationErrors[record.id] = "入力または実行状態が変わったため準備を取り消しました。旧議事録は保持しています。"
                        return
                    }
                    self.markMinutes(id: record.id, state: "pending", error: nil)
                    self.drainPendingMinutes()
                case .failure(MeetingMinutesPreparation.Failure.cancelled): break
                case .failure(MeetingMinutesPreparation.Failure.changed), .failure(MeetingMinutesJob.RevisionError.changed):
                    self.minutesPreparationErrors[record.id] = "入力または実行状態が変わったため準備を取り消しました。もう一度生成できます。"
                case .failure(MeetingMinutesPreparation.Failure.noTranscript):
                    if ticket.requestedAt != nil {
                        self.minutesPreparationErrors[record.id] = "この会議には発言データがありません。使用するRecallの音声・文字起こしを選んでください。"
                        self.minutesRecallPickerRecord = record
                    } else {
                        self.finishMinutes(id: record.id, state: "failed", error: "この会議には文字起こしがありません")
                    }
                case .failure(MeetingMinutesPreparation.Failure.recallReadRequired):
                    self.hydrateSelectedRecall(input, ticket: ticket)
                case .failure(MeetingMinutesPreparation.Failure.materialUnavailable):
                    self.finishMinutes(id: record.id, state: "failed", error: "Meet・Google資料を読み取れませんでした。資料のアクセス権と取得状態を確認してください。素材なしとは判定していません。旧議事録は保持しています。")
                case .failure(MeetingMinutesPreparation.Failure.materialLimit):
                    self.finishMinutes(id: record.id, state: "failed", error: "選択資料が20万文字を超えています。使用する資料を絞ってください。旧議事録は保持しています。")
                case .failure:
                    self.finishMinutes(id: record.id, state: "failed", error: "生成の準備を保存できませんでした。旧議事録は保持しています。")
                }
            }
        }
    }

    /// Drain durable pending records oldest-first whenever the shared summon
    /// slot and transport are available. Waiting for a busy slot or a
    /// reconnect does not consume a generation attempt.
    private func drainPendingMinutes() {
        startMinutesPilotIfNeeded()
        guard !didCleanup, minutesNetworkAvailable, pendingMinutesMeetingID == nil,
              connectionState == .connected,
              sessionKey != nil,
              !isSummonBusy else { return }
        guard pendingSummaryPass == nil else { return }
        let wait = minutesSessionNotBefore.timeIntervalSinceNow
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.1) { [weak self] in self?.drainPendingMinutes() }
            return
        }
        minutesDrainPending = true
        guard !minutesDrainInFlight else { return }
        minutesDrainPending = false
        minutesDrainInFlight = true
        let ticket = MeetingMinutesPreparation.Ticket(requestedAt: nil)
        minutesDrainTicket = ticket
        let revision = meetingsRevision
        let store = minutesStore()
        let provider = meetingTranscriptProvider
        let materials = meetingMaterials
        let notBefore = minutesNotBefore
        let preparing = preparingMinutesIDs
        #if DEBUG
        let sessionsRoot = minutesSessionsRootForTesting ?? AmbientStorage.sessionsRoot
        let didBuild = minutesDrainDidBuildForTesting
        #else
        let sessionsRoot = AmbientStorage.sessionsRoot
        let didBuild: (() -> Void)? = nil
        #endif
        minutesPreparationQueue.async { [weak self] in
            let result = Result { try MeetingMinutesDrainSnapshot.load(store: store, sessionsRoot: sessionsRoot,
                transcript: provider, materials: materials, notBefore: notBefore, preparing: preparing, now: Date(), ticket: ticket) }
            didBuild?()
            DispatchQueue.main.async {
                guard let self else { return }
                self.minutesDrainInFlight = false
                defer {
                    if self.minutesDrainPending { self.drainPendingMinutes() }
                    #if DEBUG
                    self.minutesDrainDidFinishForTesting?()
                    #endif
                }
                guard !self.didCleanup, self.pendingMinutesMeetingID == nil, self.pendingSummaryPass == nil,
                      self.connectionState == .connected, self.sessionKey != nil, !self.isSummonBusy else { return }
                guard self.meetingsRevision == revision else {
                    self.minutesDrainPending = true
                    return
                }
                switch result {
                case .success(let snapshot):
                    if let snapshot {
                        guard (self.minutesNotBefore[snapshot.record.id] ?? .distantPast) <= Date(),
                              store.load(id: snapshot.record.id) == snapshot.record,
                              (try? MeetingMinutesSourceRevision.files(in: store.directory(for: snapshot.record.id))) == snapshot.files else {
                            self.minutesDrainPending = true
                            return
                        }
                    }
                    self.applyMinutesDrain(snapshot)
                case .failure(let failure as MeetingMinutesDrainSnapshot.PreparationFailure):
                    guard store.load(id: failure.record.id) == failure.record,
                          (try? MeetingMinutesSourceRevision.files(in: store.directory(for: failure.record.id))) == failure.files else {
                        self.minutesDrainPending = true
                        return
                    }
                    switch failure.error {
                    case MeetingMinutesPreparation.Failure.changed, MeetingMinutesJob.RevisionError.changed:
                        self.minutesDrainPending = true
                    case MeetingMinutesPreparation.Failure.cancelled: break
                    default:
                        let message = failure.error is MeetingMinutesPreparation.Failure
                            ? "この会議の入力を準備できませんでした。文字起こしと追加資料を確認してください"
                            : "議事録の入力を保存できませんでした。旧版は保持しています。"
                        self.finishMinutes(id: failure.record.id, state: "failed", error: message)
                        self.minutesDrainPending = true
                    }
                case .failure(MeetingMinutesPreparation.Failure.changed): self.minutesDrainPending = true
                case .failure: break
                }
            }
        }
    }

    private func applyMinutesDrain(_ snapshot: MeetingMinutesDrainSnapshot?) {
        // An explicit owner request is allowed ahead of a background overview
        // rewrite. This only chooses the next idle slot; active RPCs remain
        // untouched. Automatic/legacy parts keep summary priority.
        let queuedIsExplicit = snapshot?.job.userRequestedAt != nil && snapshot?.job.next != nil
        if !queuedIsExplicit,
           sendNextSummaryPass() { return }
        guard let snapshot else { return }
        let record = snapshot.record
        minutesNotBefore[record.id] = nil
        let fullEnvelope = snapshot.envelope
        let windows = snapshot.windows
        let reviewKey = snapshot.reviewKey
        if snapshot.needsReview {
            guard conflictReviewInFlight.insert(record.id).inserted else { return }
            let store = minutesStore()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                do { _ = try MeetingBackfill(store: store).rerecognize(record: record, windows: windows) }
                catch {
                    try? MeetingConflictReview.save(.init(fingerprint: reviewKey, segments: [],
                        error: "競合区間の音声再認識ができませんでした。原文の差異は未解決です。"), record: record, store: store)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.conflictReviewInFlight.remove(record.id)
                    if MeetingConflictReview.load(record: record, fingerprint: reviewKey, store: store) == nil {
                        self.finishMinutes(id: record.id, state: "failed", error: "再認識結果を保存できませんでした")
                        self.drainPendingMinutes()
                    } else { self.requestMinutes(for: record, markUserRequested: false, refreshPreparedInput: true) }
                }
            }
            return
        }
        guard !fullEnvelope.segments.isEmpty else {
            finishMinutes(id: record.id, state: "failed", error: "この会議には文字起こしがありません")
            drainPendingMinutes()
            return
        }
        // Recover the narrow crash window after the last checkpoint but before
        // replacing the accepted bundle; do not regenerate finished parts.
        let finished = snapshot.job
        if !finished.envelopes.isEmpty, finished.next == nil {
            do {
                if let combined = snapshot.combined {
                    if MeetingMinutesSummaryPass.needed(for: finished) {
                        if !summaryPassQueue.contains(record.id) { summaryPassQueue.append(record.id) }
                        markMinutes(id: record.id, state: "pending", error: nil)
                    } else {
                        try minutesStore().saveValidatedMinutes(combined.boundToCalendarEvent(record.calendarEventID), for: record, job: finished)
                        finishMinutes(id: record.id, state: "ready", error: nil)
                    }
                } else {
                    finishMinutes(id: record.id, state: "failed", error: "根拠となる発言が足りませんでした")
                }
            } catch { finishMinutes(id: record.id, state: "failed", error: "議事録を保存できませんでした。旧版は保持しています。") }
            drainPendingMinutes()
            return
        }
        let attempts = minutesAttempts[record.id, default: 0]
        guard attempts < Self.minutesMaxAttempts else {
            finishMinutes(id: record.id, state: "failed", error: "生成を \(Self.minutesMaxAttempts) 回試しましたが失敗しました")
            drainPendingMinutes()
            return
        }
        guard snapshot.job.next != nil else { return }
        guard let message = snapshot.message else {
            finishMinutes(id: record.id, state: "failed", error: "envelope を組み立てられませんでした")
            drainPendingMinutes()
            return
        }
        minutesAttempts[record.id] = attempts + 1
        pendingMinutesMeetingID = record.id
        pendingMinutesJobFingerprint = snapshot.job.fingerprint
        markMinutes(id: record.id, state: "pending", error: nil)
        minutesRunSawDelta = false
        minutesActivityStartedAt = Date()
        minutesGenerationStartedAt = nil
        sendSummon(message, source: Self.minutesSource)
        // A failed admission remains pending and is retried by the next slot
        // release/reconnect; it is not a generation failure.
        if sharedSummonOwner?.source != Self.minutesSource {
            pendingMinutesMeetingID = nil
            drainPendingMinutes()
            return
        }
        if let token = sharedSummonOwner?.token {
            armMinutesWatchdog(id: record.id, token: token)
        }
    }

    /// Explicit owner requests run FIFO ahead of automatic/legacy jobs;
    /// automatic and legacy entries retain chronological FIFO ordering.
    static func pendingMinutesOrder(_ records: [MeetingRecord], store: MeetingStore = MeetingStore()) -> [MeetingRecord] {
        let pending = records.filter { $0.minutesState == "pending" }
        let requestDates: [String: Date?] = Dictionary(uniqueKeysWithValues: pending.map { record in
            (record.id, MeetingMinutesJob.load(store: store, id: record.id)?.userRequestedAt)
        })
        return pending.sorted {
                let leftRequest = requestDates[$0.id] ?? nil
                let rightRequest = requestDates[$1.id] ?? nil
                switch (leftRequest, rightRequest) {
                case let (left?, right?) where left != right:
                    return left < right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    break
                }
                let leftEnd = $0.endedAt ?? $0.startedAt
                let rightEnd = $1.endedAt ?? $1.startedAt
                if leftEnd != rightEnd { return leftEnd < rightEnd }
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.id < $1.id
            }
    }

    /// The shared summon's own watchdog only fires while it still owns the
    /// slot, so a reply lost across a gateway restart (the slot is released by
    /// the disconnect) would leave the meeting pending forever and block every
    /// later request. This one is keyed on the meeting and summon owner so an
    /// older watchdog cannot fail a retry after reconnect. Observed for real
    /// on 2026-09-22, when a request went out mid-restart.
    private func armMinutesWatchdog(id: String, token: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.minutesReplyTimeoutSeconds + 30) { [weak self] in
            guard let self,
                  self.pendingMinutesMeetingID == id,
                  self.sharedSummonOwner?.token == token else { return }
            self.failMinutesPart(reason: "返事が返ってきませんでした")
        }
    }

    /// One part did not come back. Parts already written stay in the job, so
    /// the retry sends only this part again, after a backoff. The meeting
    /// fails only when the attempts for this part run out.
    private func failMinutesPart(reason: String, waitForConnection: Bool = false) {
        guard let id = pendingMinutesMeetingID else { return }
        let fingerprint = pendingMinutesJobFingerprint
        if let owner = sharedSummonOwner, owner.source == Self.minutesSource {
            releaseSharedSummon(owner)
        }
        pendingMinutesMeetingID = nil
        let attempts = minutesAttempts[id, default: 0]
        guard attempts < Self.minutesMaxAttempts else {
            if waitForConnection, let fingerprint {
                deferMinutesUntilConnection(id: id, fingerprint: fingerprint)
                return
            }
            finishMinutes(id: id, state: "failed",
                          error: "\(reason)。\(Self.minutesMaxAttempts) 回試しました。書けた部分は保持しています。")
            drainPendingMinutes()
            return
        }
        let delay = Self.minutesRetryBackoff[min(max(attempts - 1, 0), Self.minutesRetryBackoff.count - 1)]
        minutesNotBefore[id] = Date().addingTimeInterval(delay)
        markMinutes(id: id, state: "pending", error: "\(reason)。\(Int(delay)) 秒後に続きから再試行します")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.drainPendingMinutes() }
        drainPendingMinutes()
    }

    static func isRecoverableMinutesNetworkError(_ code: URLError.Code) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
         .cannotFindHost, .dnsLookupFailed, .timedOut, .dataNotAllowed].contains(code)
    }

    static func isRecoverableMinutesServiceFailure(_ reason: String) -> Bool {
        let text = reason.lowercased()
        return text.contains("openclaw couldn't finish this reply") || text.contains("network connection was lost")
            || text.contains("not connected to the internet") || text.contains("econnreset")
            || text.contains("econnrefused") || text.contains("network is unreachable")
    }

    private func startMinutesNetworkMonitor() {
        guard minutesNetworkMonitor == nil else { return }
        minutesNetworkAvailable = false
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            DispatchQueue.main.async { self?.updateMinutesNetworkAvailability(available) }
        }
        minutesNetworkMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "com.clawgate.minutes.network", qos: .utility))
    }

    private func updateMinutesNetworkAvailability(_ available: Bool) {
        guard !didCleanup else { return }
        let recovered = !minutesNetworkAvailable && available
        minutesNetworkAvailable = available
        meetingsRevision += 1
        if recovered { recoverMinutesAfterConnection(connectionRestored: true) }
        if available { drainPendingMinutes() }
    }

    private func deferMinutesUntilConnection(id: String, fingerprint: String) {
        let store = minutesStore()
        minutesNotBefore[id] = .distantFuture
        markMinutes(id: id, state: "pending", error: "接続の回復待ちです。完成済みパートを保持し、接続復帰後に続きから再開します。")
        minutesPreparationQueue.async { [weak self] in
            let saved = Result {
                guard let record = store.load(id: id) else { throw MeetingMinutesPreparation.Failure.changed }
                guard try MeetingMinutesPreparation.setConnectivityWait(true, record: record, store: store,
                    retryAfter: Date().addingTimeInterval(Self.minutesServiceRecoverySeconds),
                    expectedFingerprint: fingerprint) else {
                    throw MeetingMinutesPreparation.Failure.changed
                }
            }
            DispatchQueue.main.async {
                guard let self, !self.didCleanup else { return }
                if case .failure = saved {
                    if MeetingMinutesJob.load(store: store, id: id)?.fingerprint == fingerprint {
                        self.minutesPreparationErrors[id] = "接続待ち状態を保存できませんでした。完成済みパートは保持しています。"
                        self.meetingsRevision += 1
                    }
                } else {
                    self.meetingsRevision += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.minutesServiceRecoverySeconds) { [weak self] in
                        self?.recoverMinutesAfterConnection()
                    }
                }
                self.drainPendingMinutes()
            }
        }
    }

    private func recoverMinutesAfterConnection(connectionRestored: Bool = false) {
        guard !didCleanup, minutesNetworkAvailable, connectionState == .connected, let key = sessionKey else { return }
        let store = minutesStore()
        minutesPreparationQueue.async { [weak self] in
            var recovered: [String] = []
            var rejectedOverviews: [(MeetingRecord, MeetingMinutesJob)] = []
            for record in store.all() where record.mergedIntoMeetingID == nil {
                if connectionRestored, record.minutesState == "failed",
                   let job = MeetingMinutesJob.load(store: store, id: record.id), job.next == nil,
                   let executor = try? MeetingMinutesOverviewExecutor(frozenJob: job, completedJob: job,
                       record: record, store: store, id: record.id, sessionKey: key,
                       send: { _ in throw MeetingMinutesOverviewExecutor.Failure.invalidJob },
                       read: { _ in throw MeetingMinutesOverviewExecutor.Failure.invalidJob }),
                   executor.hasAutomaticRecoveryCheckpoint {
                    rejectedOverviews.append((record, job))
                    continue
                }
                guard record.minutesState == "pending" else { continue }
                guard let job = MeetingMinutesJob.load(store: store, id: record.id), job.waitingForConnectivity == true,
                      connectionRestored || (job.connectivityRetryAfter ?? .distantPast) <= Date(),
                      (try? MeetingMinutesPreparation.setConnectivityWait(false, record: record, store: store,
                        retryAfter: connectionRestored ? nil : job.connectivityRetryAfter)) == true else { continue }
                recovered.append(record.id)
            }
            DispatchQueue.main.async {
                guard let self, !self.didCleanup else { return }
                for (record, job) in rejectedOverviews where !self.preparingMinutesIDs.contains(record.id) {
                    try? MeetingMinutesJob.withCurrentRevisionLock(store: store, id: record.id, expected: job) {
                        guard store.load(id: record.id) == record else { return }
                        self.markMinutes(id: record.id, state: "pending", error: nil, store: store)
                        if !self.summaryPassQueue.contains(record.id) { self.summaryPassQueue.append(record.id) }
                    }
                }
                for id in recovered {
                    self.minutesAttempts[id] = 0
                    self.minutesNotBefore[id] = nil
                }
                self.meetingsRevision += 1
                self.drainPendingMinutes()
                #if DEBUG
                self.minutesRecoveryDidFinishForTesting?()
                #endif
            }
        }
    }

    /// Continue a meeting's minutes from the parts already written, with a
    /// fresh set of attempts. Unlike `regenerateMinutes`, nothing written is
    /// thrown away.
    func resumeMinutes(for record: MeetingRecord) {
        let store = minutesStore()
        // A failed whole-meeting pass owns the exact completed-part snapshot.
        // Do not refresh source/calendar metadata or regenerate ordinary parts.
        if record.minutesState == "failed", store.load(id: record.id) == record,
           let job = MeetingMinutesJob.load(store: store, id: record.id),
           !job.envelopes.isEmpty, job.next == nil,
           MeetingMinutesSummaryPass.needed(for: job),
           MeetingMinutes.combining(job.completed.compactMap { $0 }) != nil {
            guard pendingSummaryPass?.id != record.id else { return }
            minutesNotBefore[record.id] = nil
            summaryPassCorrectionRequests.insert(record.id)
            if !summaryPassQueue.contains(record.id) { summaryPassQueue.append(record.id) }
            markMinutes(id: record.id, state: "pending", error: nil)
            drainPendingMinutes()
            return
        }
        if let pilot = MeetingMinutesPilot.load(), pilot.mode == .boundedMeeting,
           let job = MeetingMinutesJob.load(store: store, id: record.id),
           pilot.matches(store: store, id: record.id, job: job),
           let ledger = try? MeetingMinutesExecutionState.load(store: store, id: record.id, job: job) {
            minutesExplicitRetryTickets[record.id] = ledger.parts.compactMap { part in
                guard part.status == .failed, part.retryable, let key = part.idempotencyKey else { return nil }
                return .init(index: part.index, attempt: part.attempt, idempotencyKey: key)
            }
        }
        minutesAttempts[record.id] = 0
        minutesNotBefore[record.id] = nil
        requestMinutes(for: record, preservingMaterials: true, markUserRequested: true)
    }

    /// Every meeting on disk, newest first.
    func meetingList() -> [MeetingRecord] { MeetingStore().all() }

    func minutes(for id: String) -> MeetingMinutes? { MeetingStore().loadMinutes(id: id) }

    func meetingTranscript(for record: MeetingRecord) -> [TranscriptSegment] {
        if record.source == "calendar" {
            return minutesStore().loadBackfill(id: record.id) ?? []
        }
        return meetingTranscriptProvider?(record) ?? []
    }

    func createArchivedMeeting(start: Date, end: Date, title: String? = nil,
                               candidate: MeetingCandidate? = nil,
                               completion: @escaping (Result<MeetingRecord, Error>) -> Void) {
        archivedMeetingCreator?(start, end, title, candidate, nil) { [weak self] result in
            self?.meetingsRevision += 1
            completion(result)
        }
    }

    /// On-demand local recognition, never a change to live recording/streaming.
    @discardableResult
    func recoverMinutesFromAudio(for record: MeetingRecord) -> Bool {
        guard let create = archivedMeetingCreator, let end = record.endedAt,
              record.mergedIntoMeetingID == nil, pendingMinutesMeetingID != record.id,
              pendingSummaryPass?.id != record.id, !preparingMinutesIDs.contains(record.id) else { return false }
        preparingMinutesIDs.insert(record.id)
        transcribingMeetingIDs.insert(record.id)
        minutesPreparationErrors[record.id] = nil
        meetingsRevision += 1
        create(Date(timeIntervalSince1970: record.startedAt), Date(timeIntervalSince1970: end),
               record.title, nil, record) { [weak self] result in
            guard let self, !self.didCleanup else { return }
            self.preparingMinutesIDs.remove(record.id)
            self.transcribingMeetingIDs.remove(record.id)
            self.meetingsRevision += 1
            switch result {
            case .success(let recovered):
                self.minutesAttempts[record.id] = 0
                self.prepareMinutes(for: recovered, regenerate: true, forceFull: true)
            case .failure(MeetingBackfill.Failure.changed):
                self.minutesPreparationErrors[record.id] = "会議が更新されたため、保存音声からの再作成を取り消しました。現在の議事録は変更していません。"
            case .failure:
                self.finishMinutes(id: record.id, state: "failed",
                    error: "保存音声から利用可能な発言を取得できませんでした。旧議事録は保持しています。")
            }
        }
        return true
    }

    /// Asks Jev the fixed ambient questions about this request's transcript,
    /// once, off the main thread — shadow only. Never touches the envelope,
    /// the summon, or `minutesState`; see `JevMeetingTagger`.
    private func shadowMinutesWithJev(record: MeetingRecord, segments: [TranscriptSegment]) {
        DispatchQueue.global(qos: .utility).async {
            let shadow = JevMeetingTagger().shadow(record: record, segments: segments)
            MeetingStore().saveJevShadow(shadow, for: record)
        }
    }

    /// Update from the selected sources. Unchanged validated input prefixes
    /// are reusable; new/changed material is generated before atomic acceptance.
    func regenerateMinutes(for record: MeetingRecord, forceFull: Bool = false,
                           recall: MeetingMinutesPreparation.RecallInput? = nil) {
        guard record.minutesState != "pending", pendingMinutesMeetingID != record.id,
              pendingSummaryPass?.id != record.id else { return }
        minutesAttempts[record.id] = 0
        minutesNotBefore[record.id] = nil
        summaryPassQueue.removeAll { $0 == record.id }
        prepareMinutes(for: record, regenerate: true, forceFull: forceFull, recall: recall)
    }

    /// Ordinary part generation joins the same retained final-pass protocol.
    /// Connection admission is checked before reserving any model execution.
    private func sendNextSummaryPass() -> Bool {
        guard !summaryPassQueue.isEmpty else { return false }
        guard minutesFinalTask == nil, minutesPilotTask == nil else { return true }
        while let id = summaryPassQueue.first {
            summaryPassQueue.removeFirst()
            let store = minutesStore()
            guard let record = store.load(id: id), record.minutesState == "pending",
                  (minutesNotBefore[id] ?? .distantPast) <= Date(),
                  let job = MeetingMinutesJob.load(store: store, id: id), job.next == nil,
                  MeetingMinutes.combining(job.completed.compactMap { $0 }) != nil,
                  let key = sessionKey else { continue }
            let owner = UUID()
            minutesFinalOwner = owner
            pendingSummaryPass = (id, job)
            minutesActivityStartedAt = Date()
            minutesPilotLabels[id] = "全体統合の専用接続を確認中"
            let client = minutesWSClient
            minutesFinalTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.minutesFinalOwner == owner {
                        self.minutesFinalOwner = nil
                        self.minutesFinalTask = nil
                        if self.pendingSummaryPass?.id == id { self.pendingSummaryPass = nil }
                        self.meetingsRevision += 1
                        #if DEBUG
                        self.minutesFinalDidFinishForTesting?()
                        #endif
                        self.drainPendingMinutes()
                    }
                }
                func park(_ label: String) {
                    self.minutesPilotLabels[id] = label
                    self.minutesNotBefore[id] = Date().addingTimeInterval(Self.minutesServiceRecoverySeconds)
                }
                let send: MeetingMinutesOverviewExecutor.Send
                let read: MeetingMinutesOverviewExecutor.Read
                #if DEBUG
                if let transport = self.minutesFinalTransportForTesting {
                    send = transport.send; read = transport.read
                } else {
                    do { try await self.connectMinutesIfNeeded() }
                    catch { park("全体統合の接続確認待ち（未送信・旧版保持）"); return }
                    send = { try await client.sendMinutesExecution($0) }
                    read = { try await client.minutesExecutionResult($0) }
                }
                #else
                do { try await self.connectMinutesIfNeeded() }
                catch { park("全体統合の接続確認待ち（未送信・旧版保持）"); return }
                send = { try await client.sendMinutesExecution($0) }
                read = { try await client.minutesExecutionResult($0) }
                #endif
                do {
                    let executor = try MeetingMinutesOverviewExecutor(frozenJob: job, completedJob: job,
                        record: record, store: store, id: id, sessionKey: key, send: send, read: read,
                        correctionRequested: self.summaryPassCorrectionRequests.remove(id) != nil)
                    while !Task.isCancelled, self.minutesFinalOwner == owner,
                          self.connectionState == .connected, !self.didCleanup {
                        // A changed job cannot acquire a new stage from an old task.
                        try MeetingMinutesJob.withCurrentRevisionLock(store: store, id: id, expected: job) { }
                        self.minutesPilotLabels[id] = "会議全体の論点・決定・担当を段階統合中"
                        self.meetingsRevision += 1
                        switch try await executor.step() {
                        case .completed(let minutes):
                            self.minutesPilotLabels[id] = nil
                            self.finishMinutes(id: id, state: "ready", error: nil)
                            self.addNotificationEntry(text: "議事録ができました: \(minutes?.title ?? record.title ?? "会議")", source: Self.minutesSource)
                            return
                        case .failed:
                            self.minutesPilotLabels[id] = nil
                            self.finishMinutes(id: id, state: "failed", error: "全体統合を採用できませんでした。旧版と完成済みパートは保持しています")
                            return
                        case .unavailable:
                            park("全体統合の復旧待ち（結果が出ていないと確認できれば自動で出し直します・旧版保持）")
                            return
                        case .recovering:
                            self.minutesPilotLabels[id] = "全体統合の受付を確認中（結果が出ていないと確認できれば自動で出し直します）"
                        case .pending: break
                        }
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                } catch is CancellationError {
                    // Reconnect/restart reloads the durable request, never re-keys it.
                } catch {
                    park("全体統合の実行記録を確認できません（旧版保持）")
                }
            }
            return true
        }
        return false
    }

    private func handleMinutesReply(_ text: String) {
        guard let id = pendingMinutesMeetingID else { return }
        minutesSessionNotBefore = Date().addingTimeInterval(Self.minutesPartGapSeconds)
        defer { drainPendingMinutes() }
        pendingMinutesMeetingID = nil
        guard let record = minutesStore().load(id: id) else { return }
        do {
            guard var job = MeetingMinutesJob.load(store: minutesStore(), id: id), job.next != nil,
                  job.fingerprint == pendingMinutesJobFingerprint else {
                throw MeetingMinutesError.encodingFailed
            }
            let minutes = try job.validatedReply(text)
            // A silent/irrelevant part is a completed part, not a failed meeting.
            job.completed.append(minutes)
            job.connectivityRetryAfter = nil
            try job.save(store: minutesStore(), id: id)
            if job.next != nil {
                minutesAttempts[id] = 0
                minutesNotBefore[id] = Date().addingTimeInterval(Self.minutesPartGapSeconds)
                markMinutes(id: id, state: "pending", error: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.minutesPartGapSeconds) { [weak self] in
                    self?.drainPendingMinutes()
                }
                return
            }
            guard let accepted = MeetingMinutes.combining(job.completed.compactMap { $0 }) else {
                if minutesStore().loadBackfill(id: id) == nil,
                   recoverMinutesFromAudio(for: record) { return }
                finishMinutes(id: id, state: "failed", error: "根拠となる発言が足りませんでした。旧議事録は保持しています。")
                return
            }
            if MeetingMinutesSummaryPass.needed(for: job) {
                if !summaryPassQueue.contains(id) { summaryPassQueue.append(id) }
                markMinutes(id: id, state: "pending", error: nil)
            } else {
                try minutesStore().saveValidatedMinutes(accepted.boundToCalendarEvent(record.calendarEventID), for: record, job: job)
                finishMinutes(id: id, state: "ready", error: nil)
                addNotificationEntry(text: "議事録ができました: \(accepted.title ?? record.title ?? "会議")",
                                     source: Self.minutesSource)
            }
        } catch {
            // Keep the head of what came back: without it "notJSON" says
            // nothing about whether the model refused, chatted, or truncated.
            let excerpt = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
            // And keep the whole reply beside the meeting. The head is enough
            // to see that the model chatted instead of answering, but never
            // enough to see WHY a well-formed answer was rejected — on
            // 2026-09-24 a complete, good set of minutes was refused and the
            // stored 200 characters could not say which rule broke.
            minutesStore().saveRejectedReply(text, for: record)
            finishMinutes(id: id, state: "failed", error: "\(error) — 返答: \(excerpt)")
        }
    }

    private func markMinutes(id: String, state: String, error: String?, store: MeetingStore? = nil) {
        let targetStore = store ?? minutesStore()
        guard var record = targetStore.load(id: id) else { return }
        record.minutesState = state
        record.minutesError = error
        targetStore.save(record)
        meetingsRevision += 1
    }

    private func finishMinutes(id: String, state: String, error: String?) {
        markMinutes(id: id, state: state, error: error)
    }

    private func appendSummonEntry(text: String, source: String, parseAsStructured: Bool = false) {
        if source == Self.minutesSource {
            handleMinutesReply(text)
            return
        }
        if source == Self.minutesSummarySource {
            // Old ordinary final-pass events cannot complete a retained owner.
            return
        }
        if source == "log_scene_naming" {
            let names = Self.parseSceneNaming(text)
            for (number, name) in names {
                let index = number - 1
                guard index >= 0, index < pendingSceneNamingIDs.count else { continue }
                logSceneNames[pendingSceneNamingIDs[index]] = name
            }
            pendingSceneNamingIDs = []
            return
        }
        if source == "log" {
            logAwaitingReply = false
            logAwaitingReplyToken = nil
            let entry: NotificationEntry
            if parseAsStructured {
                // Validate the model's segment claims against exactly what the
                // originating request sent (ordered ids), and stamp the
                // client's own completeness signal onto the metadata. A pending
                // request is REQUIRED — never fabricate an empty allowed-id set
                // or a default completeness signal.
                if let pending = pendingLogRequest {
                    // D148: an unknown/typo selectionMode fails closed — never
                    // silently validated under the permissive automatic path.
                    guard let mode = PetLogSelectionMode(persisted: pending.selectionMode) else {
                        let dispatch = pending.dispatch.map {
                            PetLogDispatchMetadata(
                                runId: $0.runId, resolvedModel: $0.resolvedModel,
                                resolvedThinking: $0.resolvedThinking, degraded: $0.degraded,
                                fallbackReason: $0.fallbackReason)
                        }
                        let failed = NotificationEntry(
                            id: UUID().uuidString,
                            text: "Error: unrecognized selection mode — reply rejected",
                            source: source, timestamp: Date(),
                            logMetadata: pending.entryMetadata(contextDecision: nil,
                                                               completeBeforeAnchor: pending.completeBeforeAnchor,
                                                               dispatch: dispatch))
                        pendingLogRequest = nil
                        appendPersistentLogReplyEntry(failed)
                        return
                    }
                    switch PetLogResultParser.parse(text, allowedSegmentIds: pending.segmentIds, selectionMode: mode,
                                                    truncatedBeforeCoverage: pending.retrievalTruncatedBeforeCoverage) {
                    case .success(let result) where result.outcome == .insufficientEvidence:
                        // D3/D145: the model's typed discriminator (not an
                        // inference) says the log is insufficient. Surface a fixed
                        // status — never persist the (null) model body as a "ちー"
                        // reply. No conversation entry is created.
                        logDispatchStatus = .insufficientEvidence(requestId: pending.requestId)
                        pendingLogRequest = nil
                        return
                    case .success(let result):
                        let dispatch = pending.dispatch.map {
                            PetLogDispatchMetadata(
                                runId: $0.runId,
                                resolvedModel: $0.resolvedModel,
                                resolvedThinking: $0.resolvedThinking,
                                degraded: $0.degraded,
                                fallbackReason: $0.fallbackReason
                            )
                        }
                        // A real answer clears any prior dispatch status.
                        logDispatchStatus = nil
                        // Attach the model's own segment choice to the shadow
                        // scoring already written for this request, joined
                        // later by requestId — measurement only, never
                        // affects the entry below.
                        let requestId = pending.requestId
                        let includedSegmentIds = result.contextDecision.includedSegmentIds
                        DispatchQueue.global(qos: .utility).async {
                            JevLogRelevanceStore.attachModelDecision(
                                requestId: requestId, includedSegmentIds: includedSegmentIds)
                        }
                        entry = NotificationEntry(
                            id: UUID().uuidString, text: result.answer ?? "",
                            source: source, timestamp: Date(),
                            logMetadata: pending.entryMetadata(
                                contextDecision: result.contextDecision,
                                completeBeforeAnchor: pending.completeBeforeAnchor,
                                dispatch: dispatch
                            )
                        )
                    case .failure:
                        // Fail closed: never show a raw/garbled model reply as if
                        // it were the answer. D72: retain the request correlation
                        // metadata (contextDecision nil) so a malformed reply is
                        // still traceable to its request.
                        let dispatch = pending.dispatch.map {
                            PetLogDispatchMetadata(
                                runId: $0.runId, resolvedModel: $0.resolvedModel,
                                resolvedThinking: $0.resolvedThinking, degraded: $0.degraded,
                                fallbackReason: $0.fallbackReason)
                        }
                        entry = NotificationEntry(
                            id: UUID().uuidString,
                            text: "Error: model response did not match the expected structured format",
                            source: source, timestamp: Date(),
                            logMetadata: pending.entryMetadata(
                                contextDecision: nil,
                                completeBeforeAnchor: pending.completeBeforeAnchor,
                                dispatch: dispatch)
                        )
                    }
                } else {
                    // No pending request to validate the reply against — never
                    // fabricate an empty allowed-id set or a default completeness
                    // signal. Fail closed without even attempting to parse.
                    entry = NotificationEntry(
                        id: UUID().uuidString,
                        text: "Error: no pending log request to validate the response against",
                        source: source, timestamp: Date()
                    )
                }
            } else {
                entry = NotificationEntry(
                    id: UUID().uuidString, text: text,
                    source: source, timestamp: Date()
                )
            }
            // This log summon is terminal (success, parse failure, timeout,
            // send error, or build failure all route here) — drop the pending
            // request so it always tracks 1:1 with an in-flight Log summon.
            pendingLogRequest = nil
            appendPersistentLogReplyEntry(entry)
            return
        }
        if Self.isLocalSource(source) {
            addLocalEntry(text: text, source: source)
            return
        }
        let entry = NotificationEntry(
            id: UUID().uuidString, text: text,
            source: source, timestamp: Date()
        )
        summonResults.append(entry)
        if summonResults.count > 100 {
            summonResults.removeFirst(summonResults.count - 100)
        }
        persistStore(summonResults, file: "summon.json")
        summonScrollGeneration &+= 1
        requestTab("summon")
    }

    func requestTab(_ target: String) {
        nextTabRequestGeneration &+= 1
        pendingTabRequests.append(PetTabRequest(target: target, generation: nextTabRequestGeneration))
        if pendingTabRequests.count > Self.maxPendingTabRequests {
            pendingTabRequests.removeFirst(pendingTabRequests.count - Self.maxPendingTabRequests)
        }
    }

    func acknowledgeTabRequest(generation: UInt64) {
        pendingTabRequests.removeAll { $0.generation == generation }
    }

    private static func isLocalSource(_ source: String) -> Bool {
        switch source {
        case "clipboard", "clipboard_offer", "clipboard_image", "saved_file":
            return true
        default:
            return false
        }
    }

    private func detectTmuxPaneCwd() -> String? {
        // List all tmux panes with tty and cwd
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["tmux", "list-panes", "-a", "-F", "#{pane_tty} #{pane_current_path}"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let lines = output.components(separatedBy: "\n").filter { !$0.isEmpty }

        // Try to match frontmost terminal's tty
        // For now, use the first pane as fallback — could be improved with AX tty detection
        guard let first = lines.first else { return nil }
        let parts = first.components(separatedBy: " ")
        guard parts.count >= 2 else { return nil }
        return parts.dropFirst().joined(separator: " ")
    }

    // MARK: - Clipboard Watcher

    @Published var pendingClipboardOffer: ClipboardOffer?

    private func startClipboardWatcher() {
        ClipboardWatcher.shared.onOffer = { [weak self] offer in
            DispatchQueue.main.async {
                guard let self, !self.didCleanup else { return }
                // Enrich with source app context
                var enriched = offer
                enriched = ClipboardOffer(
                    text: offer.text,
                    contentType: offer.contentType,
                    actions: offer.actions,
                    sourceApp: self.lastTrackedApp?.localizedName
                )
                self.addLocalEntry(text: enriched.text, source: "clipboard_offer")
                // Show offer as notification bubble with action buttons
                self.pendingClipboardOffer = enriched
            }
        }
        ClipboardWatcher.shared.start()
    }

    private func startScreenshotWatcher() {
        ScreenshotWatcher.shared.onScreenshot = { [weak self] offer in
            DispatchQueue.main.async {
                guard let self, !self.didCleanup else { return }
                let enriched = ScreenshotOffer(
                    id: offer.id,
                    sourceKind: offer.sourceKind,
                    originalPath: offer.originalPath,
                    tempPath: offer.tempPath,
                    mentionText: offer.mentionText,
                    capturedAt: offer.capturedAt,
                    pixelSize: offer.pixelSize,
                    sourceApp: self.lastTrackedApp?.localizedName,
                    fingerprint: offer.fingerprint
                )
                self.showScreenshotOffer(enriched)
            }
        }
        ScreenshotWatcher.shared.start()
    }

    func executeClipboardAction(_ action: ClipboardAction) {
        guard let offer = pendingClipboardOffer else { return }
        pendingClipboardOffer = nil

        // Try local execution first
        if let result = ClipboardExecutor.executeLocal(action.type, text: offer.text) {
            // Write result to clipboard
            _ = ClipboardWatcher.shared.writeOwnedString(result)
            showWhisper("Done — copied to clipboard", duration: 3.0)
            return
        }

        // Gateway action — build prompt based on action type
        let prompt: String
        switch action.type {
        case .translate(let to):
            let lang = to == "ja" ? "Japanese" : "English"
            prompt = "[Clipboard:\(action.label)]\nTranslate to \(lang):\n\(offer.text)"
        case .explain:
            prompt = "[Clipboard:\(action.label)]\nExplain this:\n\(offer.text)"
        case .summarize:
            prompt = "[Clipboard:\(action.label)]\nSummarize concisely:\n\(offer.text)"
        case .draftReply:
            prompt = "[Clipboard:\(action.label)]\nDraft a reply to this message:\n\(offer.text)"
        case .review:
            prompt = "[Clipboard:\(action.label)]\nReview this code briefly:\n\(offer.text)"
        default:
            return
        }
        sendSummon(prompt, source: "clipboard")
    }

    func executeScreenshotAction(_ action: ScreenshotAction) {
        guard let offer = pendingScreenshotOffer else { return }

        switch action {
        case .copyMention:
            ScreenshotWatcher.shared.suppress()
            _ = ClipboardWatcher.shared.writeOwnedString(offer.mentionText)
            showWhisper("Copied \(offer.mentionText)", duration: 3.0)
        }

        pendingScreenshotOffer = nil
    }

    // MARK: - Chrome Page Capture

    /// Timeout for waiting on Chrome extension response (seconds).
    private var pendingChromeCapture = false

    /// User clicked "Get this page" from the right-click menu.
    /// Fires chrome_capture_request into the EventBus so the Chrome extension can pick it up.
    func requestChromePage() {
        NotificationCenter.default.post(name: .petChromeCaptureFired, object: nil)
        stateMachine.expression = .wave
        pendingChromeCapture = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.pendingChromeCapture else { return }
            self.pendingChromeCapture = false
            self.showWhisper("Chrome extension or Gateway is not responding.")
        }
    }

    // MARK: - Notification History

    func addNotificationEntry(text: String, source: String) {
        let entry = NotificationEntry(
            id: UUID().uuidString, text: text,
            source: source, timestamp: Date()
        )
        notificationHistory.append(entry)
        if notificationHistory.count > 200 {
            notificationHistory.removeFirst(notificationHistory.count - 200)
        }
        persistStore(notificationHistory, file: "notifications.json")
    }

    func addLocalEntry(text: String, source: String) {
        let entry = NotificationEntry(
            id: UUID().uuidString, text: text,
            source: source, timestamp: Date()
        )
        localResults.append(entry)
        if localResults.count > 100 {
            localResults.removeFirst(localResults.count - 100)
        }
        persistStore(localResults, file: "local.json")
    }
}

// MARK: - Supporting Types

struct PetTabRequest: Equatable, Identifiable {
    let target: String
    let generation: UInt64

    var id: UInt64 { generation }
}

struct ScreenContext {
    let appName: String
    let bundleId: String
    let windowTitle: String
    let visibleText: String
    let isTerminal: Bool
    var paneCwd: String = ""
    var windowIdentifier: String? = nil
    var windowFrame: CGRect? = nil
}

struct NotificationEntry: Identifiable, Codable {
    let id: String
    let text: String
    let source: String  // "omakase", "ask", "draft_pr", "proactive", "gateway"
    let timestamp: Date
    /// Structured context-selection metadata — populated only for "log"
    /// source entries whose model reply parsed as the expected structured
    /// JSON. nil for every other source, for pre-Phase-A log entries, and
    /// for fail-closed synthetic error markers (parse/policy/timeout/send
    /// failures never carry model-reported metadata).
    ///
    /// `var` (not `let`) with a default: Swift only threads a defaulted
    /// stored property through the synthesized memberwise init AND through
    /// `Decodable`'s `decodeIfPresent` when it is a `var`. A `let ... = nil`
    /// is treated as a fixed constant — omitted from the memberwise init and
    /// never decoded (always nil) — which would defeat both backward-compat
    /// decode of new entries and the `logMetadata:` init parameter.
    var logMetadata: PetLogEntryMetadata? = nil
}

// MARK: - Local Persistence for Summon/Notification logs

enum PetLogStore {
    /// internal (not private): test seam. XCTest may still redirect this to a
    /// per-case temp directory for parallel fixture isolation — but it no longer
    /// HAS to: `defaultDir()` structurally refuses the production path whenever
    /// the process is running under XCTest, so a case that forgets to override
    /// can never overwrite the user's real history (2026-07-14 incident class).
    static var dir = defaultDir()

    /// The default store directory. Safe-by-construction (D37): under XCTest the
    /// production `~/.clawgate/logs` path is unreachable — a process-wide temp
    /// root is used instead, so no test can touch real data even without the
    /// per-case override below. The env var isn't guaranteed under every test
    /// runner, but the XCTest class being loaded into the process is, and neither
    /// signal is ever true in the shipping app.
    /// internal (not private): test seam for the D37 guard.
    static func defaultDir() -> String {
        if isUnderXCTest {
            return NSTemporaryDirectory() + "clawgate-xctest-store-\(ProcessInfo.processInfo.processIdentifier)"
        }
        return productionDir
    }

    private static let productionDir = NSString("~/.clawgate/logs").expandingTildeInPath

    private static var isUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// PRIMARY D37 guard (runtime, not source-scan): under XCTest, refuse any
    /// real I/O against the production store directory no matter how `dir` was
    /// overridden — a literal, a variable, a function result. This makes
    /// production data structurally untouchable from a test even if a case
    /// assigns `dir` to the real path through an indirection the source scan
    /// can't see. Never true in the shipping app.
    ///
    /// Comparison is by RESOLVED TARGET, not string equality (D97): a trailing
    /// slash, a `..` segment, or a symlink alias all normalize to the same
    /// canonical path, so none of them can slip past the guard onto real data.
    static func productionAccessBlocked() -> Bool {
        isUnderXCTest && resolvedTarget(dir) == resolvedTarget(productionDir)
    }

    /// Canonical target of a path for same-target comparison: symlinks resolved
    /// and `.`/`..`/trailing-slash normalized. For a non-existent leaf (the dir
    /// may not exist yet) `resolvingSymlinksInPath` still resolves the existing
    /// ancestor components, so a symlinked PARENT is caught too; `standardized`
    /// then folds `..`/`.`/trailing slash lexically.
    private static func resolvedTarget(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// internal (not private): test seam. `dir` is a process-global static,
    /// so parallel test execution across XCTestCase classes could otherwise
    /// race and momentarily observe another test's override (or the
    /// production default) mid-test. Any XCTestCase that overrides `dir`
    /// must `wait()` in setUp and `signal()` in tearDown, holding it for the
    /// entire test lifetime. DispatchSemaphore has no thread-affinity
    /// requirement, so this is safe even if an async test body resumes on a
    /// different thread than setUp/tearDown.
    static let testIsolationSemaphore = DispatchSemaphore(value: 1)

    private static let logger = Logger(subsystem: "com.clawgate", category: "PetLog")

    /// Provenance of a current write-blocking incident (H): the reason and, when
    /// the corrupt original could be preserved, the exact quarantine copy that
    /// preserves it. A quarantine-FAILURE incident carries nil name/hash — which
    /// makes it structurally unresolvable (there is no preserved evidence to
    /// vouch that overwriting is safe).
    struct PoisonIncident: Equatable {
        let reason: String
        let quarantineName: String?
        let quarantineSHA256: String?
    }

    /// Files held fail-closed, keyed to their CURRENT incident. While a file is
    /// here `save` refuses to overwrite it — a fresh append can never destroy
    /// history we could not read. Process-global like `dir`; guarded by
    /// `testIsolationSemaphore` and reset via `resetPoisonedForTesting`.
    private static var poisonedIncidents: [String: PoisonIncident] = [:]

    /// internal (not private): test seam. Clears poison state between tests;
    /// callers must already hold `testIsolationSemaphore` (see setUp/tearDown).
    static func resetPoisonedForTesting() { poisonedIncidents = [:] }

    /// True while `file` is held fail-closed. Poisoning can be raised on a
    /// `.success` path too (partial decode whose quarantine failed), so callers
    /// surface the visible status from this, not only from a `.corrupt` outcome.
    static func isPoisoned(_ file: String) -> Bool { poisonedIncidents[file] != nil }

    /// The current write-blocking incident for `file`, so the model can stamp its
    /// quarantine reference into the writeBlocked warning.
    static func poisonIncident(_ file: String) -> PoisonIncident? { poisonedIncidents[file] }

    /// Resolves a poisoned store — the explicit "recover / start fresh" action,
    /// distinct from acknowledging the warning (D99). Permitted ONLY when: the
    /// file is CURRENTLY poisoned; the current incident recorded a quarantine
    /// name + hash (a quarantine-failure incident is unresolvable); and that
    /// exact quarantine file reads back with the matching hash (so stale debris
    /// from an OLD incident can't authorize overwriting the CURRENT corrupt
    /// bytes). On success clears the poison and commits a fresh empty store so
    /// saves resume; a failed fresh write re-arms the same incident.
    /// Returns the fresh-store commit outcome: `.failed` means resolve was
    /// refused or the fresh write failed (stays poisoned); `.committed` /
    /// `.committedBackupDegraded` mean the store is recovered (the latter with a
    /// stale backup the caller surfaces).
    static func resolveLogStoreCorruption(file: String) -> CommitOutcome {
        if productionAccessBlocked() { return .failed }
        guard let incident = poisonedIncidents[file],
              let name = incident.quarantineName,
              let expectedHash = incident.quarantineSHA256 else { return .failed }
        // The current incident's exact quarantine must exist and match — not
        // merely some same-prefix debris from a prior incident.
        guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name))) else {
            return .failed
        }
        let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard actualHash == expectedHash else { return .failed }

        poisonedIncidents[file] = nil
        let outcome = saveOutcome([], file: file)
        if outcome == .failed {
            poisonedIncidents[file] = incident  // fresh write failed — stay fail-closed
        }
        return outcome
    }

    /// Owner-only (0600): every persisted file is a copy of conversation text.
    private static let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
    /// Owner-only (0700) for the store directory, so quarantine/backup file
    /// names aren't enumerable by other local users (D54).
    private static let ownerOnlyDir: [FileAttributeKey: Any] = [.posixPermissions: 0o700]

    /// internal (not private): test seam. When set, permission application is
    /// simulated by this hook (keyed on path, returns success) instead of a real
    /// `setAttributes`, so a test can inject a chmod failure at a specific path.
    /// Process-global — reset it in setUp/tearDown under `testIsolationSemaphore`.
    static var applyPermissionsHookForTesting: ((String) -> Bool)?

    /// Applies POSIX permissions to `realPath`, but keys the test hook on
    /// `hookKey` — so an atomic write can chmod a temp file while a test still
    /// injects failure by the file's FINAL name. Returns whether it was set; a
    /// failure is surfaced (fail-visible), never swallowed.
    private static func applyPermissions(_ attrs: [FileAttributeKey: Any], realPath: String, hookKey: String) -> Bool {
        if let hook = applyPermissionsHookForTesting { return hook(hookKey) }
        do {
            try FileManager.default.setAttributes(attrs, ofItemAtPath: realPath)
            return true
        } catch {
            return false
        }
    }

    private static func applyPermissions(_ attrs: [FileAttributeKey: Any], path: String) -> Bool {
        applyPermissions(attrs, realPath: path, hookKey: path)
    }

    /// Atomic, owner-only durable write: writes to a sibling temp file, sets
    /// 0600 on it, then atomically renames it onto `path`. Permissions are
    /// established BEFORE the file is visible at its final name, so there is no
    /// window where the final path exists at the wrong mode — closing the
    /// write-succeeds-then-chmod-fails partial-commit gap. On any failure the
    /// temp is removed and `path` is left untouched. `hookKey` (the final name)
    /// lets a test inject a chmod failure.
    private static func atomicWrite(_ data: Data, to path: String, hookKey: String) -> Bool {
        let tmp = path + ".tmp-\(UUID().uuidString)"
        do {
            try data.write(to: URL(fileURLWithPath: tmp))
        } catch {
            return false
        }
        guard applyPermissions(ownerOnly, realPath: tmp, hookKey: hookKey) else {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
        // rename(2) atomically replaces the destination on the same filesystem
        // (same dir), handling both an existing and a non-existent target.
        let renamed = path.withCString { cPath in tmp.withCString { cTmp in rename(cTmp, cPath) } }
        if renamed != 0 {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
        return true
    }

    /// The three ways a load can end. `success` carries `dropped` — the count of
    /// individual entries that failed to decode (unknown/legacy shapes) and were
    /// skipped, so a single bad entry never sinks the whole array yet the loss is
    /// still surfaced. `corrupt` means the top-level JSON itself was unreadable;
    /// `recovered` is true when a `.bak` supplied the returned entries.
    enum LoadOutcome {
        case missing
        case success(entries: [NotificationEntry], dropped: Int, quarantine: String?)
        case corrupt(entries: [NotificationEntry], recovered: Bool, quarantine: String?)
    }

    /// The result of a two-copy commit. `committed` = both primary and backup
    /// durable. `committedBackupDegraded` = primary is durable but the backup
    /// couldn't be refreshed (redundancy lost, NOT a failed save — the append
    /// landed). `failed` = primary not committed; both copies remain at their
    /// prior state.
    enum CommitOutcome: Equatable { case committed, committedBackupDegraded, failed }

    /// Canonical durable save. Prefer this where the backup-degraded state must
    /// surface; `save` is the Bool-returning compatibility wrapper.
    static func saveOutcome(_ entries: [NotificationEntry], file: String) -> CommitOutcome {
        if productionAccessBlocked() { return .failed }
        if poisonedIncidents[file] != nil { return .failed }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        guard applyPermissions(ownerOnlyDir, path: dir) else {
            logger.error("PetLogStore dir permission set failed for \(file, privacy: .public); reporting save failure")
            return .failed
        }
        let path = (dir as NSString).appendingPathComponent(file)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return .failed }
        return commitTwoCopy(data, primaryPath: path)
    }

    /// Bool-returning compatibility wrapper (test-facing): true unless the
    /// primary commit itself failed. A `committedBackupDegraded` outcome still
    /// returns true because the primary IS durable — production callers use
    /// `saveOutcome` to also surface the degraded redundancy.
    @discardableResult
    static func save(_ entries: [NotificationEntry], file: String) -> Bool {
        saveOutcome(entries, file: file) != .failed
    }

    /// Two-copy durable commit via pending-temp promotion (F2). The committed
    /// `.bak` is NEVER touched until the primary commit succeeds:
    ///  1. stage the new data to a loader-ignored pending temp (0600),
    ///  2. atomically commit the PRIMARY,
    ///  3. only then promote the pending temp onto `.bak`.
    /// A primary failure leaves BOTH committed copies structurally untouched (we
    /// only ever cleaned up the pending temp). A promote failure means the
    /// primary is durable but the backup is stale — reported as
    /// `committedBackupDegraded`, never disguised as a failed save. So a later
    /// corrupt-primary recovery can never adopt an un-committed snapshot.
    private static func commitTwoCopy(_ data: Data, primaryPath path: String) -> CommitOutcome {
        let bakPath = path + ".bak"
        let pendingPath = bakPath + ".pending-\(UUID().uuidString)"

        // 1. Stage to pending (hookKey = bakPath so the existing bak-chmod test
        //    still injects here). A stage failure touches nothing committed.
        guard atomicWrite(data, to: pendingPath, hookKey: bakPath) else {
            logger.error("PetLogStore backup staging failed for \(path, privacy: .public); nothing committed, reporting save failure")
            return .failed
        }
        // 2. Commit the primary. On failure the committed .bak is untouched
        //    (we never wrote it) — just clean up the pending temp.
        guard atomicWrite(data, to: path, hookKey: path) else {
            logger.error("PetLogStore primary write failed for \(path, privacy: .public); discarding pending backup, reporting save failure")
            try? FileManager.default.removeItem(atPath: pendingPath)
            return .failed
        }
        // 3. Promote pending -> .bak (bare rename; mode travels with the file).
        let promoted = bakPath.withCString { cBak in pendingPath.withCString { cPending in rename(cPending, cBak) } }
        if promoted != 0 {
            logger.error("PetLogStore backup promote failed for \(path, privacy: .public); primary committed, backup redundancy degraded")
            try? FileManager.default.removeItem(atPath: pendingPath)
            return .committedBackupDegraded
        }
        return .committed
    }

    /// Converges EXISTING on-disk permissions to owner-only at load time — the
    /// store dir to 0700 and the primary + `.bak` to 0600 — so a load-only
    /// startup, or files written by an older 0644/0755 version, never leave
    /// conversation bytes readable or the directory enumerable by other local
    /// users. NEVER touches file CONTENTS. Returns false if any chmod of an
    /// existing item failed, so the caller can surface a durable security
    /// warning; the bytes are untouched regardless. Run before `loadOutcome`
    /// so the dir is already 0700 when a corrupt load writes a quarantine copy.
    @discardableResult
    static func convergePermissionsOnLoad(file: String) -> Bool {
        // D37 runtime guard: never chmod real files/dir from a test.
        if productionAccessBlocked() { return true }
        var ok = true
        if FileManager.default.fileExists(atPath: dir) {
            if !applyPermissions(ownerOnlyDir, path: dir) { ok = false }
        }
        let path = (dir as NSString).appendingPathComponent(file)
        for p in [path, path + ".bak"] where FileManager.default.fileExists(atPath: p) {
            if !applyPermissions(ownerOnly, path: p) { ok = false }
        }
        if !ok {
            logger.error("PetLogStore permission convergence failed on load for \(file, privacy: .public)")
        }
        return ok
    }

    /// Backward-compatible convenience for callers that only need the entries.
    /// Prefer `loadOutcome` where the missing/corrupt distinction matters.
    static func load(file: String) -> [NotificationEntry] {
        switch loadOutcome(file: file) {
        case .missing: return []
        case let .success(entries, _, _): return entries
        case let .corrupt(entries, _, _): return entries
        }
    }

    static func loadOutcome(file: String) -> LoadOutcome {
        // D37 runtime guard: never read real data from a test, however `dir` was
        // overridden. Report missing rather than touching the production path.
        if productionAccessBlocked() { return .missing }
        let path = (dir as NSString).appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: path) else { return .missing }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            // Exists but unreadable — treat as corrupt and hold writes.
            return handleCorrupt(file: file, path: path, data: nil)
        }
        if let (entries, dropped) = decodeEntries(data) {
            // Partial decode is still silent loss in miniature: the next save
            // rewrites without the dropped entries, so preserve a quarantine
            // copy of the original first. Writes stay allowed (recovery of the
            // good entries succeeded — do NOT poison).
            var quarantineName: String? = nil
            if dropped > 0 {
                quarantineName = quarantine(path: path, data: data)?.name
                if quarantineName != nil {
                    logger.error("PetLogStore dropped \(dropped, privacy: .public) undecodable entries loading \(file, privacy: .public); original quarantined")
                } else {
                    // No safe copy of the original — hold writes fail-closed so
                    // the next save can't drop the bad entry by overwriting it.
                    poisonedIncidents[file] = PoisonIncident(reason: "partialDropQuarantineFailed", quarantineName: nil, quarantineSHA256: nil)
                    logger.error("PetLogStore dropped \(dropped, privacy: .public) undecodable entries loading \(file, privacy: .public); quarantine failed, writes held fail-closed")
                }
            }
            return .success(entries: entries, dropped: dropped, quarantine: quarantineName)
        }
        // Top-level JSON is not even a decodable array — genuine corruption.
        return handleCorrupt(file: file, path: path, data: data)
    }

    /// Per-entry resilient decode: returns nil only when the top-level value is
    /// not a JSON array of objects at all. A single element that fails to decode
    /// is dropped (counted), not fatal.
    private static func decodeEntries(_ data: Data) -> (entries: [NotificationEntry], dropped: Int)? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let wrapped = try? decoder.decode([FailableEntry].self, from: data) else { return nil }
        let entries = wrapped.compactMap(\.value)
        return (entries, wrapped.count - entries.count)
    }

    private static func handleCorrupt(file: String, path: String, data: Data?) -> LoadOutcome {
        // Preserve the corrupt original first (copy, never move). If we cannot —
        // disk full, permission, name collision — there is NO safe copy, so
        // poison and refuse writes: the next append must not overwrite the
        // un-preserved original.
        guard let quarantined = quarantine(path: path, data: data) else {
            poisonedIncidents[file] = PoisonIncident(reason: "corruptQuarantineFailed", quarantineName: nil, quarantineSHA256: nil)
            logger.error("PetLogStore corrupt load for \(file, privacy: .public); quarantine failed, writes held fail-closed")
            return .corrupt(entries: [], recovered: false, quarantine: nil)
        }
        let quarantineName = quarantined.name

        // Recover ONLY from a fully-decodable backup. A partially-corrupt `.bak`
        // (dropped > 0) is not a trustworthy last-known-good — reject it rather
        // than silently adopting the salvageable subset.
        if let bakData = try? Data(contentsOf: URL(fileURLWithPath: path + ".bak")),
           let (entries, dropped) = decodeEntries(bakData), dropped == 0 {
            // Body-free provenance: entry count + a hash of the recovered bytes
            // (never any conversation text) so a recovery is auditable.
            let hash = SHA256.hash(data: bakData).map { String(format: "%02x", $0) }.joined()
            logger.error("PetLogStore recovered \(entries.count, privacy: .public) entries from backup for \(file, privacy: .public) after corrupt load, sha256=\(hash, privacy: .public)")
            return .corrupt(entries: entries, recovered: true, quarantine: quarantineName)
        }
        // Unrecoverable: empty start, and hold writes fail-closed so the
        // quarantined original remains the sole surviving copy. Record the
        // incident with its exact quarantine provenance so resolve can verify it.
        poisonedIncidents[file] = PoisonIncident(reason: "corruptNoBackup",
                                                 quarantineName: quarantined.name,
                                                 quarantineSHA256: quarantined.sha256)
        logger.error("PetLogStore corrupt load for \(file, privacy: .public), no usable backup; writes held fail-closed")
        return .corrupt(entries: [], recovered: false, quarantine: quarantineName)
    }

    /// Copies the original bytes to a timestamped, owner-only quarantine file in
    /// the same directory. The name carries a readable timestamp PLUS a UUID, and
    /// the file is created with `O_EXCL` at 0600 — so two quarantines within the
    /// same second (re-entrant load, rapid restart, partial-decode re-load) can
    /// never collide and overwrite or fail-poison each other (D103). Returns the
    /// file NAME and a SHA-256 of the preserved bytes on success, nil on failure
    /// — a failure means the original could not be preserved and the caller must
    /// fail closed rather than allow a later overwrite.
    private static func quarantine(path: String, data: Data?) -> (name: String, sha256: String)? {
        guard let bytes = data ?? (try? Data(contentsOf: URL(fileURLWithPath: path))) else { return nil }
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let base = ((path as NSString).lastPathComponent) + ".corrupt-\(quarantineTimestamp())"
        for _ in 0..<3 {
            let name = base + "-\(UUID().uuidString)"
            let full = (dir as NSString).appendingPathComponent(name)
            let fd = full.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
            if fd < 0 { continue }  // EEXIST (astronomically unlikely) or error — retry with a fresh UUID
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: bytes)
                try handle.close()
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(atPath: full)
                continue
            }
            return (name, sha)
        }
        return nil
    }

    private static func quarantineTimestamp() -> String {
        // Colon-free (Finder renders ':' as '/'): 2026-08-09T12-34-56Z.
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")
        fmt.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return fmt.string(from: Date())
    }

    // MARK: Durable recovery warnings (D39)

    static let recoveryWarningsFile = "recovery-warnings.json"

    /// Loads the durable recovery warnings persisted from prior launches, with
    /// the same last-known-good `.bak` resilience as the main store. `degraded`
    /// is true only when something WAS persisted but neither the primary nor the
    /// backup can be decoded — a genuine loss of durable warning state that the
    /// caller must surface (never silently swallowed to []). This file is
    /// bookkeeping, never conversation data — it must not recurse the
    /// poison/quarantine machinery onto itself.
    static func loadRecoveryWarnings() -> (warnings: [PetLogRecoveryWarning], degraded: Bool, permissionsInsecure: Bool) {
        if productionAccessBlocked() { return ([], false, false) }
        // Tighten the warnings store's own perms (dir 0700, primary/.bak 0600)
        // before reading — best-effort on content, but the failure is NO LONGER
        // discarded (D100): it is returned so the caller surfaces a typed status.
        // Because this re-checks perms every load, a still-insecure store
        // re-derives the same status next launch until it is actually repaired.
        let permissionsInsecure = !convergePermissionsOnLoad(file: recoveryWarningsFile)
        let path = (dir as NSString).appendingPathComponent(recoveryWarningsFile)
        let bakPath = path + ".bak"
        if let warnings = decodeRecoveryWarnings(path) { return (warnings, false, permissionsInsecure) }
        let primaryExisted = FileManager.default.fileExists(atPath: path)
        if let warnings = decodeRecoveryWarnings(bakPath) {
            if primaryExisted {
                logger.error("PetLogStore recovery-warnings primary corrupt; recovered from backup")
            }
            return (warnings, false, permissionsInsecure)
        }
        if primaryExisted || FileManager.default.fileExists(atPath: bakPath) {
            logger.error("PetLogStore recovery-warnings primary+backup both unreadable; durable warning state lost")
            return ([], true, permissionsInsecure)
        }
        return ([], false, permissionsInsecure)  // fresh — nothing persisted yet
    }

    private static func decodeRecoveryWarnings(_ path: String) -> [PetLogRecoveryWarning]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([PetLogRecoveryWarning].self, from: data)
    }

    /// Persists the warning set via the same two-copy pending-temp commit as the
    /// main store, returning the full outcome so the model can distinguish a
    /// durable-but-redundancy-degraded write from a failure.
    static func saveRecoveryWarnings(_ warnings: [PetLogRecoveryWarning]) -> CommitOutcome {
        if productionAccessBlocked() { return .failed }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        guard applyPermissions(ownerOnlyDir, path: dir) else { return .failed }
        let path = (dir as NSString).appendingPathComponent(recoveryWarningsFile)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(warnings) else { return .failed }
        return commitTwoCopy(data, primaryPath: path)
    }
}

/// A durable, user-facing warning that persisted history could not be fully
/// read at load — either whole-file corruption or a partial drop of undecodable
/// entries. Body-free: it names the file, the drop count, and the quarantine
/// copy, never any conversation text. Persisted until the user acknowledges it.
struct PetLogRecoveryWarning: Codable, Equatable {
    let file: String
    /// "corrupt" (whole file unreadable) or "partialDrop" (some entries skipped).
    /// A String, not an enum, so an unknown future value never fails decode.
    let kind: String
    let droppedCount: Int
    /// Quarantine file name preserving the original bytes, nil if the copy could
    /// not be created (in which case writes are held fail-closed).
    let quarantine: String?
    let detectedAt: Date
}

/// Decodes a `NotificationEntry` without failing the enclosing array — one
/// unknown/legacy element decodes to `value == nil` instead of throwing, so a
/// single bad entry can't sink the whole history. See `PetLogStore.loadOutcome`.
private struct FailableEntry: Decodable {
    let value: NotificationEntry?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(NotificationEntry.self)
    }
}
