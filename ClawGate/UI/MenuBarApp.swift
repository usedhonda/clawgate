import AppKit
import Combine
import SwiftUI

enum MenuBarPanelRevealPolicy {
    static func shouldCloseVisiblePanel(
        isVisible: Bool,
        isKeyWindow: Bool
    ) -> Bool {
        isVisible && isKeyWindow
    }
}

private extension NSColor {
    /// Bright light-gray for default log text — always readable on a dark panel background.
    static let logDefault = NSColor(white: 0.82, alpha: 1.0)
    /// Dimmer gray for "no logs" placeholder text.
    static let logDim = NSColor(white: 0.55, alpha: 1.0)
}

final class MenuBarAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum GhosttyAnchorSide {
        case right
        case left
    }

    private var statusItem: NSStatusItem?
    private var mainPanel: NSPanel?
    private var mainPanelHost: NSHostingController<MainPanelView>?
    private var meetingWindow: NSWindow?
    private var refreshTimer: Timer?
    private var ghosttyFollowTimer: DispatchSourceTimer?
    private var lastGhosttyFrame: CGRect?
    private var isGhosttySnapped = false
    private var isTprojSnapped: Bool = false
    private var lastTprojFrame: CGRect?
    private var tprojDetachCooldownUntil: Date?
    private var ghosttyDetachCooldownUntil: Date?
    private var ghosttyAnchorSide: GhosttyAnchorSide = .right
    private var ghosttyLastDebugLogAt: Date = .distantPast
    private var suspendDriftDetection = false
    private var driftWatchdogGeneration: UInt64 = 0

    // Snap constants (Tproj parity)
    private let snapThreshold: CGFloat = 12
    private let snapGap: CGFloat = 2
    private let snapDetachThreshold: CGFloat = 24   // snapThreshold * 2
    private let snapDetachCooldown: TimeInterval = 0.4
    private let snapYAlignThreshold: CGFloat = 100

    private var isCollapsed = false
    private var normalPanelWidth: CGFloat = 242
    private var normalPanelOrigin: NSPoint = .zero
    private static let collapsedWidth: CGFloat = 14
    private var activationObserver: NSObjectProtocol?
    private var petVisibilityObserver: AnyCancellable?
    private var meetingAutoCreator: MeetingAutoCreator?
    private var minutesResumer: MeetingMinutesResumer?
    private var meetingAutoCreatorObserver: AnyCancellable?
    private var didTeardown = false
    /// Held for the process's life: a cancelled/deallocated signal source stops
    /// delivering. See `installTerminationSignalHandler`.
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?
    private var lastAppliedPanelLevel: NSWindow.Level?
    private let mainPanelLogLimit = 30
    private lazy var timelineLoader = MainPanelTimelineLoader(limit: mainPanelLogLimit, transform: Self.timelineLines)
    private let ghosttyBundleID = "com.mitchellh.ghostty"

    private let modeOrder: [String] = ["ignore", "observe", "auto", "autonomous"]

    private let runtime: AppRuntime
    private let statsCollector: StatsCollector
    private let opsLogStore: OpsLogStore
    private let settingsModel: SettingsModel
    private let panelModel = MainPanelModel()
    private let petModel = PetModel()
    private var petWindowController: PetWindowController?

    init(runtime: AppRuntime, statsCollector: StatsCollector, opsLogStore: OpsLogStore) {
        self.runtime = runtime
        self.statsCollector = statsCollector
        self.opsLogStore = opsLogStore
        self.settingsModel = SettingsModel(configStore: runtime.configStore)
        super.init()
    }

    deinit {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await MeetingMinutesHubPublisher.shared.start() }
        let defaults = UserDefaults.standard
        let savedPosition = (defaults.object(forKey: MenuBarStatusItemPlacement.positionKey) as? NSNumber)
            ?? (defaults.object(forKey: MenuBarStatusItemPlacement.savedPositionKey) as? NSNumber)
            ?? (defaults.object(forKey: "NSStatusItem Preferred Position Item-0") as? NSNumber)
        let screen = NSScreen.screens.first
        let rightSideWidth = screen?.auxiliaryTopRightArea?.width ?? (screen?.frame.width ?? 0) / 2
        defaults.set(MenuBarStatusItemPlacement.preferredPosition(
            savedPosition: savedPosition?.doubleValue,
            rightSideWidth: Double(rightSideWidth)
        ), forKey: MenuBarStatusItemPlacement.positionKey)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.autosaveName = MenuBarStatusItemPlacement.autosaveName
        updateStatusIcon()
        configureStatusButton()
        configureMainPanel()
        startWindowLevelObserver()

        installTerminationSignalHandler()

        runtime.startServer()
        refreshSessionsMenu(sessions: runtime.allCCSessions())
        refreshStatsAndTimeline()
        startRefreshTimer()

        // Start pet character.
        // Honor persisted isVisible so that turning the avatar off in Settings
        // survives app restarts. Pet bookkeeping (start()) still runs so that
        // toggling the avatar back on works without a restart.
        petWindowController = PetWindowController(model: petModel)
        petModel.start()
        wireMeetingMinutes()
        petWindowController?.refreshMaximizedWindowSuppression()
        if petModel.isVisible {
            petWindowController?.show()
        }
        // React to Settings toggle at runtime so users can hide/show the pet
        // without restarting the app.
        petVisibilityObserver = petModel.$isVisible
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self else { return }
                if visible {
                    self.petWindowController?.show()
                } else {
                    self.petWindowController?.hide()
                }
            }
        #if DEBUG
        NativeInputFixture.presentIfRequested()
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        performTeardown()
    }

    /// Turn SIGTERM into a real quit.
    ///
    /// AppKit only runs `applicationWillTerminate` for `NSApplication.terminate`
    /// — the Quit menu, an Apple event, logout. A plain `pkill` sends SIGTERM,
    /// whose default disposition kills the process outright, so none of the
    /// teardown ran and the Gateway sockets were dropped without a close frame.
    /// Every deploy restart in this repo goes through `pkill`, which is why the
    /// Gateway never saw an intentional close from this Mac even once in a day.
    ///
    /// The handler runs on the main queue via `DispatchSource`, not in signal
    /// context, so calling AppKit from it is legitimate. `SIG_IGN` first, or the
    /// default disposition kills us before the source ever fires. If teardown
    /// takes too long the restart script escalates to SIGKILL after 5s, which is
    /// the old behaviour — this can only improve on it.
    private func installTerminationSignalHandler() {
        for (sig, keep) in [(SIGTERM, true), (SIGINT, false)] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.performTeardown()
                NSApplication.shared.terminate(nil)
            }
            source.resume()
            if keep { sigtermSource = source } else { sigintSource = source }
        }
    }

    private func configureStatusButton() {
        guard let button = statusItem?.button else { return }
        button.target = self
        button.action = #selector(toggleMainPanel(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func showStatusItemMenu() {
        let menu = NSMenu()
        let openPanel = NSMenuItem(title: "Open Main Panel", action: #selector(openMainPanelFromMenu), keyEquivalent: "")
        openPanel.target = self
        menu.addItem(openPanel)
        menu.addItem(NSMenuItem.separator())

        // Ambient Context Stream controls (client-only). The menu bar must let
        // the user stop/resume capture at any moment — a hard privacy requirement.
        if let ambient = runtime.ambient() {
            let snap = ambient.snapshot()
            // One plain status line for the three real states the user cares
            // about: Off / Recording / Paused. The raw capture+stream axes
            // ("capture=idle stream=off") were jargon and showed a nonsensical
            // "Resume" when nothing was paused.
            // One line: the icon is the status (🔴 recording / ⚪️ not), the
            // verb is the action, the click toggles. No separate status row.
            if snap.streaming {
                menu.addItem(withTitle: "🔴 Stop Recording", action: #selector(ambientStopStream), keyEquivalent: "")
            } else {
                menu.addItem(withTitle: "⚪️ Start Recording", action: #selector(ambientStartStream), keyEquivalent: "")
            }
            menu.addItem(NSMenuItem.separator())
            // Meetings in a room: Chrome cannot see those, so they are marked by
            // hand. A Meet call marks itself and needs no menu item.
            if ambient.openMeeting() != nil {
                menu.addItem(withTitle: "⏹ 会議を終える", action: #selector(meetingEnd), keyEquivalent: "")
            } else {
                menu.addItem(withTitle: "📝 会議を記録する", action: #selector(meetingStart), keyEquivalent: "")
            }
            menu.addItem(withTitle: "📋 議事録を開く", action: #selector(meetingOpenMinutes), keyEquivalent: "")
            menu.addItem(NSMenuItem.separator())
            let microphoneItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
            let microphoneMenu = NSMenu()
            let selectedUID = ambient.selectedMicDeviceUID
            let defaultMicName = MicrophoneDeviceService.resolveSystemDefaultInputDeviceName()
            let defaultItem = NSMenuItem(
                title: MicrophoneDeviceService.systemDefaultMenuTitle(for: defaultMicName),
                action: #selector(ambientSelectMicrophone(_:)),
                keyEquivalent: ""
            )
            defaultItem.target = self
            defaultItem.state = selectedUID == nil ? .on : .off
            microphoneMenu.addItem(defaultItem)
            for device in ambient.availableMicDevices() {
                let item = NSMenuItem(title: device.name, action: #selector(ambientSelectMicrophone(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device.uid
                item.state = selectedUID == device.uid ? .on : .off
                microphoneMenu.addItem(item)
            }
            microphoneItem.submenu = microphoneMenu
            menu.addItem(microphoneItem)
            menu.addItem(NSMenuItem.separator())
        }

        menu.addItem(withTitle: "Quit ClawGate", action: #selector(quit), keyEquivalent: "q")
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        // Clear menu so left-click goes back to toggle action
        DispatchQueue.main.async { [weak self] in
            self?.statusItem?.menu = nil
        }
    }

    /// Minutes are written after a call ends. The wait covers the last chunk:
    /// a chunk is up to 30s of audio and is only transcribed once it closes, so
    /// asking any sooner would read a meeting that is still being written down.
    private static let minutesAfterCallSeconds: TimeInterval = 90

    private func wireMeetingMinutes() {
        guard let ambient = runtime.ambient() else { return }
        petModel.startMeetingSources()
        petModel.meetingTranscriptProvider = { [weak ambient] record in
            ambient?.meetingTranscript(record) ?? []
        }
        let audioHub = runtime.audioHub()
        petModel.archivedMeetingCreator = { start, end, title, candidate, existingRecord, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try MeetingBackfill(audioHubRuntime: audioHub).createMeeting(start: start, end: end,
                                                                          title: title, candidate: candidate, existingRecord: existingRecord) }
                DispatchQueue.main.async { completion(result) }
            }
        }
        petModel.onOpenMinutesWindow = { [weak self] in self?.meetingOpenMinutes() }
        let autoCreator = MeetingAutoCreator(
            isRecordingMeeting: { [weak ambient] in ambient?.openMeeting() != nil },
            create: { [weak self] plan, completion in
                guard let self else { return completion(false) }
                self.petModel.createArchivedMeeting(start: plan.start, end: plan.end, title: plan.candidate.title,
                                                    candidate: plan.candidate) { [weak self] result in
                    guard case .success(let record) = result else { return completion(false) }
                    self?.petModel.requestMinutes(for: record, markUserRequested: false)
                    completion(true)
                }
            })
        meetingAutoCreator = autoCreator
        // A refresh republishes the list once per event while it attaches
        // Google material; wait for it to settle so those records exist first.
        meetingAutoCreatorObserver = petModel.$meetingCandidates
            .debounce(for: .seconds(15), scheduler: DispatchQueue.main)
            .sink { autoCreator.consider($0) }
        let resumer = MeetingMinutesResumer(
            activeIDs: { [weak self] in self?.petModel.minutesWorkspaceSidebarContext().activeOverviewIDs ?? [] },
            resume: { [weak self] in self?.petModel.requestMinutes(for: $0, markUserRequested: false) })
        minutesResumer = resumer
        resumer.start()
        ambient.onMinutesRequested = { [weak self] record, resume in
            DispatchQueue.main.async {
                if resume { self?.petModel.resumeMinutes(for: record) }
                else { self?.petModel.regenerateMinutes(for: record) }
            }
        }
        ambient.onMeetingEnded = { [weak self] record in
            // Called on the ambient state queue; the model is main-only.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.minutesAfterCallSeconds) {
                guard let self, let fresh = MeetingStore().load(id: record.id) else { return }
                self.petModel.requestMinutes(for: fresh, markUserRequested: false)
            }
        }
    }

    @objc private func meetingStart() {
        // Recording a meeting is pointless while the stream is off, so start it.
        if runtime.ambient()?.snapshot().streaming == false {
            runtime.ambient()?.startStream { _ in }
        }
        runtime.ambient()?.startManualMeeting()
    }

    @objc private func meetingEnd() { runtime.ambient()?.endManualMeeting() }

    @objc func meetingOpenMinutes() {
        if meetingWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: true
            )
            window.title = "議事録"
            window.contentViewController = NSHostingController(rootView: MeetingWorkspaceView(model: petModel))
            window.minSize = NSSize(width: 900, height: 560)
            // The hosting controller shrinks the window to the view's ideal
            // size; restore the intended one before any saved frame applies.
            window.setContentSize(NSSize(width: 1180, height: 780))
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("ClawGateMeetingWorkspace")
            if !window.setFrameUsingName("ClawGateMeetingWorkspace") { window.center() }
            meetingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        meetingWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainPanel(nil)
        return false
    }

    @objc func openMainPanelFromMenu() {
        showMainPanel(nil)
    }

    @objc private func ambientStartStream() {
        runtime.ambient()?.startStream { [weak self] result in
            if case .failure(let err) = result {
                DispatchQueue.main.async { self?.presentAmbientError("\(err)") }
            }
        }
    }

    @objc private func ambientStopStream() { runtime.ambient()?.stopStream() }

    @objc private func ambientPauseCapture() { runtime.ambient()?.pauseCapture() }

    @objc private func ambientSelectMicrophone(_ sender: NSMenuItem) {
        runtime.ambient()?.selectMicDevice(uid: sender.representedObject as? String)
    }

    @objc private func ambientResumeCapture() {
        runtime.ambient()?.resumeCapture { [weak self] result in
            if case .failure(let err) = result {
                DispatchQueue.main.async { self?.presentAmbientError("\(err)") }
            }
        }
    }

    private func presentAmbientError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Ambient Context Stream"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func configureMainPanel() {
        let view = MainPanelView(
            settingsModel: settingsModel,
            panelModel: panelModel,
            petModel: petModel,
            modeOrder: modeOrder,
            onSetSessionMode: { [weak self] sessionType, project, mode in
                self?.setSessionMode(sessionType: sessionType, project: project, next: mode)
            },
            onToggleCollapse: { [weak self] in
                self?.toggleCollapse()
            },
            logLimit: mainPanelLogLimit
        )
        let host = NSHostingController(rootView: view)
        mainPanelHost = host

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 242, height: 424),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow
        panel.backgroundColor = PanelTheme.backgroundNSColor
        panel.isOpaque = false
        panel.contentViewController = host
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 200, height: 300)
        panel.maxSize = NSSize(width: 700, height: 1400)

        // Restore saved width only; position is determined at open time
        if let rect = Self.loadSavedFrame(), rect.width >= panel.minSize.width {
            normalPanelWidth = rect.width
        }

        mainPanel = panel
        startFrameObserver(panel)
        applyMainPanelLevel(frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    private func startFrameObserver(_ panel: NSPanel) {
        panel.delegate = self
    }

    private static let frameFile: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/clawgate", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("panel-frame.txt")
    }()

    private func saveCurrentFrame() {
        guard let panel = mainPanel, !isCollapsed, !isGhosttySnapped else { return }
        let frame = panel.frame
        guard frame.width >= panel.minSize.width else { return }
        try? NSStringFromRect(frame).write(to: Self.frameFile, atomically: true, encoding: .utf8)
    }

    private static func loadSavedFrame() -> NSRect? {
        guard let str = try? String(contentsOf: frameFile, encoding: .utf8) else { return nil }
        let rect = NSRectFromString(str)
        guard rect.width > 0 && rect.height > 0 else { return nil }
        return rect
    }

    private func startWindowLevelObserver() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.applyMainPanelLevel(frontmostBundleID: app?.bundleIdentifier)
            self?.petWindowController?.refreshMaximizedWindowSuppression()
        }
        applyMainPanelLevel(frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    private func applyMainPanelLevel(frontmostBundleID: String?) {
        guard let panel = mainPanel else { return }
        let desiredLevel: NSWindow.Level = (frontmostBundleID == ghosttyBundleID) ? .floating : .normal
        guard desiredLevel != lastAppliedPanelLevel else { return }
        panel.level = desiredLevel
        panel.isFloatingPanel = (desiredLevel == .floating)
        lastAppliedPanelLevel = desiredLevel
    }

    private func fitPanelToContent(_ panel: NSPanel) {
        guard let host = mainPanelHost else { return }
        host.view.layoutSubtreeIfNeeded()
        let fitting = host.view.fittingSize

        let w = min(max(fitting.width, panel.minSize.width), panel.maxSize.width)

        let screenMaxH: CGFloat
        if let screen = NSScreen.main {
            screenMaxH = screen.visibleFrame.height - 28
        } else {
            screenMaxH = panel.maxSize.height
        }
        // 580: enough to show QR code section when switching to Config tab
        let minH = max(panel.minSize.height, 580)
        let h = min(max(fitting.height, minH), min(panel.maxSize.height, screenMaxH))

        panel.setContentSize(NSSize(width: w, height: h))
    }

    private func capabilityRoleLabel() -> String {
        let cfg = runtime.configStore.load()
        return "line=\(cfg.lineEnabled) tmux=true remote=true"
    }

    @objc private func toggleMainPanel(_ sender: Any?) {
        // Left-click opens the status menu; right-click reveals the main panel.
        if sender != nil, let event = NSApp.currentEvent, event.type == .leftMouseUp {
            showStatusItemMenu()
            return
        }

        guard let panel = mainPanel else { return }

        if MenuBarPanelRevealPolicy.shouldCloseVisiblePanel(
            isVisible: panel.isVisible,
            isKeyWindow: panel.isKeyWindow
        ) {
            closeMainPanel(sender)
            return
        }

        showMainPanel(sender)
    }

    private func showMainPanel(_ sender: Any?) {
        guard let panel = mainPanel else { return }
        NSApp.activate(ignoringOtherApps: true)

        if panel.isVisible {
            panel.makeKeyAndOrderFront(sender)
            petWindowController?.bringChatToFrontIfVisible()
            return
        }

        // Menu bar icon open should always start from expanded mode.
        prepareExpandedPanelForOpen(panel)
        settingsModel.reload()
        refreshSessionsMenu(sessions: runtime.allCCSessions())
        refreshStatsAndTimeline()

        // tproj running → snap directly below tproj and match its live width.
        if let tprojFrame = findTprojFrame() {
            let height = Self.loadSavedFrame().map(\.height) ?? panel.frame.height
            let clampedHeight = min(max(height, panel.minSize.height), panel.maxSize.height)
            let targetWidth = min(max(tprojFrame.width, panel.minSize.width), panel.maxSize.width)
            let origin = CGPoint(x: tprojFrame.minX, y: tprojFrame.minY - clampedHeight)
            let clamped = clampPanelOrigin(origin, panelSize: CGSize(width: targetWidth, height: clampedHeight))
            panel.setFrame(NSRect(origin: clamped, size: CGSize(width: targetWidth, height: clampedHeight)), display: true)
            isTprojSnapped = true
            lastTprojFrame = tprojFrame
            tprojDetachCooldownUntil = nil
            isGhosttySnapped = false
            lastGhosttyFrame = nil
            ghosttyDetachCooldownUntil = nil
            logGhosttyFollow("opened below tproj origin=\(clamped) size=\(targetWidth)x\(clampedHeight)")
        } else if let ghosttyFrame = findGhosttyFrame() {
            // Restore saved width if available
            if let saved = Self.loadSavedFrame(), saved.width >= panel.minSize.width {
                normalPanelWidth = saved.width
                var frame = panel.frame
                frame.size.width = normalPanelWidth
                panel.setFrame(frame, display: false)
            }
            let placement = ghosttyAnchoredOrigin(for: ghosttyFrame, panelSize: panel.frame.size, preferredSide: nil)
            panel.setFrameOrigin(placement.origin)
            ghosttyAnchorSide = placement.side
            isGhosttySnapped = true
            ghosttyDetachCooldownUntil = nil
            lastGhosttyFrame = ghosttyFrame
            logGhosttyFollow("opened near Ghostty origin=\(placement.origin) side=\(placement.side)")
        } else if let saved = Self.loadSavedFrame(),
                  saved.width >= panel.minSize.width, saved.height >= panel.minSize.height,
                  NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            panel.setFrame(saved, display: true)
            normalPanelWidth = saved.width
        } else {
            fitPanelToContent(panel)
            positionPanelBelowStatusItem(panel)
        }

        startGhosttyFollow()
        updateGhosttyFollowInterval()
        applyMainPanelLevel(frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        panel.makeKeyAndOrderFront(nil)
        // Keep settings close/reveal behavior unchanged: only revive chat when it is already visible.
        petWindowController?.bringChatToFrontIfVisible()
    }

    private func prepareExpandedPanelForOpen(_ panel: NSPanel) {
        guard isCollapsed else { return }

        isCollapsed = false
        panelModel.isCollapsed = false
        isCollapseAnimating = false
        suspendDriftDetection = false

        panel.minSize = NSSize(width: 200, height: panel.minSize.height)
        setTrafficLightsHidden(false)
        panel.isMovable = true
        panel.isMovableByWindowBackground = true

        let targetWidth = min(max(normalPanelWidth, panel.minSize.width), panel.maxSize.width)
        if abs(panel.frame.width - targetWidth) > 0.5 {
            var frame = panel.frame
            frame.size.width = targetWidth
            panel.setFrame(frame, display: false)
        }
    }

    private func shouldDebugGhosttyFollow() -> Bool {
        runtime.configStore.load().debugLogging
    }

    private func logGhosttyFollow(_ message: String, level: String = "debug") {
        guard shouldDebugGhosttyFollow() else { return }
        let role = capabilityRoleLabel()
        opsLogStore.append(
            level: level,
            event: "ghostty_follow",
            role: role,
            script: "clawgate.app",
            message: message
        )
    }

    private func logGhosttyFollowThrottled(_ message: String, level: String = "debug", minInterval: TimeInterval = 1.0) {
        guard shouldDebugGhosttyFollow() else { return }
        let now = Date()
        guard now.timeIntervalSince(ghosttyLastDebugLogAt) >= minInterval else { return }
        ghosttyLastDebugLogAt = now
        logGhosttyFollow(message, level: level)
    }

    private func visibleArea(for frame: CGRect) -> CGFloat {
        NSScreen.screens.reduce(CGFloat.zero) { partial, screen in
            let intersection = frame.intersection(screen.visibleFrame)
            if intersection.isNull || intersection.isEmpty {
                return partial
            }
            return partial + (intersection.width * intersection.height)
        }
    }

    private func appKitFrameFromCGWindowBounds(_ cgFrame: CGRect) -> CGRect {
        let globalTop = NSScreen.screens.map(\.frame.maxY).max() ?? cgFrame.maxY
        let appKitY = globalTop - cgFrame.minY - cgFrame.height
        return CGRect(x: cgFrame.minX, y: appKitY, width: cgFrame.width, height: cgFrame.height)
    }

    /// Returns the AppKit-coordinate frame of tproj's main panel (the ~242x585
    /// window, not the large Ghostty underlay). Used at panel-open time to snap
    /// ClawGate directly below tproj in the shared Ghostty column.
    ///
    /// Detection is by `kCGWindowOwnerName == "tproj"` rather than bundle ID
    /// because dev builds run the raw `.build/.../tproj` binary, which has no
    /// CFBundleIdentifier. The size filter discards tproj's PaneBackgroundUnderlay
    /// window (same PID, but much larger, covering Ghostty).
    private func findTprojFrame() -> CGRect? {
        guard let windowInfo = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements, .optionOnScreenOnly],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for info in windowInfo {
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard ownerName == "tproj" else { continue }
            // No layer filter: tproj's main panel sits at floating level (3)
            // when Ghostty is frontmost, while its Ghostty-underlay window
            // sits at layer 0. Size filter alone is enough to pick the panel
            // and exclude the ~1444pt-wide underlay.
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgFrame = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            guard cgFrame.width >= 100, cgFrame.width <= 700,
                  cgFrame.height >= 200 else {
                continue
            }
            return appKitFrameFromCGWindowBounds(cgFrame)
        }
        return nil
    }

    private func findGhosttyFrame() -> CGRect? {
        guard
            let windowInfo = CGWindowListCopyWindowInfo(
                [.excludeDesktopElements, .optionOnScreenOnly],
                kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return nil
        }

        let minWindowDimension: CGFloat = 40
        var bestFrame: CGRect?
        var bestVisibleArea: CGFloat = 0

        for info in windowInfo {
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let ownerLower = ownerName.lowercased()
            let ownerMatches = ownerLower.contains("ghostty")

            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber).map { pid_t($0.intValue) }
            let bundleID = ownerPID.flatMap { pid in
                NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased()
            }
            let bundleMatches = bundleID?.contains("ghostty") ?? false

            guard ownerMatches || bundleMatches else {
                continue
            }

            let layerValue = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layerValue == 0 else { continue }

            guard
                let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                let cgFrame = CGRect(dictionaryRepresentation: boundsDict)
            else {
                continue
            }
            let convertedFrame = appKitFrameFromCGWindowBounds(cgFrame)
            let rawVisibleArea = visibleArea(for: cgFrame)
            let convertedVisibleArea = visibleArea(for: convertedFrame)
            let frame: CGRect
            let visibleArea: CGFloat
            if convertedVisibleArea >= rawVisibleArea {
                frame = convertedFrame
                visibleArea = convertedVisibleArea
            } else {
                frame = cgFrame
                visibleArea = rawVisibleArea
            }

            guard
                frame.width >= minWindowDimension,
                frame.height >= minWindowDimension
            else {
                continue
            }

            guard visibleArea > 0 else { continue }
            if visibleArea > bestVisibleArea {
                bestVisibleArea = visibleArea
                bestFrame = frame
            }
        }

        if let bestFrame {
            logGhosttyFollowThrottled(
                "Ghostty frame detected frame=\(bestFrame.integral) visibleArea=\(Int(bestVisibleArea))",
                minInterval: 0.8
            )
        } else {
            logGhosttyFollowThrottled(
                "Ghostty frame not detected (window scan returned no eligible frame)",
                level: "warning",
                minInterval: 1.5
            )
        }

        return bestFrame
    }

    private func visibleUnionFrame() -> CGRect? {
        let frames = NSScreen.screens.map(\.visibleFrame)
        guard var union = frames.first else { return nil }
        for frame in frames.dropFirst() { union = union.union(frame) }
        return union
    }

    private func clampPanelOrigin(_ origin: CGPoint, panelSize: CGSize, margin: CGFloat = 8) -> CGPoint {
        guard let union = visibleUnionFrame() else { return origin }
        let maxX = max(union.minX, union.maxX - panelSize.width - margin)
        let maxY = max(union.minY, union.maxY - panelSize.height - margin)
        return CGPoint(
            x: min(max(origin.x, union.minX + margin), maxX),
            y: min(max(origin.y, union.minY + margin), maxY)
        )
    }

    private func ghosttyAnchoredOrigin(
        for ghosttyFrame: CGRect,
        panelSize: CGSize,
        preferredSide: GhosttyAnchorSide?
    ) -> (origin: CGPoint, side: GhosttyAnchorSide) {
        let gap = snapGap
        let candidateScreen = NSScreen.screens.first(where: { $0.frame.intersects(ghosttyFrame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = candidateScreen?.visibleFrame

        let rightX = ghosttyFrame.maxX + gap
        let leftX = ghosttyFrame.minX - panelSize.width - gap
        let y = ghosttyFrame.maxY - panelSize.height  // always top-align

        let fitsRight = visibleFrame.map { rightX + panelSize.width <= $0.maxX - 0.5 } ?? true
        let fitsLeft = visibleFrame.map { leftX >= $0.minX + 0.5 } ?? true

        var side = preferredSide ?? (fitsRight ? .right : .left)
        if side == .right && !fitsRight && fitsLeft {
            side = .left
        } else if side == .left && !fitsLeft && fitsRight {
            side = .right
        }

        let x = (side == .right) ? rightX : leftX
        let clamped = clampPanelOrigin(CGPoint(x: x, y: y), panelSize: panelSize, margin: 2)
        return (CGPoint(x: round(clamped.x), y: round(clamped.y)), side)
    }

    private func startGhosttyFollow() {
        ghosttyFollowTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            self?.tickPanelFollow()
        }
        timer.resume()
        ghosttyFollowTimer = timer
    }

    private func stopGhosttyFollow() {
        ghosttyFollowTimer?.cancel()
        ghosttyFollowTimer = nil
        lastGhosttyFrame = nil
        isGhosttySnapped = false
        lastTprojFrame = nil
        isTprojSnapped = false
        tprojDetachCooldownUntil = nil
        ghosttyDetachCooldownUntil = nil
        ghosttyAnchorSide = .right
    }

    private func updateGhosttyFollowInterval() {
        guard let timer = ghosttyFollowTimer else { return }
        let ms: Int
        if isTprojSnapped {
            ms = 33
        } else if lastTprojFrame != nil {
            ms = 100
        } else if isGhosttySnapped {
            ms = 33      // 30 fps - smooth follow
        } else if lastGhosttyFrame != nil {
            ms = 100     // Ghostty visible - snap detection
        } else {
            ms = 500     // Ghostty absent - minimal resource
        }
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms))
    }

    private func detectSnapSide(panelFrame: CGRect, ghosttyFrame: CGRect, threshold: CGFloat) -> GhosttyAnchorSide? {
        let yOverlap = panelFrame.maxY > ghosttyFrame.minY && panelFrame.minY < ghosttyFrame.maxY
        guard yOverlap else { return nil }

        let rightDistance = abs(panelFrame.minX - ghosttyFrame.maxX)
        let leftDistance = abs(panelFrame.maxX - ghosttyFrame.minX)
        guard rightDistance <= threshold || leftDistance <= threshold else { return nil }
        return rightDistance <= leftDistance ? .right : .left
    }

    /// Suspend drift detection with a 1.0s watchdog that forces it back to false.
    /// Prevents permanent suspension if animation completion is dropped.
    private func suspendDriftWithWatchdog() {
        suspendDriftDetection = true
        driftWatchdogGeneration &+= 1
        let gen = driftWatchdogGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.driftWatchdogGeneration == gen, self.suspendDriftDetection else { return }
            self.suspendDriftDetection = false
            self.logGhosttyFollow("drift watchdog fired — forced suspendDriftDetection=false", level: "warning")
        }
    }

    private func updateSnapOffset() {
        guard let panel = mainPanel, let ghosttyFrame = findGhosttyFrame(), isGhosttySnapped else { return }
        lastGhosttyFrame = ghosttyFrame
        let target = ghosttyAnchoredOrigin(for: ghosttyFrame, panelSize: panel.frame.size, preferredSide: ghosttyAnchorSide)
        let topGap = abs(panel.frame.maxY - ghosttyFrame.maxY)
        let followOrigin = (topGap <= snapYAlignThreshold)
            ? target.origin
            : CGPoint(x: target.origin.x, y: panel.frame.origin.y)
        panel.setFrameOrigin(followOrigin)
        ghosttyAnchorSide = target.side
    }

    private func area(of rect: CGRect) -> CGFloat {
        guard !rect.isNull, !rect.isEmpty else { return 0 }
        return rect.width * rect.height
    }

    private func screenContaining(frame: CGRect) -> NSScreen? {
        NSScreen.screens.max { lhs, rhs in
            area(of: lhs.frame.intersection(frame)) < area(of: rhs.frame.intersection(frame))
        }.flatMap { screen in
            let intersection = screen.frame.intersection(frame)
            return (intersection.isNull || intersection.isEmpty) ? nil : screen
        }
    }

    private func tprojTargetFrame(panel: NSPanel, tprojFrame: CGRect) -> CGRect {
        let targetWidth = min(max(tprojFrame.width, panel.minSize.width), panel.maxSize.width)
        let targetHeight = panel.frame.height
        let origin = CGPoint(x: tprojFrame.minX, y: tprojFrame.minY - targetHeight)
        let clamped = clampPanelOrigin(origin, panelSize: CGSize(width: targetWidth, height: targetHeight))
        return CGRect(origin: CGPoint(x: round(clamped.x), y: round(clamped.y)), size: CGSize(width: targetWidth, height: targetHeight))
    }

    private func restoreNormalPanelWidthIfNeeded(_ panel: NSPanel) {
        let restoredWidth = min(max(normalPanelWidth, panel.minSize.width), panel.maxSize.width)
        guard abs(panel.frame.width - restoredWidth) >= 0.5 else { return }
        var restored = panel.frame
        restored.size.width = restoredWidth
        restored.origin = clampPanelOrigin(restored.origin, panelSize: restored.size)
        panel.setFrame(restored, display: true)
    }

    private func tickPanelFollow() {
        guard let panel = mainPanel, panel.isVisible else {
            stopGhosttyFollow()
            return
        }
        let panelScreen = screenContaining(frame: panel.frame) ?? panel.screen
        if let tprojFrame = findTprojFrame(),
           let tprojScreen = screenContaining(frame: tprojFrame),
           panelScreen == tprojScreen {
            let prevTprojSnapped = isTprojSnapped
            let previousTprojFrame = lastTprojFrame
            let targetFrame = tprojTargetFrame(panel: panel, tprojFrame: tprojFrame)
            let currentFrame = panel.frame

            if isTprojSnapped {
                let xDrift = abs(currentFrame.origin.x - targetFrame.origin.x)
                let tprojMotion: CGFloat
                if let previousTprojFrame {
                    tprojMotion = hypot(
                        tprojFrame.origin.x - previousTprojFrame.origin.x,
                        tprojFrame.origin.y - previousTprojFrame.origin.y
                    )
                } else {
                    tprojMotion = 0
                }
                if xDrift >= snapDetachThreshold && tprojMotion < 2 {
                    isTprojSnapped = false
                    tprojDetachCooldownUntil = Date().addingTimeInterval(snapDetachCooldown)
                    lastTprojFrame = tprojFrame
                    restoreNormalPanelWidthIfNeeded(panel)
                    logGhosttyFollow("detached from tproj manually (distance=\(Int(xDrift)))")
                    if isTprojSnapped != prevTprojSnapped { updateGhosttyFollowInterval() }
                    return
                }

                if abs(currentFrame.width - targetFrame.width) >= 1 {
                    panel.setFrame(targetFrame, display: true)
                } else if abs(currentFrame.origin.x - targetFrame.origin.x) >= 0.5 ||
                    abs(currentFrame.origin.y - targetFrame.origin.y) >= 0.5 {
                    panel.setFrameOrigin(targetFrame.origin)
                }
            } else {
                if let cooldownEnd = tprojDetachCooldownUntil, Date() < cooldownEnd {
                    lastTprojFrame = tprojFrame
                    return
                }
                tprojDetachCooldownUntil = nil

                if isGhosttySnapped {
                    isGhosttySnapped = false
                    lastGhosttyFrame = nil
                    ghosttyDetachCooldownUntil = nil
                    logGhosttyFollow("handoff from Ghostty snap to tproj snap")
                }

                panel.setFrame(targetFrame, display: true)
                isTprojSnapped = true
                logGhosttyFollow("snapped below tproj origin=\(targetFrame.origin)")
            }

            lastTprojFrame = tprojFrame
            if isTprojSnapped != prevTprojSnapped { updateGhosttyFollowInterval() }
            return
        }

        let tprojChanged = isTprojSnapped || lastTprojFrame != nil
        if isTprojSnapped { isTprojSnapped = false }
        lastTprojFrame = nil
        tprojDetachCooldownUntil = nil
        if tprojChanged {
            restoreNormalPanelWidthIfNeeded(panel)
        }
        if tprojChanged { updateGhosttyFollowInterval() }

        guard let currentGhosttyFrame = findGhosttyFrame() else {
            let changed = isGhosttySnapped || lastGhosttyFrame != nil
            if isGhosttySnapped { isGhosttySnapped = false }
            lastGhosttyFrame = nil
            if changed { updateGhosttyFollowInterval() }
            return
        }

        let prevSnapped = isGhosttySnapped
        let previousGhosttyFrame = lastGhosttyFrame
        let currentFrame = panel.frame
        let target = ghosttyAnchoredOrigin(
            for: currentGhosttyFrame,
            panelSize: currentFrame.size,
            preferredSide: ghosttyAnchorSide
        )
        let currentOrigin = currentFrame.origin

        if isGhosttySnapped {
            if suspendDriftDetection {
                lastGhosttyFrame = currentGhosttyFrame
                return
            }

            // Detach by X-only (Y movement never triggers detach)
            let xDrift = abs(currentOrigin.x - target.origin.x)
            let ghostMotion: CGFloat
            if let previousGhosttyFrame {
                ghostMotion = hypot(
                    currentGhosttyFrame.origin.x - previousGhosttyFrame.origin.x,
                    currentGhosttyFrame.origin.y - previousGhosttyFrame.origin.y
                )
            } else {
                ghostMotion = 0
            }
            if xDrift >= snapDetachThreshold && ghostMotion < 2 {
                isGhosttySnapped = false
                ghosttyDetachCooldownUntil = Date().addingTimeInterval(snapDetachCooldown)
                lastGhosttyFrame = currentGhosttyFrame
                logGhosttyFollow("detached from Ghostty manually (distance=\(Int(xDrift)))")
                if isGhosttySnapped != prevSnapped { updateGhosttyFollowInterval() }
                return
            }

            ghosttyAnchorSide = target.side
            let topGap = abs(currentFrame.maxY - currentGhosttyFrame.maxY)
            let snapY = (topGap <= snapYAlignThreshold) ? target.origin.y : currentOrigin.y
            let followOrigin = CGPoint(x: target.origin.x, y: snapY)
            if abs(currentOrigin.x - followOrigin.x) >= 0.5 || abs(currentOrigin.y - followOrigin.y) >= 0.5 {
                panel.setFrameOrigin(followOrigin)
            }
        } else {
            if let cooldownEnd = ghosttyDetachCooldownUntil, Date() < cooldownEnd {
                lastGhosttyFrame = currentGhosttyFrame
                return
            }
            ghosttyDetachCooldownUntil = nil

            if let snapSide = detectSnapSide(panelFrame: currentFrame, ghosttyFrame: currentGhosttyFrame, threshold: snapThreshold) {
                ghosttyAnchorSide = snapSide
                let snapTarget = ghosttyAnchoredOrigin(
                    for: currentGhosttyFrame,
                    panelSize: currentFrame.size,
                    preferredSide: snapSide
                )
                let topGap = abs(currentFrame.maxY - currentGhosttyFrame.maxY)
                let snapOrigin = (topGap <= snapYAlignThreshold)
                    ? snapTarget.origin
                    : CGPoint(x: snapTarget.origin.x, y: currentFrame.origin.y)
                panel.setFrameOrigin(snapOrigin)
                isGhosttySnapped = true
                ghosttyAnchorSide = snapTarget.side
                logGhosttyFollow("resnapped to Ghostty side=\(snapTarget.side)")
            }
        }

        lastGhosttyFrame = currentGhosttyFrame
        if isGhosttySnapped != prevSnapped {
            updateGhosttyFollowInterval()
        }
    }

    // MARK: - Collapse / Expand

    private func shouldAnchorLeft() -> Bool {
        guard let panel = mainPanel, let ghostty = findGhosttyFrame() else { return false }
        return abs(panel.frame.minX - ghostty.maxX) < abs(panel.frame.maxX - ghostty.minX)
    }

    private func setTrafficLightsHidden(_ hidden: Bool) {
        guard let panel = mainPanel else { return }
        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(buttonType)?.isHidden = hidden
        }
    }

    func toggleCollapse() {
        if isCollapsed {
            expandPanel()
        } else {
            collapsePanel()
        }
    }

    private var isCollapseAnimating = false

    private func collapsePanel() {
        guard let panel = mainPanel, !isCollapseAnimating else { return }
        isCollapseAnimating = true
        normalPanelWidth = panel.frame.width
        normalPanelOrigin = panel.frame.origin
        suspendDriftWithWatchdog()

        let targetWidth = Self.collapsedWidth
        panel.minSize = NSSize(width: targetWidth, height: panel.minSize.height)

        let ghostty = findGhosttyFrame()
        let anchorLeft = shouldAnchorLeft()

        let newX: CGFloat
        if let g = ghostty {
            newX = anchorLeft ? g.maxX : g.minX - targetWidth
        } else {
            newX = anchorLeft ? panel.frame.origin.x : panel.frame.maxX - targetWidth
        }
        let newY: CGFloat
        if let g = ghostty {
            let topGap = abs(panel.frame.maxY - g.maxY)
            newY = (topGap <= 100) ? g.maxY - panel.frame.height : panel.frame.origin.y
        } else {
            newY = panel.frame.origin.y
        }

        // Switch to CollapsedBarView BEFORE animation so SwiftUI's minWidth:200 doesn't fight the shrink
        isCollapsed = true
        panelModel.isCollapsed = true
        setTrafficLightsHidden(true)
        panel.isMovable = false
        panel.isMovableByWindowBackground = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let newFrame = NSRect(origin: NSPoint(x: newX, y: newY),
                                  size: NSSize(width: targetWidth, height: panel.frame.height))
            panel.animator().setFrame(newFrame, display: true)
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                self?.updateSnapOffset()
                self?.suspendDriftDetection = false
                self?.isCollapseAnimating = false
            }
        })
    }

    private func expandPanel() {
        guard let panel = mainPanel, !isCollapseAnimating else { return }
        isCollapseAnimating = true
        suspendDriftWithWatchdog()

        let targetWidth = normalPanelWidth

        if normalPanelOrigin == .zero, let g = findGhosttyFrame() {
            let topGap = abs(panel.frame.maxY - g.maxY)
            let fallbackY: CGFloat = (topGap <= 100)
                ? g.maxY - panel.frame.height
                : panel.frame.origin.y
            normalPanelOrigin = NSPoint(x: g.minX - targetWidth, y: fallbackY)
        }

        setTrafficLightsHidden(false)
        panel.isMovable = true
        panel.isMovableByWindowBackground = true

        let expandOrigin: NSPoint
        if isGhosttySnapped, let g = findGhosttyFrame() {
            let target = ghosttyAnchoredOrigin(for: g, panelSize: NSSize(width: targetWidth, height: panel.frame.height), preferredSide: ghosttyAnchorSide)
            let topGap = abs(panel.frame.maxY - g.maxY)
            expandOrigin = (topGap <= 100) ? target.origin : NSPoint(x: target.origin.x, y: panel.frame.origin.y)
        } else {
            expandOrigin = normalPanelOrigin
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let newFrame = NSRect(origin: expandOrigin,
                                  size: NSSize(width: targetWidth, height: panel.frame.height))
            panel.animator().setFrame(newFrame, display: true)
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                panel.minSize = NSSize(width: 200, height: panel.minSize.height)
                self?.updateSnapOffset()
                self?.suspendDriftDetection = false
                self?.isCollapsed = false
                self?.panelModel.isCollapsed = false
                self?.isCollapseAnimating = false
            }
        })
    }

    private func positionPanelBelowStatusItem(_ panel: NSPanel) {
        let panelSize = panel.frame.size

        if let ghosttyFrame = findGhosttyFrame() {
            let placement = ghosttyAnchoredOrigin(for: ghosttyFrame, panelSize: panelSize, preferredSide: nil)
            panel.setFrameOrigin(placement.origin)
            ghosttyAnchorSide = placement.side
            isGhosttySnapped = true
            ghosttyDetachCooldownUntil = nil
            lastGhosttyFrame = ghosttyFrame
            logGhosttyFollow("opened near Ghostty origin=\(placement.origin) side=\(placement.side)")
            startGhosttyFollow()
            return
        }

        logGhosttyFollow("Ghostty not found at open; using status-item placement", level: "warning")

        // Check if current panel position is visible on any screen
        let currentFrame = panel.frame
        let isCurrentVisible = NSScreen.screens.map { $0.visibleFrame }.contains { screen in
            currentFrame.intersects(screen.insetBy(dx: -40, dy: -40))
        }

        if !isCurrentVisible || currentFrame.origin == .zero {
            // Fallback: position below status item
            guard let button = statusItem?.button, let buttonWindow = button.window else { return }
            let buttonRect = button.convert(button.bounds, to: nil)
            let screenRect = buttonWindow.convertToScreen(buttonRect)
            let x = screenRect.midX - panelSize.width / 2
            let y = screenRect.minY - panelSize.height - 4
            panel.setFrameOrigin(clampPanelOrigin(CGPoint(x: x, y: y), panelSize: panelSize))
        }

        // Start follow timer even without Ghostty so we auto-snap when it appears
        startGhosttyFollow()
        updateGhosttyFollowInterval()
    }

    /// Called by AppRuntime after CCStatusBarClient updates sessions.
    func refreshSessionsMenu(sessions: [SessionSnapshot]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateStatusIcon()
            let deduped = self.deduplicateByProject(sessions)
            let sorted = deduped.sorted {
                $0.project.localizedCaseInsensitiveCompare($1.project) == .orderedAscending
            }
            self.panelModel.codexSessions = sorted.filter { $0.sessionType == "codex" }
            self.panelModel.claudeSessions = sorted.filter { $0.sessionType == "claude_code" }
            self.panelModel.sessionModes = self.runtime.configStore.load().tmuxSessionModes
        }
    }

    /// Deduplicate sessions by (sessionType, project): keep the most-active one.
    /// Priority: running (2) > waiting_input (1) > other (0)
    private func deduplicateByProject(
        _ sessions: [SessionSnapshot]
    ) -> [SessionSnapshot] {
        let priority = ["running": 2, "waiting_input": 1]
        var best: [String: SessionSnapshot] = [:]
        for session in sessions {
            let key = "\(session.sessionType):\(session.project)"
            if let existing = best[key] {
                let ep = priority[existing.status] ?? 0
                let np = priority[session.status] ?? 0
                if np > ep { best[key] = session }
            } else {
                best[key] = session
            }
        }
        return Array(best.values)
    }

    private func setSessionMode(sessionType: String, project: String, next: String) {
        let key = AppConfig.modeKey(sessionType: sessionType, project: project)
        var config = runtime.configStore.load()
        if next == "ignore" {
            config.tmuxSessionModes.removeValue(forKey: key)
        } else {
            config.tmuxSessionModes[key] = next
        }
        runtime.configStore.save(config)
        refreshSessionsMenu(sessions: runtime.allCCSessions())
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let mode = dominantSessionMode()
        let dotColor: NSColor
        switch mode {
        case "autonomous":
            dotColor = .systemRed
        case "auto":
            dotColor = .systemOrange
        case "observe":
            dotColor = .systemBlue
        default:
            dotColor = .systemGray
        }

        button.title = ""
        button.attributedTitle = NSAttributedString(string: "")
        button.image = statusIconImage(dotColor: dotColor)
        button.imagePosition = .imageOnly
    }

    private func statusIconImage(dotColor: NSColor) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        // Draw the claw that Chi wears — the same red lobster claw as in
        // the desktop pet's hide-claw sprite. Loaded from bundle.
        let clawRect = NSRect(x: 1, y: 0, width: 16, height: 16)
        if let clawURL = Bundle.module.url(forResource: "menubar-claw@2x", withExtension: "png"),
           let clawImage = NSImage(contentsOf: clawURL) {
            clawImage.draw(in: clawRect,
                           from: .zero,
                           operation: .sourceOver,
                           fraction: 1.0)
        } else {
            // Fallback: lobster emoji if the bundled image is missing
            let fallbackStyle = NSMutableParagraphStyle()
            fallbackStyle.alignment = .center
            ("🦞" as NSString).draw(in: clawRect, withAttributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .paragraphStyle: fallbackStyle,
            ])
        }

        let badgeRect = NSRect(x: 13, y: 1, width: 8, height: 8)
        let badgePath = NSBezierPath(ovalIn: badgeRect)
        dotColor.setFill()
        badgePath.fill()
        NSColor.white.setStroke()
        badgePath.lineWidth = 1.0
        badgePath.stroke()

        image.isTemplate = false
        return image
    }

    private func dominantSessionMode() -> String {
        let modes = runtime.configStore.load().tmuxSessionModes.values
        if modes.contains("autonomous") { return "autonomous" }
        if modes.contains("auto") { return "auto" }
        if modes.contains("observe") { return "observe" }
        return "ignore"
    }

    func refreshStatsAndTimeline() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didTeardown else { return }
            self.timelineLoader.refresh { [weak self] lines in
                self?.panelModel.logs = lines
            }
        }
    }

    static func timelineLines(_ entries: [OpsLogEntry]) -> [MainPanelLogLine] {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = .current
        let iso = ISO8601DateFormatter()
        if entries.isEmpty {
            return [MainPanelLogLine(text: "\(formatter.string(from: Date())) • No recent logs", color: .logDim, event: "")]
        }
        let rawLines = entries.map { entry in
            let time = formatter.string(from: iso.date(from: entry.ts) ?? .distantPast)
            let style = compactLogStyle(for: entry)
            return MainPanelLogLine(text: "\(time) \(style.text)", color: style.color, event: entry.event)
        }
        return deduplicateRuns(rawLines)
    }

    /// Collapse consecutive runs of the same `event` into one line with "×N" suffix.
    /// Input is newest-first (as returned by opsLogStore.recent).
    private static func deduplicateRuns(_ lines: [MainPanelLogLine]) -> [MainPanelLogLine] {
        var result: [MainPanelLogLine] = []
        var i = 0
        while i < lines.count {
            let current = lines[i]
            var runCount = 1
            // Count how many consecutive entries share the same event key
            while i + runCount < lines.count && lines[i + runCount].event == current.event && !current.event.isEmpty {
                runCount += 1
            }
            if runCount >= 2 {
                let collapsed = MainPanelLogLine(
                    text: current.text + " \u{00D7}\(runCount)",
                    color: current.color,
                    event: current.event
                )
                result.append(collapsed)
            } else {
                result.append(current)
            }
            i += runCount
        }
        return result
    }

    private static func compactLogStyle(for entry: OpsLogEntry) -> (text: String, color: NSColor) {
        let text = OpsLogSummarizer.humanReadableSummary(for: entry)
        switch entry.event {
        case "federation.connected":
            return (text, .systemGreen)
        case "federation.connecting":
            return (text, .systemBlue)
        case "federation.closed", "federation.receive_failed", "federation.send_failed", "federation.error":
            return (text, .systemRed)
        case "federation.disabled", "federation.invalid_url":
            return (text, .systemOrange)
        case "tmux.completion", "tmux.question", "tmux.progress":
            return (text, .logDefault)
        case "line_send_ok":
            return (text, .systemGreen)
        case "line_send_start":
            return (text, .systemBlue)
        case "tmux.forward":
            return (text, .systemBlue)
        case "tmux_gateway_deliver":
            return (text, .systemPurple)
        case "ingress_received", "ingress_validated":
            return (text, .systemPurple)
        case "send_failed", "decode_failed":
            return (text, .systemRed)
        default:
            if entry.level.lowercased() == "error" {
                return (text, .systemRed)
            }
            return (text, .logDefault)
        }
    }

    private func performTeardown() {
        guard !didTeardown else { return }
        didTeardown = true
        timelineLoader.stop()

        saveCurrentFrame()
        mainPanel?.orderOut(nil)
        refreshTimer?.invalidate()
        refreshTimer = nil
        stopGhosttyFollow()
        petVisibilityObserver?.cancel()
        petVisibilityObserver = nil
        petWindowController?.teardown()
        petWindowController = nil
        petModel.cleanup()
        // Same reason as PetModel.disconnectBlocking: the ingest socket is a
        // second connection with this device's identity, and it was also being
        // dropped without a word on quit.
        runtime.ambient()?.closeIngestSocketBlocking()
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        runtime.stopServer()
        if let statusItem {
            if let position = UserDefaults.standard.object(forKey: MenuBarStatusItemPlacement.positionKey) {
                UserDefaults.standard.set(position, forKey: MenuBarStatusItemPlacement.savedPositionKey)
            }
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        mainPanel?.delegate = nil
        mainPanel = nil
        mainPanelHost = nil
    }

    @objc private func quit() {
        performTeardown()
        NSApplication.shared.terminate(nil)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatsAndTimeline()
            self?.refreshSessionsMenu(sessions: self?.runtime.allCCSessions() ?? [])
            self?.saveCurrentFrame()
            self?.petWindowController?.refreshMaximizedWindowSuppression()
        }
    }

    func windowDidMove(_ notification: Notification) { saveCurrentFrame() }
    func windowDidResize(_ notification: Notification) { saveCurrentFrame() }
    func windowDidEndLiveResize(_ notification: Notification) { saveCurrentFrame() }
    func windowWillClose(_ notification: Notification) { saveCurrentFrame() }

    private func closeMainPanel(_ sender: Any?) {
        guard let panel = mainPanel, panel.isVisible else { return }
        saveCurrentFrame()
        stopGhosttyFollow()
        panel.orderOut(sender)
    }
}
