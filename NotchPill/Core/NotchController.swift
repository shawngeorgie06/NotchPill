import AppKit
import SwiftUI
import Combine
import QuartzCore

/// Owns overlay placement, hover-driven expand/collapse, keyboard input, and
/// multi-display handling. Provider subscriptions live in its provider extension.
@MainActor
final class NotchController {
    let state = NotchState()
    private let shelf = ShelfStore()
    private var window: NotchWindow?
    private var container: NotchContainerView?
    var metrics = NotchMetrics(notchWidth: 200, notchHeight: 32,
                                       designExpandedWidth: NotchGeometry.expandedWidth,
                                       designExpandedHeight: NotchGeometry.expandedHeight,
                                       scale: NotchGeometry.expandedScale,
                                       topGap: NotchGeometry.contentTopGap)

    // Providers.
    let nowPlaying = NowPlayingProvider()
    let volume = VolumeProvider()
    let brightness = BrightnessProvider()
    let microphone = MicrophoneProvider()
    let calendar = CalendarProvider()
    let airDrop = AirDropProvider()
    let appSwitch = AppSwitchProvider()
    let systemStats = SystemStatsProvider()
    let battery = BatteryProvider()
    let devReady = DevReadyProvider()
    let dictation = DictationCaptionProvider()
    let transcripts = AgentTranscriptProvider()
    let cursorActivity = CursorActivityProvider()
    let agentSessions = AgentSessionsProvider()
    let ciStatus = CIStatusProvider()
    let devCommands = DevCommandProvider()
    private var ciRefreshTask: Task<Void, Never>?
    private var pendingCIDirectories: [String]?
    private var ciRefreshGeneration = 0
    private let replyHotKey = GlobalHotKey()
    /// Most-recent finished-agent alert, kept so the reply hotkey can target it
    /// even after its peek has auto-dismissed.
    private var lastFinishedAlert: DevReadyAlert?
    /// Finished peeks held back while their turn is timed. A question from
    /// the same session — matched the way a finish retires a question —
    /// marks the hold stale, so the older finish cannot retire it.
    private var heldFinishes: [UUID: (alert: DevReadyAlert, stale: Bool)] = [:]

    // Hover.
    private var collapseWorkItem: DispatchWorkItem?
    private let collapseGrace: TimeInterval = 0.16
    private let hotZoneKeys = HotZoneKeyMonitor()
    private var arming = ShortcutArming()
    private let hoverMonitor = HoverMonitor()
    var keyMonitor: HotZoneKeyMonitor { hotZoneKeys }

    /// Screen-space hover targets derived from NotchGeometry (not view layout).
    private var collapsedHotZone: CGRect = .zero
    private var expandedHotZone: CGRect = .zero

    /// Screen-space menu bar strip on the built-in display, if present.
    private var menuBarStrip: CGRect = .zero
    private var geometry: NotchGeometry?

    private var expandWorkItem: DispatchWorkItem?
    /// Stays expanded while the pointer is over the pill or the user just clicked it.
    private var pillEngaged = false
    /// Delay before expanding so quick mouse moves (e.g. to browser tabs) don't trigger it.
    private let hoverExpandDelay: TimeInterval = 0.03

    private var devReadyDismissItem: DispatchWorkItem?
    /// Waiting alerts used to be permanent; each now owns a five-second timer
    /// just like a completed ping, so a new prompt cannot leave a banner behind.
    private var waitingDismissItems: [String: DispatchWorkItem] = [:]
    /// Hover and pins that suspend the fade timer. See `PeekHold`.
    private var peekHold = PeekHold()
    private var devReadyCoalesceItem: DispatchWorkItem?
    private var pendingDevReadyAlerts: [DevReadyAlert] = []
    private var pendingT3ApprovalChecks: [String: DevReadyAlert] = [:]
    private var devReadyDedup = DevReadyDedup()
    /// One nudge about peeks that timed out without you touching them.
    private var followUps = FollowUpReminder()
    private var followUpTimer: Timer?
    /// The alerts behind pending reminders, so one can be re-shown as it was.
    private var unattendedAlerts: [String: DevReadyAlert] = [:]
    /// Escape-key monitors, installed only while a peek is showing.
    private var peekEscapeMonitors: [Any] = []
    /// Ages out on-screen waiting peeks; runs only while one is up.
    private var waitingStaleTimer: Timer?
    private var motionTraceTimer: Timer?
    private var motionTraceStartedAt: Date?

    var cancellables = Set<AnyCancellable>()

    func start() {
        replyHotKey.onPressed = { [weak self] in self?.openReplyForLatest() }
        replyHotKey.register()
        hotZoneKeys.onTogglePlayPause = { [weak self] in self?.nowPlaying.togglePlayPause() }
        hotZoneKeys.onNext = { [weak self] in self?.handleNextShortcut() }
        hotZoneKeys.onPrevious = { [weak self] in self?.handlePreviousShortcut() }
        hotZoneKeys.onVolumeUp = { [weak self] in self?.changeVolume(up: true) }
        hotZoneKeys.onVolumeDown = { [weak self] in self?.changeVolume(up: false) }
        hotZoneKeys.pointerInHotZone = { [weak self] in
            self?.refreshShortcutArming() ?? false
        }
        hotZoneKeys.start()

        hoverMonitor.onEnter = { [weak self] in
            // A dip lands the pointer in the hot zone by design. Treating that
            // as a hover reopens the pill, which collapses, which dips again --
            // the pill and the cursor both flickering until the pointer moves.
            guard let self, !self.isDippingPointer else { return }
            self.hotZoneKeys.updatePointerInHotZone(true)
            self.pointerEnteredHot()
        }
        hoverMonitor.onExit = { [weak self] in
            self?.hotZoneKeys.updatePointerInHotZone(false)
            self?.pointerExitedHot()
        }
        hoverMonitor.onTick = { [weak self] _ in
            self?.handleHoverTick()
        }
        hoverMonitor.expandZoneScreenRect = { [weak self] in self?.expandHoverScreenRect() ?? .zero }
        hoverMonitor.pointBlocksHover = { [weak self] point in
            guard let self else { return false }
            // Only block hover-to-expand over browser tabs — never while expanded/engaged.
            if self.state.isExpanded || self.pillEngaged { return false }
            return self.isPointerInBrowserFlank(point)
        }
        hoverMonitor.start()

        rebuildForCurrentDisplays()
        wireProviders()

        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(testDevReadyFromSettings),
            name: .notchPillTestDevReady, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(testMultipleDevReadyFromSettings),
            name: .notchPillTestMultipleDevReady, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(menuTrackingBegan(_:)),
            name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuTrackingEnded(_:)),
            name: NSMenu.didEndTrackingNotification, object: nil)

        // Resize window and refresh hover when expansion or chip content changes.
        state.$isExpanded
            .removeDuplicates()
            .sink { [weak self] expanded in
                self?.applyWindowFrame(animated: true)
                self?.container?.refreshTracking()
                self?.beginMotionTrace(direction: expanded ? "expand" : "collapse")
            }
            .store(in: &cancellables)

        // Built as an array rather than a variadic call. As a single
        // expression this grew past what the type checker would finish in
        // reasonable time — it compiled locally off an incremental cache and
        // failed the cold Release build in CI. An array of an explicit type
        // costs nothing to infer.
        var relayoutTriggers: [AnyPublisher<Void, Never>] = []
        relayoutTriggers.append(state.$nowPlaying.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$nextEvent.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$appSwitchHint.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$systemStats.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$battery.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(AppSettings.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(shelf.$items.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(TimerStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$devReadyAlerts.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$agentSessions.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$openCodeUsage.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$ciRuns.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$devCommands.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$updateProgress.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$replyCompose.map { _ in () }.eraseToAnyPublisher())
        // Turning a page changes which card is on screen, and the pill is
        // sized to that card rather than the tallest — so without this the
        // height is computed correctly and never applied.
        relayoutTriggers.append(state.$expandedDeckPage.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$codexQuota.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$claudeQuota.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(state.$cursorQuota.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(TokenUsageStore.shared.$summary.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(ClipboardStore.shared.$entries.map { _ in () }.eraseToAnyPublisher())
        // The query narrows the list and the flag reserves the field's row, so
        // both change the card's height and both have to relayout.
        relayoutTriggers.append(ClipboardStore.shared.$query.map { _ in () }.eraseToAnyPublisher())
        relayoutTriggers.append(ClipboardStore.shared.$isSearching.map { _ in () }.eraseToAnyPublisher())
        // Deliberately *not* `$revision`. The terminal card's height is a
        // constant — six rows of monospace — so shell output never changes the
        // pill's layout, and routing it through here meant every frame of
        // output ran a full animated relayout of the whole overlay. At 30fps
        // that is 30 relayouts a second, which is what made the terminal
        // stutter and, far worse, made every button and the mouse itself feel
        // slow while a shell was merely sitting there. The grid observes the
        // store directly instead and redraws only itself.
        // Focus does belong here: it moves the card to the front of the deck.
        relayoutTriggers.append(TerminalStore.shared.$isFocused.map { _ in () }.eraseToAnyPublisher())

        Publishers.MergeMany(relayoutTriggers)
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            // Defer so @Published settings and state are committed before relayout.
            DispatchQueue.main.async {
                self?.refreshOverlayContent(animated: true)
                self?.syncPeekEscapeMonitors()
                self?.syncWaitingStaleTimer()
            }
        }
        .store(in: &cancellables)

        // The pill's size is baked into `metrics`, which is only built when the
        // display layout changes — so a size change has to force that rebuild or
        // it would not take effect until you unplugged a monitor.
        AppSettings.shared.$notchScale
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildForCurrentDisplays() }
            .store(in: &cancellables)

        AppSettings.shared.$notchDisplayMode
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildForCurrentDisplays(animateDisplayChange: true) }
            .store(in: &cancellables)

        AppSettings.shared.$tokenUsagePeriod
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { rawValue in
                guard AppSettings.shared.showTokenUsage else { return }
                TokenUsageStore.shared.refresh(period: TokenUsagePeriod(rawValue: rawValue) ?? .today)
            }
            .store(in: &cancellables)

        // Mirror live update progress into state so the overlay shows a bar.
        UpdateProgressStore.shared.$progress
            .receive(on: RunLoop.main)
            .sink { [weak self] progress in self?.state.updateProgress = progress }
            .store(in: &cancellables)

        // Nothing the pill draws from observes the terminal store, because its
        // output would redraw everything. Focus has to arrive at once, though:
        // until the card hears of it, keys miss the shell and Space plays music.
        TerminalStore.shared.$isFocused
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.state.objectWillChange.send() }
            .store(in: &cancellables)

        // Pause auto-dismiss and take key focus while the reply composer is open.
        state.$replyCompose
            .scan((nil, nil)) { (pair: (ReplyComposeState?, ReplyComposeState?), next) in (pair.1, next) }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] previous, compose in
                guard let self else { return }
                // Suspend hot-zone key shortcuts so space/arrows type into the
                // composer instead of toggling media / skipping tracks.
                self.hotZoneKeys.suspended = compose != nil
                if let compose {
                    self.devReadyDismissItem?.cancel()      // hold the peek open
                    if self.geometry != nil, !compose.onlyAddsContext(to: previous) { self.window?.makeKeyAndOrderFront(nil) }
                } else {
                    // Only finished peeks fade; a waiting-only peek must not have
                    // a dismiss timer re-armed behind it.
                    if self.state.devReadyAlerts.contains(where: { $0.kind == .finished }) {
                        self.scheduleDevReadyDismiss()      // resume normal timeout
                    }
                    self.returnKeyboardIfIdle()
                }
            }
            .store(in: &cancellables)

        // Something drawn over the deck takes a card's field with it while the
        // pill stays open. Left capturing, the hidden shell keeps the keys, and
        // a digit meant for it can answer the agent's question instead. The
        // same goes for a panel still key from an earlier click on the deck.
        // On the main queue, not the run loop: that would wait out a drag.
        Publishers.CombineLatest3(state.$devReadyAlerts, state.$replyCompose, state.$updateProgress)
            .map { alerts, compose, update in !alerts.isEmpty || compose != nil || update != nil }
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.state.deckIsCovered else { return }
                self.endCardCapture()
                self.returnKeyboardIfIdle()
            }
            .store(in: &cancellables)

        // A click on the pill offers the keyboard to the question it shows and
        // no other. When a new one arrives on top, or the one there is answered,
        // times out or is covered, the next digit typed was not meant for it.
        Publishers.CombineLatest3(state.$devReadyAlerts, state.$replyCompose, state.$updateProgress)
            .map { alerts, compose, update in
                var question = NotchState.questionOnScreen(alerts: alerts, compose: compose, update: update)
                // Filled in after it arrives; the question itself is the same.
                question?.agentMessage = nil
                return question
            }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.returnKeyboardIfIdle() }
            .store(in: &cancellables)

        // Every way of closing the pill ends here, so none can forget.
        state.$isExpanded
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.state.isExpanded { self.endCardCapture() }
                self.returnKeyboardIfIdle()
            }
            .store(in: &cancellables)
    }

    /// Both arrow shortcuts funnel through here so the settings gate is
    /// applied in exactly one place.
    private func changeVolume(up: Bool) {
        let settings = AppSettings.shared
        guard settings.notchVolumeControl else { return }
        volume.allowChangeWhileMuted = settings.volumeControlWhileMuted
        up ? volume.volumeUp() : volume.volumeDown()
    }

    func testSystemVolumeUp() {
        changeVolume(up: true)
    }

    func testDevReadyPing() {
        presentDevReady(DevReadyAlert(
            title: "Agent finished",
            subtitle: "Review the changes",
            source: "Cursor",
            agent: "Composer",
            bundleId: Bundle.main.bundleIdentifier
        ))
    }

    func testMultipleDevReadyPings() {
        presentDevReady(DevReadyAlert(
            title: "Refactor complete",
            subtitle: "3 files changed",
            source: "Cursor",
            agent: "Composer",
            bundleId: "com.todesktop.230313mzl4w4u92"
        ))
        presentDevReady(DevReadyAlert(
            title: "Tests passed",
            subtitle: "All green",
            source: "Terminal",
            agent: "claude-code",
            bundleId: "com.apple.Terminal"
        ))
        presentDevReady(DevReadyAlert(
            title: "Build finished",
            subtitle: "Ready to ship",
            source: "Windsurf",
            agent: "Cascade",
            bundleId: nil
        ))
    }

    private func makeRootView() -> NotchRootView {
        let actions = NotchActions(
            togglePlayPause: { [weak self] in self?.nowPlaying.togglePlayPause() },
            next: { [weak self] in self?.advanceTrack(by: 1) },
            previous: { [weak self] in self?.advanceTrack(by: -1) },
            focusApp: { [weak self] bundleId in self?.focusSourceApp(bundleId: bundleId) },
            focusAlert: { [weak self] alert in self?.focusSourceApp(alert: alert) },
            dismissDevReady: { [weak self] id in self?.dismissDevReady(id: id) },
            dismissPeek: { [weak self] id in self?.dismissPeek(id: id) },
            togglePeekPin: { [weak self] alert in self?.togglePeekPin(alert) },
            beginReply: { [weak self] alert in self?.state.beginReply(to: alert) },
            sendReply: { [weak self] alert, text in self?.performReply(alert: alert, text: text) },
            beginPlanRevision: { [weak self] alert in self?.state.beginPlanRevision(for: alert) },
            submitPlanRevision: { [weak self] alert, text in self?.performPlanRevision(alert: alert, feedback: text) },
            answer: { [weak self] alert, ans in self?.performAnswer(alert: alert, answer: ans) },
            openSettings: { PreferencesController.shared.show() },
            clearRecentActivity: { [weak self] in self?.state.clearRecentDevReady() },
            focusAgentSession: { [weak self] session in self?.focusAgentSession(session) },
            focusDevCommand: { command, done in
                AgentSessionLocator.focusCommand(terminalTTY: command.terminalTTY,
                                                 bundleId: command.bundleId,
                                                 completion: done)
            },
            dismissDevCommand: { [weak self] id in self?.devCommands.dismiss(id: id) },
            openURL: { url in
                guard let u = URL(string: url) else { return }
                NSWorkspace.shared.open(u)
            },
            fileShelfItem: { [weak self] id, folder in self?.shelf.fileItem(id: id, into: folder) },
            removeShelfItem: { [weak self] id in
                guard let self, let item = self.shelf.items.first(where: { $0.id == id }) else { return }
                self.shelf.remove(item)
            },
            undoShelfFiling: { [weak self] in self?.shelf.undoLastFiling() },
            holdNotchOpen: { [weak self] hold in self?.setInteractionHold(hold) },
            captureKeyboard: { [weak self] on in self?.setKeyboardCapture(on) },
            endCardCapture: { [weak self] in self?.endCardCapture() },
            showingDeckOverview: { [weak self] showing in self?.setDeckOverview(showing) }
        )
        return NotchRootView(state: state, shelf: shelf, timer: TimerStore.shared, metrics: metrics, actions: actions)
    }

    private func refreshOverlayContent(animated: Bool) {
        guard window != nil else { return }
        applyWindowFrame(animated: animated)
        container?.refreshTracking()
    }

    func stop() {
        cancellables.removeAll()
        ciRefreshTask?.cancel()
        ciRefreshGeneration &+= 1
        ciRefreshTask = nil
        pendingCIDirectories = nil
        NotificationCenter.default.removeObserver(self)
        interactionHolds = NotchInteractionHold()
        hoverMonitor.stop()
        hotZoneKeys.stop()
        nowPlaying.stop(); calendar.stop(); airDrop.stop(); appSwitch.stop()
        systemStats.stop(); battery.stop(); devReady.stop(); brightness.stop(); microphone.stop()
        dictation.stop(); transcripts.stop(); cursorActivity.stop(); agentSessions.stop()
        devCommands.stop()
        ClipboardStore.shared.stop(); TerminalStore.shared.stop()
        AudioOutputStore.shared.stop()
        replyHotKey.unregister()
        peekEscapeMonitors.forEach(NSEvent.removeMonitor)
        peekEscapeMonitors = []
        waitingStaleTimer?.invalidate()
        waitingStaleTimer = nil
        window?.orderOut(nil)
    }

    /// Opens the reply composer for the agent peek currently on screen, or — when
    /// nothing is showing — the most-recent *finished* agent (whose peek has since
    /// auto-dismissed). Bound to the ⌥⌘R global hotkey.
    private func openReplyForLatest() {
        guard geometry != nil,
              let alert = state.devReadyAlerts.last ?? lastFinishedAlert,
              alert.canReplyFromNotch(replyEnabled: AppSettings.shared.agentReplyEnabled)
        else { return }
        state.beginReply(to: alert)
    }

    // MARK: - Providers

    // MARK: - Display handling

    @objc private func displaysChanged() {
        rebuildForCurrentDisplays()
    }

    @objc private func testDevReadyFromSettings() {
        testDevReadyPing()
    }

    @objc private func testMultipleDevReadyFromSettings() {
        testMultipleDevReadyPings()
    }

    /// Move the overlay to the selected display, or hide it if none qualifies.
    private func rebuildForCurrentDisplays(animateDisplayChange: Bool = false) {
        guard let geometry = AppSettings.shared.selectedNotchGeometry() else {
            // No notched display any more — clamshell, or the lid closed while
            // docked. Hiding the window is not enough: everything that decides
            // hover, click passthrough and browser-flank exclusion reads
            // `self.geometry`, so leaving the old screen behind means those keep
            // computing against a display that is gone, and the hot zones sit at
            // coordinates nothing can reach.
            self.geometry = nil
            collapsedHotZone = .zero
            expandedHotZone = .zero
            menuBarStrip = .zero
            pillEngaged = false
            hotZoneKeys.updatePointerInHotZone(false)
            state.setExpanded(false)
            window?.orderOut(nil)
            return
        }

        if self.geometry?.notchRect != geometry.notchRect
            || self.geometry?.source != geometry.source {
            LogStore.log("notch", "\(geometry.source.rawValue) "
                         + "\(Int(geometry.notchRect.width))×\(Int(geometry.notchRect.height)) "
                         + "on \(Int(geometry.screen.frame.width))×"
                         + "\(Int(geometry.screen.frame.height)) display"
                         + (geometry.source == .assumed
                            ? " — could not read the notch, the pill may not line up" : ""))
        }
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        let previousScreenNumber = self.geometry?.screen.deviceDescription[screenNumber] as? NSNumber
        let nextScreenNumber = geometry.screen.deviceDescription[screenNumber] as? NSNumber
        let fadesIn = animateDisplayChange && window?.isVisible == true
            && previousScreenNumber != nil && nextScreenNumber != nil
            && previousScreenNumber != nextScreenNumber
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if fadesIn { window?.alphaValue = 0 }

        self.geometry = geometry

        metrics = NotchMetrics(notchWidth: geometry.notchRect.width,
                               notchHeight: geometry.notchRect.height,
                               designExpandedWidth: NotchGeometry.expandedWidth,
                               designExpandedHeight: NotchGeometry.expandedHeight,
                               scale: NotchGeometry.expandedScale
                                   * CGFloat(AppSettings.shared.notchScale),
                               topGap: NotchGeometry.contentTopGap,
                               userScale: CGFloat(AppSettings.shared.notchScale),
                               hasPhysicalNotch: geometry.hasPhysicalNotch,
                               screenWidth: geometry.screen.frame.width)

        let root = makeRootView()

        if window == nil {
            // The host is deliberately the full island size even at rest.
            // It is transparent and click-through outside the visible notch,
            // but its screen origin never changes during hover. Resizing this
            // host from the small notch frame was the measured 105pt sideways
            // jump users saw before the SwiftUI surface had a chance to grow.
            let initialFrame = geometry.windowFrame(
                expanded: true,
                collapsedContentSize: collapsedContentSize(),
                expandedContentSize: hostContentSize()
            )
            let win = NotchWindow(contentRect: initialFrame)
            let container = NotchContainerView(metrics: metrics)
            // `rendersLargeContent`, not `isExpanded`. A peek never sets
            // `isExpanded`, so this fed `false` into the hit test while a peek
            // was on screen — the rule then measured against the *collapsed*
            // rect, decided the ✕ was outside the pill, and returned nil, so
            // the click went to whatever was behind it. This is the layer that
            // actually decides; the passthrough flag and `acceptsFirstMouse`
            // are both upstream of it and could not save a click it rejected.
            container.isExpandedProvider = { [weak self] in self?.rendersLargeContent ?? false }
            container.collapsedContentSizeProvider = { [weak self] in self?.collapsedContentSize() ?? .zero }
            container.expandedContentSizeProvider = { [weak self] in self?.expandedContentSize() ?? .zero }
            container.onSpacePressed = { [weak self] in self?.nowPlaying.togglePlayPause() }
            container.onUndoShelfFiling = { [weak self] in self?.shelf.undoLastFiling() }
            container.onPillEngaged = { [weak self] in self?.engagePill(takeKey: true) }
            container.onDropFiles = { [weak self] urls in
                guard let self else { return }
                let before = self.shelf.items.count
                self.shelf.add(urls: urls)
                LogStore.shelf("drop: \(urls.count) url(s) — items \(before) -> \(self.shelf.items.count)"
                    + " [\(urls.map(\.lastPathComponent).joined(separator: ", "))]")
                // Land on the card that can actually show the result.
                self.state.focusExpandedDeck(kind: "shelf")
            }
            container.onDragTargetingChanged = { [weak self] targeting in
                guard let self else { return }
                self.shelf.isDropTargeted = targeting
                // Switch as the drag *arrives*, so the drop zone is on screen
                // before the file is released rather than after.
                if targeting { self.state.focusExpandedDeck(kind: "shelf") }
                // Keep the pill open while a drag hovers; collapse (with grace)
                // when it leaves, mirroring hover behavior.
                targeting ? self.pointerEnteredHot() : self.pointerExitedHot()
            }

            let hosting = PassthroughHostingView(rootView: root)
            hosting.acceptsScreenPoint = { [weak self] point in
                self?.container?.isPointOnInteractivePill(point) ?? false
            }
            hosting.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: container.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            win.contentView = container
            self.window = win
            self.container = container
        } else {
            container?.metrics = metrics
            container?.collapsedContentSizeProvider = { [weak self] in self?.collapsedContentSize() ?? .zero }
            container?.expandedContentSizeProvider = { [weak self] in self?.expandedContentSize() ?? .zero }
            if let hosting = container?.subviews.first as? PassthroughHostingView<NotchRootView> {
                hosting.rootView = root
                hosting.acceptsScreenPoint = { [weak container] point in
                    container?.isPointOnInteractivePill(point) ?? false
                }
            }
        }

        applyWindowFrame(animated: false)
        if state.replyCompose != nil, window?.isVisible == false {
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFrontRegardless()
        }
        if fadesIn, let window {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NotchMotion.displayArrivalDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().alphaValue = 1
            }
        }
        container?.refreshTracking()
        updateMousePassthrough(pointerInHotZone: expandHoverScreenRect().contains(NSEvent.mouseLocation))

        // Screenshot/inspection aid: start expanded so the pill is visible.
        if Diagnostics.forceExpand { state.setExpanded(true) }
        Diagnostics.seedShelfIfRequested(shelf)
    }

    private func collapsedContentSize() -> CGSize {
        let chips = NotchContentSnapshot.collapsedChips(
            state: state, shelf: shelf, timer: TimerStore.shared, settings: AppSettings.shared
        )
        let strip = NotchContentSnapshot.agentStrip(state: state, settings: AppSettings.shared)
        return NotchContentLayout.collapsedLayout(metrics: metrics, chips: chips,
                                                  showsAgentStrip: strip != nil,
                                                  showsPlanWindows: strip?.showsPlanWindows == true).size
    }

    private func hostContentSize() -> CGSize {
        // Reserve the widest strip while active so clock-only provider changes
        // cannot outgrow the native host between published state updates.
        let strip = NotchContentSnapshot.agentStrip(state: state, settings: AppSettings.shared)
        return NotchContentLayout.hostSize(expanded: expandedContentSize(), metrics: metrics,
                                           reservesAgentStrip: strip != nil)
    }

    private func expandedContentSize() -> CGSize {
        if state.updateProgress != nil { return NotchContentLayout.updateLayout(metrics: metrics).size }
        if let compose = state.replyCompose {
            return NotchContentLayout.replyComposeLayout(
                metrics: metrics,
                hasQuestion: compose.contextText != nil
            ).size
        }
        if !state.devReadyAlerts.isEmpty { return devReadyContentSize() }
        let activities = NotchContentSnapshot.expandedActivities(
            state: state, shelf: shelf, timer: TimerStore.shared, settings: AppSettings.shared
        )
        return NotchContentLayout.expandedDeckSize(metrics: metrics, activities: activities)
    }

    private func devReadyContentSize() -> CGSize {
        let alerts = state.renderedDevReadyAlerts
        guard !alerts.isEmpty else {
            return CGSize(width: metrics.notchWidth + 96, height: metrics.notchHeight + metrics.topGap + 54)
        }
        if alerts.contains(where: { $0.kind == .waiting }) {
            return NotchContentLayout.waitingLayout(metrics: metrics, alerts: alerts).size
        }
        return NotchContentLayout.devReadyLayout(metrics: metrics, alerts: alerts).size
    }

    /// A shrink waiting for the collapse animation to finish. Cancelled by any
    /// later frame change, so a peek arriving mid-collapse resizes at once
    /// rather than being clipped by a stale pending shrink.
    private var pendingShrink: DispatchWorkItem?

    private func applyWindowFrame(animated: Bool) {
        guard let geometry, let window else { return }
        // `replyCompose` must be here: the SwiftUI tree and `contentLayout` both
        // size for the composer, so omitting it hands them a collapsed window and
        // clips the composer to nothing. Reachable whenever a late send error
        // reopens the composer after the pill has already collapsed.
        let expanded = state.isExpanded || !state.devReadyAlerts.isEmpty
            || state.updateProgress != nil || state.replyCompose != nil
        // Keep one stable, transparent coordinate space for both states. The
        // visible background interpolates inside it; AppKit never moves the
        // physical notch's origin underneath that animation.
        let frame = geometry.windowFrame(
            expanded: true,
            collapsedContentSize: collapsedContentSize(),
            expandedContentSize: hostContentSize()
        )
        updateHotZones(geometry: geometry, windowFrame: frame)
        // Growing is applied at once — SwiftUI needs the room before it can
        // animate into it, which is why opening always looked right.
        //
        // Shrinking has to wait for that animation to finish. The window is the
        // clip rect for everything SwiftUI draws, so cutting it to the collapsed
        // size on the same runloop turn amputates the surface mid-collapse: the
        // caption vanishes instantly and the pill appears to snap rather than
        // retract. Invisible while the width barely moved between states;
        // captions swing it from ~389 to ~1058 and made the snap obvious.
        pendingShrink?.cancel()
        pendingShrink = nil
        let current = window.frame
        let shrinking = frame.width < current.width - 0.5 || frame.height < current.height - 0.5
        if shrinking, animated {
            let item = DispatchWorkItem { [weak self] in
                guard let self, let window = self.window else { return }
                self.pendingShrink = nil
                window.setFrame(frame, display: true)
                self.updateMousePassthrough(
                    pointerInHotZone: self.expandHoverScreenRect().contains(NSEvent.mouseLocation))
            }
            pendingShrink = item
            // The duration the surface is *actually* animating with, not a
            // constant: a long caption collapses over a longer interval, and
            // the hover spring has its own settling time. Shrinking the window
            // on a shorter schedule would clip the tail of the animation, the
            // exact snap this defer exists to prevent.
            DispatchQueue.main.asyncAfter(deadline: .now() + state.windowShrinkDelay, execute: item)
            MotionTrace.record("defer shrink to \(MotionTrace.rect(frame))")
            return
        }
        // Nothing to resize. Worth checking because this runs on *every*
        // publish that can change the layout — media position, CPU, battery,
        // each quota poll — and almost none of them actually move the window.
        // `setFrame(display: true)` forces a redraw of the whole overlay
        // whether or not the rect differs, so the common case was paying for a
        // resize that resolved to the same numbers many times a minute.
        if abs(frame.width - current.width) < 0.5,
           abs(frame.height - current.height) < 0.5,
           abs(frame.origin.x - current.origin.x) < 0.5,
           abs(frame.origin.y - current.origin.y) < 0.5 {
            updateMousePassthrough(
                pointerInHotZone: expandHoverScreenRect().contains(NSEvent.mouseLocation))
            return
        }
        // Keep the overlay's coordinate space fixed while SwiftUI animates the
        // surface. Animating the NSWindow as well makes the starting notch move
        // underneath the path, which is why previous attempts looked like a
        // panel resize instead of an expansion from the hardware notch.
        window.setFrame(frame, display: true)
        MotionTrace.record("set expanded=\(expanded) target=\(MotionTrace.rect(frame)) actual=\(MotionTrace.rect(window.frame))")
        updateMousePassthrough(pointerInHotZone: expandHoverScreenRect().contains(NSEvent.mouseLocation))
    }

    private func beginMotionTrace(direction: String) {
        guard MotionTrace.enabled else { return }
        motionTraceTimer?.invalidate()
        motionTraceStartedAt = Date()
        MotionTrace.record("begin \(direction)")
        motionTraceTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self, let started = self.motionTraceStartedAt else {
                timer.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(started)
            guard elapsed <= 0.7 else {
                MotionTrace.record("end")
                timer.invalidate()
                return
            }
            let windowFrame = self.window?.frame ?? .zero
            let hostBounds = self.container?.bounds ?? .zero
            let mouse = NSEvent.mouseLocation
            MotionTrace.record(String(
                format: "t=%.3f progress=%.2f window=%@ host=%@ mouse=(%.1f,%.1f)",
                elapsed, self.state.expansionProgress,
                MotionTrace.rect(windowFrame), MotionTrace.rect(hostBounds), mouse.x, mouse.y
            ))
        }
    }

    // MARK: - Hover logic

    private static let logHover = ProcessInfo.processInfo.environment["NOTCHPILL_LOG_HOVER"] == "1"

    private func handleHoverTick() {
        // Screenshot/visual-inspection mode must remain open even though the
        // pointer is not sitting in the normal hover zone.
        if Diagnostics.forceExpand {
            if !state.isExpanded { state.setExpanded(true) }
            return
        }
        let mouse = NSEvent.mouseLocation
        let overPill = isPointerOverPill(mouse)

        if isPointerInBrowserFlank(mouse), !overPill, !state.isExpanded, !pillEngaged {
            expandWorkItem?.cancel()
            expandWorkItem = nil
            arming.disarm()
            hotZoneKeys.updatePointerInHotZone(false)
            updateMousePassthrough(pointerInHotZone: false)
            // This branch returns early, and it is reachable while a peek is
            // held: move the pointer from the peek straight out to a browser
            // tab and the hold would never be released, so the peek would sit
            // there until something else dismissed it.
            updatePeekHover(overPill: false)
            return
        }

        // Clicks follow geometry — someone can click the pill without wiggling
        // the mouse first. Keys follow the movement latch, so a peek that grew
        // under a parked cursor can't eat the Space of whoever is typing.
        let inZone = shouldArmShortcuts(at: mouse)
        hotZoneKeys.updatePointerInHotZone(arming.update(point: mouse, inZone: inZone))
        updateMousePassthrough(pointerInHotZone: inZone)
        updatePeekHover(overPill: overPill)
    }

    /// Hold a peek open while the pointer rests on it.
    ///
    /// Uses the raw geometry rather than the movement-latched `inZone`: that
    /// latch exists so a peek growing under a parked cursor cannot steal
    /// keyboard shortcuts, and it would be wrong here — a parked cursor over a
    /// peek is exactly the case worth holding open.
    private func updatePeekHover(overPill: Bool) {
        let hovering = overPill && state.devReadyAlerts.contains { $0.kind == .finished }
        guard peekHold.setHovered(hovering) else { return }
        if peekHold.holdsPeek {
            devReadyDismissItem?.cancel()
            devReadyDismissItem = nil
            LogStore.log("peek", "hold (hover)")
        } else {
            // Full duration, not the remainder. Coming back from a hover means
            // you just finished reading; a peek that vanishes 200ms later
            // because the old timer had nearly expired reads as a glitch.
            LogStore.log("peek", "release (hover) — fade timer restarted")
            scheduleDevReadyDismiss()
        }
    }

    /// Explicit sticky hold, from clicking a row that has nowhere else to go.
    private func togglePeekPin(_ alert: DevReadyAlert) {
        let nowPinned = !peekHold.isPinned(alert.id)
        _ = peekHold.togglePin(alert.id)
        state.setPeekPinned(nowPinned, id: alert.id)
        LogStore.log("peek", nowPinned ? "pinned" : "unpinned (dismissing)")
        guard nowPinned else {
            // Releasing is a decision, not a lapse of attention: you are done
            // with this row, so it goes now rather than waiting out another
            // full fade. Handing it back to the timer would have felt broken
            // in the one case that always applies — you have to be *on* the
            // row to click it, so hover would hold it open anyway, and nothing
            // would happen until you moved the mouse away.
            dismissDevReady(id: alert.id)
            return
        }
        devReadyDismissItem?.cancel()
        devReadyDismissItem = nil
    }

    /// Opens the pill.
    ///
    /// - Parameter takeKey: whether to pull keyboard focus to the overlay.
    ///   Only ever true for a click, and the distinction is the whole point.
    ///   `NotchWindow.canBecomeKey` is true so SwiftUI buttons can be clicked
    ///   without activating the app — but `makeKey()` on a peek *arriving*
    ///   takes the keyboard away from whatever the user is typing in, for a
    ///   notification they did not ask for and may not have looked at. Typing
    ///   stops dead until the peek fades. Nobody clicked, so nobody asked for
    ///   the keyboard.
    ///
    ///   The reply composer still takes key explicitly when it opens, which is
    ///   the one place typing into the notch is meant to happen.
    private func engagePill(takeKey: Bool) {
        guard geometry != nil else { return }
        // Refreshed when the pill opens rather than on a timer: the figures are
        // only ever read here, and scanning transcripts nobody is looking at is
        // work for nothing. The store rate-limits itself regardless.
        if AppSettings.shared.showTokenUsage {
            TokenUsageStore.shared.refresh(period: AppSettings.shared.resolvedTokenPeriod)
        }
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
        expandWorkItem?.cancel()
        expandWorkItem = nil
        prioritizeUrgentDeckCardOnOpen()
        pillEngaged = true
        state.setExpanded(true)
        hotZoneKeys.updatePointerInHotZone(true)
        hotZoneKeys.ensureShortcutCaptureReady()
        applyWindowFrame(animated: true)
        window?.orderFrontRegardless()
        if takeKey { window?.makeKey() }
    }

    /// Gives the keyboard back once nothing in the pill is using it. Called
    /// when something that was ends: the pill, a composer, a capture, a hold.
    ///
    /// A click makes the panel key, and a nonactivating panel stays key until
    /// something else is clicked: the app behind it still looks frontmost while
    /// everything typed goes to a closed notch, where Space toggles playback.
    ///
    /// An open pill gives it back too. After Esc in the composer the pointer
    /// is often still on the pill, and a panel left key there would take the
    /// next digit typed as an answer to the waiting question.
    private func returnKeyboardIfIdle() {
        guard let window, window.isKeyWindow, state.replyCompose == nil,
              !interactionHold, keyboardCaptureObserver == nil,
              !overviewHasKeyboard else { return }
        // With NotchPill itself in front (Settings is open), the keyboard
        // belongs to that window rather than to another app.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
           let other = NSApp.orderedWindows.first(where: {
               $0 !== window && $0.isVisible && $0.canBecomeMain
           }) {
            other.makeKey()
        } else {
            NSApp.deactivate()
        }
    }

    /// Hovering the notch inside another app's full-screen window reveals that
    /// window's title bar along with the menu bar, and macOS leaves it revealed
    /// while the pointer rests up there -- which, once the pill has collapsed,
    /// just means a bar sitting over the app's tabs.
    ///
    /// The title bar belongs to that app, so NotchPill cannot hide it directly.
    /// Re-activating the owning application makes macOS re-evaluate the
    /// full-screen chrome, which retracts it. The app is already frontmost, so
    /// this is a nudge rather than an app switch -- nothing the user sees moves
    /// except the bar they wanted gone.
    private func retractFullScreenChromeIfNeeded() {
        guard AppSettings.shared.retractFullScreenChrome else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            LogStore.log("notch", "fullscreen: no other frontmost app")
            return
        }
        guard hasFullScreenWindow(pid: front.processIdentifier) else {
            LogStore.log("notch", "fullscreen: \(front.localizedName ?? "?") has no full-screen window")
            return
        }
        LogStore.log("notch", "fullscreen: retracting chrome for \(front.localizedName ?? "?")")
        // The panel sits at menu-bar level and joins every space, so while it is
        // on screen the window server can treat the top strip as occupied and
        // hold the revealed title bar there. Taking it away for a beat is what
        // actually lets the bar go; re-activating the owner alone did not.
        dipPointerThroughTitleBar()

    }

    /// Moves the pointer a few points into the revealed title bar and straight
    /// back, so the owning app sees the mouse-enter and mouse-exit pair it is
    /// waiting for.
    ///
    /// The bar hides on the pointer leaving *its* window. A pointer that only
    /// ever hovered the notch never entered it, so the app has nothing to react
    /// to and the bar sits over the tabs until you go and touch it. Nothing
    /// NotchPill does to its own window changes that -- re-activating the owner
    /// and taking the panel off screen were both tried and neither works.
    ///
    /// Moving someone's cursor is a real intrusion, so this is opt-in, scoped
    /// to a collapse over a full-screen window, and puts the pointer back where
    /// it was within about 60ms. It is skipped outright while a mouse button is
    /// down, where a dip would corrupt a drag rather than merely surprise.
    private func dipPointerThroughTitleBar() {
        guard NSEvent.pressedMouseButtons == 0 else { return }
        guard !isDippingPointer, Date() >= nextDipAllowedAt else { return }
        guard let screen = geometry?.screen else { return }
        isDippingPointer = true
        // One dip per collapse at most. Without a floor, a dip that fails to
        // dismiss the bar simply runs again on the next collapse it causes.
        nextDipAllowedAt = Date().addingTimeInterval(Self.dipCooldown)
        let origin = NSEvent.mouseLocation
        // Cocoa measures from the bottom of the primary screen, Core Graphics
        // from its top, so every warp coordinate flips through that height --
        // not through this screen's, which is only the same on the primary one.
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let flipped = CGPoint(x: origin.x, y: primaryMaxY - origin.y)
        let target = CGPoint(x: origin.x,
                             y: primaryMaxY - screen.frame.maxY + Self.titleBarDipDepth)

        CGWarpMouseCursorPosition(target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            CGWarpMouseCursorPosition(flipped)
            // The warp suppresses real mouse input briefly; without this the
            // next hand movement is swallowed and the pointer feels stuck.
            CGAssociateMouseAndMouseCursorPosition(1)
            // Stay deaf to hover for a beat longer than the warp: the monitor
            // polls, so the pointer can still be read at the dip position for
            // a tick or two after it has actually been put back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.isDippingPointer = false
            }
        }
    }

    /// How far into the title bar the pointer dips. Enough to land inside the
    /// bar (33pt on this display) without reaching the tabs below it.
    private static let titleBarDipDepth: CGFloat = 16

    /// True while a dip is in flight, so hover is ignored for its duration.
    private var isDippingPointer = false
    private var nextDipAllowedAt = Date.distantPast
    private static let dipCooldown: TimeInterval = 1.5

    /// True when the app owns a full-screen window.
    ///
    /// A full-screen window is *not* the size of its screen: it starts below
    /// the menu-bar strip, so on a 1470x956 display it measures 1470x923 at
    /// y=33. Matching the screen size exactly finds nothing, which is why this
    /// matches the width and allows the height to fall short by a menu bar.
    private func hasFullScreenWindow(pid: pid_t) -> Bool {
        guard let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return false }
        let screens = NSScreen.screens.map(\.frame.size)
        for window in info {
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let w = bounds["Width"], let h = bounds["Height"] else { continue }
            if screens.contains(where: {
                abs($0.width - w) < 2 && h >= $0.height - Self.menuBarStripAllowance && h <= $0.height + 2
            }) {
                return true
            }
        }
        return false
    }

    /// How far short of the screen height a full-screen window may fall and
    /// still count: the menu-bar strip it sits below, with room to spare.
    private static let menuBarStripAllowance: CGFloat = 60

    /// Skip a track, and aim the card transition the same way first.
    ///
    /// Order matters: the direction has to be set before the new track reaches
    /// the view, or the card animates using the previous one's direction.
    private func advanceTrack(by offset: Int) {
        state.noteMediaAdvance(offset)
        if offset >= 0 { nowPlaying.next() } else { nowPlaying.previous() }
    }

    /// When the compact island is open, Left/Right navigate its pages. The
    /// same keys retain their established media controls while the island is
    /// collapsed, so a parked pointer never changes agent context by accident.
    private func handleNextShortcut() {
        guard state.isExpanded,
              state.updateProgress == nil,
              state.replyCompose == nil,
              state.devReadyAlerts.isEmpty else {
            advanceTrack(by: 1)
            return
        }
        state.moveExpandedDeckPage(by: 1, kinds: expandedDeckActivityKinds())
    }

    private func handlePreviousShortcut() {
        guard state.isExpanded,
              state.updateProgress == nil,
              state.replyCompose == nil,
              state.devReadyAlerts.isEmpty else {
            advanceTrack(by: -1)
            return
        }
        state.moveExpandedDeckPage(by: -1, kinds: expandedDeckActivityKinds())
    }

    private func expandedDeckActivityKinds() -> [String] {
        NotchContentSnapshot.expandedActivities(
            state: state, shelf: shelf, timer: TimerStore.shared,
            settings: AppSettings.shared
        ).map(\.kind)
    }

    /// Priority only applies at the beginning of an open. Once the person has
    /// navigated, `expandedDeckKind` preserves their choice through all live
    /// updates. A failed build is the one deck status worth surfacing first;
    /// waiting agents are already first in the activity order.
    private func prioritizeUrgentDeckCardOnOpen() {
        guard !state.isExpanded,
              state.devReadyAlerts.isEmpty,
              state.updateProgress == nil,
              state.replyCompose == nil else { return }
        let activities = NotchContentSnapshot.expandedActivities(
            state: state, shelf: shelf, timer: TimerStore.shared,
            settings: AppSettings.shared
        )
        guard let urgentIndex = activities.firstIndex(where: { activity in
            guard case .ci(let runs) = activity else { return false }
            return runs.contains { $0.state == .failed }
        }) else { return }
        state.selectExpandedDeckPage(urgentIndex, kinds: activities.map(\.kind))
    }

    /// True whenever the pill is drawn at its larger size — hovered, engaged,
    /// or showing something that took over the window on its own.
    ///
    /// A peek is the case that mattered: it never sets `isExpanded`, so click
    /// targeting fell back to the *collapsed* rect while a 380pt-wide peek was
    /// on screen. Its ✕ sits past the right edge of that rect, so the window
    /// declared itself click-through and the press went to whatever was
    /// underneath. Intermittent, because the container's own tracking rects
    /// covered it whenever they had been refreshed in time.
    var rendersLargeContent: Bool {
        state.isExpanded
            || pillEngaged
            || !state.devReadyAlerts.isEmpty
            || state.replyCompose != nil
            || state.updateProgress != nil
    }

    private func isPointerOverPill(_ point: NSPoint) -> Bool {
        if container?.isPointOnInteractivePill(point) == true { return true }
        guard geometry != nil else { return false }
        let large = rendersLargeContent
        let pad: CGFloat = large ? 16 : 10
        let rect = large ? expandedInteractionRect() : collapsedInteractionRect()
        return rect.insetBy(dx: -pad, dy: -pad).contains(point)
    }

    /// Whether a click belongs to the pill. Unlike hover, this gets no padding:
    /// the window carries transparent overshoot room around the card, and a
    /// padded rect would swallow clicks meant for whatever is beneath it.
    private func isPointerOnPillBody(_ point: NSPoint) -> Bool {
        Self.capturesClick(
            containerAccepts: container?.isPointOnInteractivePill(point) == true,
            largeContent: geometry != nil && rendersLargeContent,
            bodyRect: expandedInteractionRect(),
            point: point
        )
    }

    /// Pure form of `isPointerOnPillBody`. The container's rects are
    /// authoritative when current; the body rect covers a peek that has just
    /// arrived and is not in them yet.
    nonisolated static func capturesClick(containerAccepts: Bool, largeContent: Bool,
                              bodyRect: CGRect, point: NSPoint) -> Bool {
        if containerAccepts { return true }
        return largeContent && bodyRect.contains(point)
    }

    /// Live answer for a key action: geometry and the movement latch. The
    /// event tap reads its cached hover state; queued actions reach this on main.
    @discardableResult
    private func refreshShortcutArming(at point: NSPoint = NSEvent.mouseLocation) -> Bool {
        arming.update(point: point, inZone: shouldArmShortcuts(at: point))
    }

    private func shouldArmShortcuts(at point: NSPoint = NSEvent.mouseLocation) -> Bool {
        guard let geometry else { return false }
        if state.isExpanded {
            if pillEngaged { return true }
            return isPointerOverPill(point)
        }
        if isPointerInBrowserFlank(point) { return false }
        return collapsedInteractionRect().insetBy(dx: -12, dy: -10).contains(point)
            || geometry.notchRect.insetBy(dx: -10, dy: -8).contains(point)
    }

    private func isPointerInBrowserFlank(_ point: NSPoint) -> Bool {
        guard let screen = geometry?.screen else { return false }
        return NotchGeometry.pointIsInBrowserFlank(point, on: screen)
    }

    private func pointerEnteredHot() {
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
        expandWorkItem?.cancel()
        hotZoneKeys.updatePointerInHotZone(true)
        hotZoneKeys.ensureShortcutCaptureReady()
        if Self.logHover { print("HOVER enter -> expand in \(hoverExpandDelay)s") }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let mouse = NSEvent.mouseLocation
            guard !self.isPointerInBrowserFlank(mouse) else { return }
            guard self.expandHoverScreenRect().insetBy(dx: -6, dy: -4).contains(mouse) else {
                return
            }
            self.activateExpandedHotZone()
        }
        expandWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverExpandDelay, execute: item)
    }

    private func activateExpandedHotZone() {
        expandWorkItem = nil
        guard geometry != nil, !isPointerInBrowserFlank(NSEvent.mouseLocation) else { return }
        if Self.logHover { print("HOVER expand @\(String(format: "%.3f", Date().timeIntervalSince1970))") }
        prioritizeUrgentDeckCardOnOpen()
        state.setExpanded(true)
        hotZoneKeys.updatePointerInHotZone(true)
        hotZoneKeys.ensureShortcutCaptureReady()
        applyWindowFrame(animated: true)
        window?.orderFrontRegardless()
    }

    /// Hands the keyboard to a field drawn inside the pill.
    ///
    /// The panel is nonactivating, so taking key focus does not switch apps.
    /// Losing key focus ends the capture: without that, clicking away leaves
    /// the interaction hold set and the pill propped open with nothing in it.
    func setKeyboardCapture(_ on: Bool) {
        // A click can land on a card in the same moment something covers it.
        if on, state.deckIsCovered {
            endCardFields()
            return
        }
        // The reply composer suspends these too. Honour whichever still wants
        // them suspended rather than clobbering the other's state.
        hotZoneKeys.suspended = on || state.replyCompose != nil
        // Before the hold: releasing that may hand the keyboard back, which
        // waits for any capture to be over.
        if !on, let observer = keyboardCaptureObserver {
            NotificationCenter.default.removeObserver(observer)
            keyboardCaptureObserver = nil
        }
        setInteractionHold(on)
        if on {
            window?.makeKeyAndOrderFront(nil)
            if keyboardCaptureObserver == nil, let window {
                keyboardCaptureObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification, object: window, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in self?.endCardCapture() }
                }
            }
        }
    }

    /// Ends whichever card's capture is running, on the card as well as here.
    /// For everything that takes the card away without its own close button:
    /// another page, the overview, the pill closing, a click elsewhere.
    private func endCardCapture() {
        guard keyboardCaptureObserver != nil else { return }
        endCardFields()
        setKeyboardCapture(false)
    }

    /// The overview takes over the keyboard from a card's field: Esc closes it,
    /// which only works while the panel is key.
    private func setDeckOverview(_ showing: Bool) {
        isShowingDeckOverview = showing
        if showing { endCardCapture() } else { returnKeyboardIfIdle() }
    }

    private var isShowingDeckOverview = false
    /// Not once the pill has closed or something is drawn over the overview.
    private var overviewHasKeyboard: Bool {
        isShowingDeckOverview && state.isExpanded && !state.deckIsCovered
    }

    private func endCardFields() {
        ClipboardStore.shared.endSearch()
        TerminalStore.shared.setFocused(false)
    }

    private var keyboardCaptureObserver: NSObjectProtocol?

    /// Explicit interactions and AppKit menu tracking overlap during the
    /// right-click -> destination picker handoff. Neither may release the other.
    private var interactionHolds = NotchInteractionHold()
    private var interactionHold: Bool { interactionHolds.isHeld }

    func setInteractionHold(_ hold: Bool) {
        let wasHeld = interactionHold
        interactionHolds.manual = hold
        applyInteractionHoldChange(wasHeld: wasHeld)
    }

    @objc private func menuTrackingBegan(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let wasHeld = interactionHold
        interactionHolds.begin(menu)
        applyInteractionHoldChange(wasHeld: wasHeld)
    }

    @objc private func menuTrackingEnded(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let wasHeld = interactionHold
        interactionHolds.end(menu)
        applyInteractionHoldChange(wasHeld: wasHeld)
    }

    private func applyInteractionHoldChange(wasHeld: Bool) {
        guard interactionHold != wasHeld else { return }
        if interactionHold {
            collapseWorkItem?.cancel()
            collapseWorkItem = nil
            pillEngaged = true
        } else {
            pointerExitedHot()
            // Whatever ended during the hold left the keyboard here. Next
            // turn, so a menu's action can take a hold of its own first.
            DispatchQueue.main.async { [weak self] in self?.returnKeyboardIfIdle() }
        }
    }

    private func pointerExitedHot() {
        if interactionHold { return }
        let mouse = NSEvent.mouseLocation
        if isPointerOverPill(mouse) {
            return
        }
        if pillEngaged, expandedInteractionRect().insetBy(dx: -14, dy: -12).contains(mouse) {
            return
        }
        // Leaving is judged more tightly than arriving. The entry zone is
        // padded, and that padding *grows* as the pill shrinks (a smaller pill
        // needs a relatively bigger target) — so at 75% the old exit test held
        // the pill open for roughly 27pt past its own edge, which reads as the
        // notch refusing to go away. Proper hysteresis keeps the generous zone
        // for arriving and uses the pill itself, already padded by
        // `isPointerOverPill`, for leaving.
        if expandHoverScreenRect().contains(mouse) {
            return
        }
        // The browser flank only keeps the pill from opening. Leaving toward a
        // tab is still leaving.
        expandWorkItem?.cancel()
        expandWorkItem = nil
        collapseWorkItem?.cancel()
        // Genuinely left the pill: the next Space belongs to whatever the
        // person is actually typing in.
        arming.disarm()
        if Self.logHover { print("HOVER exit -> collapse in \(collapseGrace)s") }
        // 0.35 was tuned to stop the pill flickering shut on a mouse crossing
        // it, but the exit test is tighter now, so the grace no longer has to
        // carry that on its own — and a third of a second after you have
        // already looked away is long enough to notice.
        let grace = state.isExpanded ? 0.18 : collapseGrace
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.interactionHold { return }
            let mouse = NSEvent.mouseLocation
            if self.isPointerOverPill(mouse) {
                return
            }
            if self.pillEngaged,
               self.expandedInteractionRect().insetBy(dx: -14, dy: -12).contains(mouse) {
                return
            }
            if Self.logHover { print("HOVER collapse fired @\(String(format: "%.3f", Date().timeIntervalSince1970))") }
            self.pillEngaged = false
            self.state.setExpanded(false)
            self.applyWindowFrame(animated: true)
            self.retractFullScreenChromeIfNeeded()
        }
        collapseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + grace, execute: item)
    }

    /// Hover target — wider while expanded so clicks and shortcuts stay active.
    ///
    /// The padding is divided by the user's size setting. It used to be a flat
    /// 14/10pt at every size, which meant shrinking the pill shrank the target
    /// *and* left the same absolute slack — so the forgiveness you actually feel
    /// got smaller twice over, and the pointer slipped out while reaching for a
    /// control. Dividing keeps the margin constant relative to the pill.
    private func expandHoverScreenRect() -> CGRect {
        guard let geometry else { return .zero }

        let pad = Self.hoverPadding(forUserScale: metrics.userScale)

        if state.isExpanded || pillEngaged {
            return expandedInteractionRect().insetBy(dx: -pad.x, dy: -pad.y)
        }

        let notch = geometry.notchRect.insetBy(dx: -pad.collapsedX, dy: -pad.collapsedY)
        let pillSize = collapsedContentSize()
        let belowHeight = max(0, pillSize.height - geometry.notchRect.height)
        guard belowHeight > 0 else { return notch }

        let belowBody = CGRect(
            x: geometry.notchRect.midX - pillSize.width / 2,
            y: geometry.screen.frame.maxY - pillSize.height,
            width: pillSize.width,
            height: belowHeight
        )
        return notch.union(belowBody)
    }

    /// Hover slack for a given size. Never *less* than the original padding —
    /// enlarging the pill should not make it fussier to hover than it was.
    nonisolated static func hoverPadding(forUserScale scale: CGFloat)
        -> (x: CGFloat, y: CGFloat, collapsedX: CGFloat, collapsedY: CGFloat) {
        let s = min(1, max(0.5, scale))     // guard a corrupt or huge setting
        return (14 / s, 10 / s, 10 / s, 6 / s)
    }

    private func collapsedInteractionRect() -> CGRect {
        guard let geometry else { return .zero }
        let size = collapsedContentSize()
        let width = max(size.width, geometry.notchRect.width + 48)
        let height = max(size.height, geometry.notchRect.height + 60)
        return CGRect(
            x: geometry.notchRect.midX - width / 2,
            y: geometry.screen.frame.maxY - height,
            width: width,
            height: height
        )
    }

    private func expandedInteractionRect() -> CGRect {
        guard let geometry else { return .zero }
        let size = expandedContentSize()
        return CGRect(
            x: geometry.notchRect.midX - size.width / 2,
            y: geometry.screen.frame.maxY - size.height,
            width: size.width,
            height: size.height
        )
    }

    private func updateHotZones(geometry: NotchGeometry, windowFrame: CGRect) {
        menuBarStrip = NotchGeometry.menuBarStrip(for: geometry.screen)
        collapsedHotZone = collapsedInteractionRect()
        expandedHotZone = expandedInteractionRect()

        if Self.logHover {
            print("HOTZONE collapsed=\(collapsedHotZone) expanded=\(expandedHotZone) menuBar=\(menuBarStrip)")
        }
    }

    /// Collapsed: pass all clicks through to apps below (Brave tabs, etc.).
    /// Expanded: capture clicks only over the pill body — never over browser tab flanks.
    private func updateMousePassthrough(pointerInHotZone: Bool) {
        guard let window, let container, let geometry else {
            return
        }

        let mouse = NSEvent.mouseLocation

        // Browser tab flanks — pass through unless clicking the pill itself.
        //
        // "Itself" has to include a peek. A peek is far wider than the notch,
        // so its right-hand controls — the ✕ and the reply button — sit out in
        // the flank, and asking only the container's tracking rects (which a
        // just-arrived peek may not be in yet) declared them click-through.
        // That is the whole of "the ✕ doesn't work sometimes".
        if NotchGeometry.pointIsInBrowserFlank(mouse, on: geometry.screen),
           !isPointerOnPillBody(mouse) {
            window.ignoresMouseEvents = true
            return
        }

        // Menu bar strip always passes through (clock, Wi‑Fi, NotchPill icon, etc.).
        if menuBarStrip.contains(mouse), !isPointerOnPillBody(mouse) {
            window.ignoresMouseEvents = true
            return
        }

        if !rendersLargeContent {
            // Hover is entirely screen-coordinate driven. The compact island
            // therefore never needs to own a mouse event, and claiming its
            // generous hover rect made browser tabs beneath the physical notch
            // (and just beside it) impossible to activate.
            window.ignoresMouseEvents = true
            return
        }

        window.ignoresMouseEvents = !isPointerOnPillBody(mouse)
    }

    // MARK: - Dev ready pings

    /// Bring forward whatever app a session is running in.
    ///
    /// Cursor carries its own bundle id; a terminal agent has none on disk, so
    /// the process tree is walked instead — see `AgentSessionLocator`. Collapse
    /// the pill either way: leaving it hovering over the window you just asked
    /// to see defeats the purpose.
    private func focusAgentSession(_ session: AgentSession) {
        // Logged at entry, before anything can go wrong. Without this, "the tap
        // did nothing" and "the tap never reached here" read identically from
        // outside — which is precisely how the jump stayed broken through two
        // rounds of fixes aimed at code that was never being run.
        LogStore.log("focus", "row tapped: \(session.displayName) "
                     + "locator=\(session.locatorId ?? session.id) "
                     + "dir=\(session.directory ?? "-")")
        // Prefer an app that is actually running: a desktop agent lists more
        // than one candidate bundle id, and activating one that is merely
        // installed would launch a second copy rather than show you the work.
        let fallback = session.fallbackAppBundleIds.first {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first != nil
        } ?? session.fallbackAppBundleIds.first
        AgentSessionLocator.focus(sessionId: session.locatorId ?? session.id,
                                  fallbackBundleId: fallback,
                                  directory: session.directory,
                                  agent: session.agent,
                                  paneId: session.hostPaneId)
        pillEngaged = false
        state.setExpanded(false)
    }

    /// The repos to watch come from wherever agents are working, so the card
    /// follows you rather than needing configuration.
    func refreshCI(for sessions: [AgentSession]) {
        refreshCI(forDirectories: sessions.compactMap(\.directory))
    }

    private func refreshCI(forDirectories dirs: [String]) {
        guard AppSettings.shared.showExpandedCI else {
            ciRefreshTask?.cancel()
            ciRefreshGeneration &+= 1
            ciRefreshTask = nil
            pendingCIDirectories = nil
            if !state.ciRuns.isEmpty { state.ciRuns = [] }
            return
        }
        // Deliberately called even with no directories: the provider remembers
        // repos for an hour, so CI outlives the session that introduced it.
        if ciRefreshTask != nil {
            pendingCIDirectories = dirs
            return
        }
        let issued = ciRefreshGeneration
        ciRefreshTask = Task { [weak self] in
            guard let self else { return }
            // Filter again on the way out. The provider only ages runs when it
            // fetches, once every 45s, and a two-minute lifetime cannot afford
            // to overshoot by most of a poll interval.
            let runs = CIRun.current(await ciStatus.runs(forDirectories: dirs))
            guard issued == self.ciRefreshGeneration else { return }
            self.ciRefreshTask = nil
            guard !Task.isCancelled, AppSettings.shared.showExpandedCI else { return }
            if runs.count != self.state.ciRuns.count {
                LogStore.log("ci", "\(runs.count) run(s) from \(dirs.count) agent director"
                    + (dirs.count == 1 ? "y" : "ies"))
            }
            self.state.ciRuns = runs
            if let pending = self.pendingCIDirectories {
                self.pendingCIDirectories = nil
                self.refreshCI(forDirectories: pending)
            }
        }
    }

    /// Fills in the agent's last message for a peek that arrived without one.
    ///
    /// A hook signal says an agent finished but never what it said, so the
    /// reply composer had nothing to show above the field — you were
    /// answering a message you could not see. The transcript has it; this
    /// reads it off the main actor and updates the peek in place.
    private func enrichAgentMessage(for alert: DevReadyAlert) {
        guard alert.agentMessage == nil, let sessionId = alert.sessionId,
              !sessionId.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            guard let message = await agentSessions.lastAgentMessage(sessionId: sessionId)
            else { return }
            await MainActor.run {
                self.state.setAgentMessage(message, forAlert: alert.id, session: sessionId,
                                           subagent: alert.subagentId)
            }
        }
    }

    /// Renders a dictated caption as a peek.
    ///
    /// `.finished`, never `.waiting`: a caption is something that happened, not
    /// a question, and a waiting peek carries answer buttons that would type
    /// into whatever terminal was last focused.
    ///
    /// The text is redacted first. This is the display path, which is exactly
    /// what `SecretRedactor` is for — and dictation is a worse case than a
    /// transcript, because people read tokens aloud and the result lands on an
    /// overlay that sits above every window and gets screen-shared.
    nonisolated static func alert(for caption: DictationCaption,
                                  width: CGFloat = NotchContentLayout.devReadyMinWidth,
                                  maxLines: Int = NotchContentLayout.baseTitleMaxLines) -> DevReadyAlert {
        let safe = SecretRedactor.redact(caption.text)
        return DevReadyAlert(
            // Timestamped, so two identical dictations are two peeks rather
            // than one that dedup swallows.
            id: "dictation-\(Int(caption.timestamp.timeIntervalSince1970 * 1000))",
            title: safe,
            subtitle: nil,
            source: "Murmur",
            agent: "murmur",
            bundleId: nil,
            kind: .finished,
            message: safe,
            createdAt: caption.timestamp.timeIntervalSince1970,
            sessionId: nil,
            // No agent to answer and nowhere to send it.
            answerSpec: nil,
            deliverySpec: "none",
            // A caption is a sentence, not a label, so the peek grows to fit
            // what was actually said instead of truncating it.
            // Measured at the width the peek will actually get, so the height
            // budget matches the text instead of leaving a gap under it.
            titleLines: NotchContentLayout.titleLines(for: safe, width: width,
                                                      maxLines: maxLines))
    }

    static let t3ApprovalPollInterval: TimeInterval = 0.4
    static let t3ApprovalMaxAttempts = 20

    func presentDevReady(_ incoming: DevReadyAlert, origin: String = "?") {
        guard AppSettings.shared.showDevReadyPings,
              !devReadyDedup.shouldSuppress(incoming, origin: origin) else { return }
        let lookupID = incoming.subagentId ?? incoming.sessionId
        let initialResolve = T3ThreadMetadata.resolveState(sessionID: lookupID, agent: incoming.knownAgent)
        let metadata: T3ThreadMetadata?
        if case .found(let resolved) = initialResolve {
            metadata = resolved
        } else {
            metadata = nil
        }
        let alert = incoming.named(using: metadata)
        if alert.kind == .finished {
            cancelPendingT3Approvals(for: alert)
        }
        if incoming.isT3MCPApproval {
            cancelPendingT3Approvals(for: alert)
            pendingT3ApprovalChecks[alert.id] = alert
            checkT3Approval(incoming, initialMetadata: metadata, origin: origin)
            return
        }
        showDevReady(alert, origin: origin)
    }

    private func cancelPendingT3Approvals(for newer: DevReadyAlert) {
        for (id, pending) in pendingT3ApprovalChecks where pending.isSameSession(as: newer) {
            if newer.kind == .finished, let pendingTime = pending.createdAt,
               let newerTime = newer.createdAt, newerTime < pendingTime {
                continue
            }
            pendingT3ApprovalChecks.removeValue(forKey: id)
        }
    }

    private func checkT3Approval(_ incoming: DevReadyAlert, initialMetadata: T3ThreadMetadata?, origin: String) {
        let startedAt = Date()
        let lookupID = incoming.subagentId ?? incoming.sessionId
        var resolvedMetadata = initialMetadata
        Self.pollT3Approval(
            attempts: Self.t3ApprovalMaxAttempts,
            interval: Self.t3ApprovalPollInterval,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return self.pendingT3ApprovalChecks[incoming.id] == nil
            },
            check: {
                if resolvedMetadata == nil {
                    guard let lookupID, !lookupID.isEmpty else { return .unavailable }
                    switch T3ThreadMetadata.resolveState(sessionID: lookupID, agent: incoming.knownAgent) {
                    case .found(let meta):
                        resolvedMetadata = meta
                    case .notFound:
                        return .absent
                    case .unavailable:
                        return .unavailable
                    }
                }
                guard let meta = resolvedMetadata else { return .absent }
                return meta.mcpApprovalState(turnID: incoming.turnId, receivedAt: incoming.createdAt)
            },
            onShow: { [weak self] watchForResolution in
                guard let self else { return }
                self.pendingT3ApprovalChecks.removeValue(forKey: incoming.id)
                let alert = incoming.named(using: resolvedMetadata)
                if !watchForResolution {
                    LogStore.log("peek", "T3 MCP approval store unavailable; showing fallback tool=\(alert.toolName ?? "-") session=\(alert.sessionId?.prefix(8) ?? "-")", level: .warn)
                }
                self.showDevReady(alert, origin: origin)
                if watchForResolution, let meta = resolvedMetadata {
                    self.watchT3Approval(alert, metadata: meta)
                }
            },
            onDrop: { [weak self] reason in
                guard let self else { return }
                self.pendingT3ApprovalChecks.removeValue(forKey: incoming.id)
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
                LogStore.log("peek", "suppressed T3 MCP approval (\(reason) after \(elapsed)s) tool=\(incoming.toolName ?? "-") session=\(incoming.sessionId?.prefix(8) ?? "-")")
                if reason == "timeout" {
                    // Release the dedup slot if T3 never projected the row in time,
                    // so a later replay for a slow real approval is not swallowed.
                    self.devReadyDedup.forget(id: incoming.id)
                }
            }
        )
    }

    /// Polls T3's local runtime-request projection for a real pending MCP approval.
    /// Fails open when storage is unavailable, and waits through the full window
    /// before treating an absent or prior-resolved row as auto-approved (so a
    /// quick second approval in the same turn isn't dropped by the first's row).
    @MainActor
    static func pollT3Approval(
        attempts: Int,
        interval: TimeInterval,
        isCancelled: @escaping () -> Bool,
        check: @escaping () -> T3ThreadMetadata.MCPApprovalState,
        onShow: @escaping (_ watchForResolution: Bool) -> Void,
        onDrop: @escaping (_ reason: String) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            guard !isCancelled() else { return }
            switch check() {
            case .pending:
                onShow(true)
            case .unavailable:
                onShow(false)
            case .absent, .resolved:
                if attempts > 1 {
                    pollT3Approval(attempts: attempts - 1, interval: interval,
                                   isCancelled: isCancelled, check: check,
                                   onShow: onShow, onDrop: onDrop)
                } else {
                    onDrop("timeout")
                }
            }
        }
    }

    private func watchT3Approval(_ alert: DevReadyAlert, metadata: T3ThreadMetadata) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.state.devReadyAlerts.contains(where: { $0.id == alert.id }) else { return }
            switch metadata.mcpApprovalState(turnID: alert.turnId, receivedAt: alert.createdAt) {
            case .resolved, .absent:
                self.agentSessions.noteWaiting(sessionId: alert.sessionId, waiting: false)
                self.dismissPeek(id: alert.id)
            case .pending, .unavailable:
                self.watchT3Approval(alert, metadata: metadata)
            }
        }
    }

    private func showDevReady(_ alert: DevReadyAlert, origin: String) {
        guard AppSettings.shared.showDevReadyPings else {
            LogStore.log("peek", "suppressed (peeks are switched off) from=\(origin)", level: .warn)
            return
        }
        // Locked, or another user is on the console: a peek here burns its few
        // seconds on a screen nobody is watching. Recording it as unattended
        // hands it to the follow-up reminder instead of dropping it.
        if QuietScene.shouldStayQuiet(enabled: AppSettings.shared.quietWhenLocked) {
            LogStore.log("peek", "held (screen locked or session inactive) from=\(origin)")
            noteUnattended(alert)
            return
        }
        if let createdAt = alert.createdAt,
           state.devReadyAlerts.contains(where: {
               $0.kind == .waiting && $0.isSameSession(as: alert)
                   && ($0.createdAt ?? 0) > createdAt
           }) { return }
        if origin == "cursordb", alert.kind == .waiting,
           state.devReadyAlerts.contains(where: { $0.kind == .waiting && $0.isSameSession(as: alert) }) {
            return
        }
        Self.logPeek(alert, origin: origin)
        // Branding, not content: which agent it claims to be and whether we
        // recognised it is what every mislabelled-peek report has turned on.
        LogStore.log("peek", "\(alert.kind) from=\(origin) agent=\(alert.agent ?? "-") "
            + "shows=\(alert.knownAgent.map(String.init(describing:)) ?? "unknown") "
            + "session=\(alert.sessionId?.prefix(8) ?? "-")")
        // A pending prompt is never written to a transcript, so the sessions
        // list cannot see "waiting" on its own for the terminal agents. The
        // peek is the only carrier of that fact.
        if alert.subagentId == nil || alert.subagentId == alert.sessionId {
            agentSessions.noteWaiting(sessionId: alert.sessionId, waiting: alert.kind == .waiting)
        }

        if alert.kind == .waiting {
            for (token, held) in heldFinishes where held.alert.isSameSession(as: alert) {
                heldFinishes[token]?.stale = true
            }
            // A finished peek still in the 120ms batch is older than this
            // question. Flushed afterwards, it would retire the question as
            // answered — so the question wins and the stale finish is dropped.
            let before = pendingDevReadyAlerts.count
            pendingDevReadyAlerts.removeAll { $0.isSameSession(as: alert) }
            if pendingDevReadyAlerts.count != before {
                LogStore.log("peek", "dropped queued finish (session asked again) "
                    + "session=\(alert.sessionId?.prefix(8) ?? "-")")
            }
            for earlier in state.devReadyAlerts
                where earlier.kind == .waiting && earlier.isSameSession(as: alert) {
                waitingDismissItems.removeValue(forKey: earlier.id)?.cancel()
            }
            state.enqueueWaiting(alert)
            enrichAgentMessage(for: alert)
            scheduleWaitingDismiss(for: alert)
            // A peek nobody asked for must not take the keyboard.
            engagePill(takeKey: false)
            if AppSettings.shared.devReadyPlaySound {
                NSSound(named: AppSettings.shared.devReadySound)?.play()
            }
            applyWindowFrame(animated: true)
            return
        }

        // Timing a turn means reading its transcript, so only pay for that
        // when the filter is on, and only for the agents whose transcripts
        // say when a turn began.
        let minimum = AppSettings.shared.minimumTurnSeconds
        if minimum > 0, let sessionId = alert.sessionId, !sessionId.isEmpty,
           alert.knownAgent == .claudeCode || alert.knownAgent == .codex {
            let finishedAt = alert.date
            let hold = UUID()
            heldFinishes[hold] = (alert, false)
            Task { [weak self] in
                guard let self else { return }
                let startedAt = await agentSessions.turnStart(sessionId: sessionId)
                await MainActor.run {
                    // The session asked something while the transcript was
                    // read. That question is newer than this turn, and letting
                    // the finished peek through would retire it.
                    let stale = self.heldFinishes.removeValue(forKey: hold)?.stale ?? false
                    if stale {
                        LogStore.log("peek", "dropped (session asked again while timing) "
                            + "session=\(sessionId.prefix(8))")
                        return
                    }
                    if Self.isQuickTurn(startedAt: startedAt, finishedAt: finishedAt,
                                        minimum: TimeInterval(minimum)) {
                        let seconds = startedAt.map { Int(finishedAt.timeIntervalSince($0)) } ?? -1
                        LogStore.log("peek", "suppressed (turn took \(seconds)s, "
                            + "under \(minimum)s) session=\(sessionId.prefix(8))")
                        // Not announced, but still finished: an answered
                        // question must not keep offering its buttons.
                        for waiting in self.state.devReadyAlerts
                        where waiting.kind == .waiting && waiting.isSameSession(as: alert) {
                            self.dismissPeek(id: waiting.id)
                        }
                        return
                    }
                    self.queueFinished(alert)
                }
            }
            return
        }
        queueFinished(alert)
    }

    /// Whether a turn was too short to announce. An unknown start is never
    /// quick: a peek that might have mattered is shown rather than lost.
    nonisolated static func isQuickTurn(startedAt: Date?, finishedAt: Date,
                                        minimum: TimeInterval) -> Bool {
        guard minimum > 0, let startedAt else { return false }
        let duration = finishedAt.timeIntervalSince(startedAt)
        guard duration >= 0 else { return false }
        return duration < minimum
    }

    private func queueFinished(_ alert: DevReadyAlert) {
        lastFinishedAlert = alert
        pendingDevReadyAlerts.append(alert)
        guard devReadyCoalesceItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flushDevReadyBatch() }
        devReadyCoalesceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func flushDevReadyBatch() {
        devReadyCoalesceItem = nil
        guard !pendingDevReadyAlerts.isEmpty else { return }
        let batch = pendingDevReadyAlerts
        pendingDevReadyAlerts = []
        for waiting in state.devReadyAlerts where waiting.kind == .waiting
            && batch.contains(where: {
                $0.isSameSession(as: waiting) && (waiting.createdAt ?? 0) <= ($0.createdAt ?? .infinity)
            }) {
            waitingDismissItems.removeValue(forKey: waiting.id)?.cancel()
        }
        state.enqueueDevReady(batch)
        // Hook signals carry no transcript text; fill it in behind the peek so
        // the reply composer has something to show.
        for queued in batch { enrichAgentMessage(for: queued) }
        // A peek nobody asked for must not take the keyboard.
        engagePill(takeKey: false)
        if AppSettings.shared.devReadyPlaySound {
            NSSound(named: AppSettings.shared.devReadySound)?.play()
        }
        // Recover from a stale hover left by an earlier single-dismiss: the
        // pointer is no longer on a peek, so it must not suppress this fade.
        dropStalePeekHover()
        scheduleDevReadyDismiss()
    }

    /// Clears a hover hold that outlived its peek.
    ///
    /// Single-dismiss used to forget only the pin and leave `isHovered` alone.
    /// The next finished ping then hit `scheduleDevReadyDismiss`'s hold guard
    /// and never faded — measured as every Codex peek needing a manual ✕
    /// while Claude, which the user rarely clicked through, kept fading.
    private func dropStalePeekHover() {
        guard peekHold.isHovered else { return }
        let overPeek = isPointerOverPill(NSEvent.mouseLocation)
            && state.devReadyAlerts.contains { $0.kind == .finished }
        guard !overPeek else { return }
        _ = peekHold.setHovered(false)
        LogStore.log("peek", "cleared stale hover before fade timer")
    }

    /// A peek left the screen on its timer. Recorded only when reminders are
    /// on, so turning the setting off costs nothing at all.
    private func noteUnattended(_ alert: DevReadyAlert) {
        guard AppSettings.shared.followUpReminders else { return }
        followUps.recordUnattended(id: alert.id, kind: alert.kind, at: Date())
        unattendedAlerts[alert.id] = alert
        startFollowUpTimerIfNeeded()
    }

    /// The user did something about it — answered, dismissed, or opened it.
    /// Dismissing counts: you looked and decided it was not for you, and
    /// arguing with that is exactly how a reminder becomes a nag.
    private func noteAttended(id: String) {
        followUps.attended(id: id)
        unattendedAlerts[id] = nil
    }

    /// Polls rather than scheduling per alert: one timer that stops when the
    /// list empties is easier to reason about than a dozen live work items,
    /// and a reminder is not something that needs to land to the second.
    private func startFollowUpTimerIfNeeded() {
        guard followUpTimer == nil else { return }
        // Polls faster than the delay so a short test delay is still observed.
        let tick = min(30, max(2, FollowUpReminder.defaultDelay / 4))
        let timer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.fireDueFollowUps() }
        }
        followUpTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fireDueFollowUps() {
        followUps.expire(now: Date())
        let due = followUps.due(now: Date())
        for item in due {
            guard let original = unattendedAlerts[item.id] else { continue }
            unattendedAlerts[item.id] = nil
            // A waiting prompt answered in the terminal leaves no trace here,
            // so the session list is the check: if it is no longer waiting,
            // the reminder would be stating something false.
            if item.kind == .waiting,
               !state.agentSessions.contains(where: \.isWaiting) { continue }
            let reminder = FollowUpReminder.makeReminder(from: original)
            LogStore.log("peek", "follow-up reminder for \(original.id)")
            presentDevReady(reminder, origin: "followup")
        }
        if followUps.pending.isEmpty {
            followUpTimer?.invalidate()
            followUpTimer = nil
        }
    }

    private func scheduleDevReadyDismiss() {
        devReadyDismissItem?.cancel()
        devReadyDismissItem = nil
        // Every path that would re-arm the timer funnels through here, so this
        // one guard is enough to make a hold mean what it says — including the
        // paths that re-arm after a sibling row is dismissed or a reply closes.
        guard !peekHold.holdsPeek else {
            // Logged because a silent return here is exactly how Codex peeks
            // looked "stuck": a prior dismiss left isHovered true, so every
            // later finished ping skipped its fade with nothing in the log.
            LogStore.log("peek", "fade timer skipped (held)", level: .warn)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            for alert in self.state.devReadyAlerts where alert.kind == .finished {
                self.noteUnattended(alert)
            }
            self.dismissDevReady()
        }
        devReadyDismissItem = item
        let delay = AppSettings.shared.devReadyDuration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Unlike completed pings, waiting pings cannot share one global timer: two
    /// agents may ask seconds apart, and each should get its own full interval.
    private func scheduleWaitingDismiss(for alert: DevReadyAlert) {
        waitingDismissItems[alert.id]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            // Timed out rather than answered — the one case worth a reminder.
            self?.noteUnattended(alert)
            self?.dismissPeek(id: alert.id)
        }
        waitingDismissItems[alert.id] = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + AppSettings.shared.devReadyDuration,
            execute: item)
    }

    /// Auto-dismiss / explicit dismiss. Only `.finished` peeks are swept: a
    /// `.waiting` peek represents a still-blocked agent and clears only when it is
    /// answered, superseded, or removed as stale. With no waiting alerts present
    /// this is byte-for-byte the v1.3.0 finished behaviour.
    private func dismissDevReady(id: String? = nil) {
        // "The ✕ doesn't work sometimes" was invisible from outside: a
        // click-through press and a press that landed both end with the peek
        // gone, one on its own timer. This says which happened.
        LogStore.log("peek", id == nil ? "dismissed (fade timer)" : "dismissed (single)")
        if let id {
            if state.devReadyAlerts.count == 1 { state.beginDevReadyDismissal() }
            state.removeDevReady(id: id)
            // A pin whose row is gone would hold the peek open with nothing
            // left to unpin — the one way this could strand the overlay.
            _ = peekHold.forget(id)
            if !state.devReadyAlerts.isEmpty {
                if state.devReadyAlerts.contains(where: { $0.kind == .finished }) {
                    scheduleDevReadyDismiss()
                } else {
                    // Waiting-only remainder: never re-arm the fade timer.
                    devReadyDismissItem?.cancel()
                    devReadyDismissItem = nil
                }
                applyWindowFrame(animated: true)
                return
            }
            // Last peek removed by tap/✕/unpin. The fade path always reset the
            // hold here; this branch used to `return` on the empty guard below
            // and leave isHovered set, so the next finished ping never faded.
            collapseAfterDevReady()
            return
        }

        guard !state.devReadyAlerts.isEmpty else { return }
        devReadyDismissItem?.cancel()
        devReadyDismissItem = nil
        if !state.devReadyAlerts.contains(where: { $0.kind == .waiting }) {
            state.beginDevReadyDismissal()
        }
        state.clearFinishedDevReady()
        if state.devReadyAlerts.isEmpty {
            // Hover is cleared too: the pointer may still be sitting where the
            // peek was, and a stale hover would hold the *next* peek open.
            peekHold.reset()
        } else {
            _ = peekHold.retain(ids: Set(state.devReadyAlerts.map(\.id)))
        }

        guard state.devReadyAlerts.isEmpty else {
            // Waiting peeks survive; keep the pill open and just resize.
            applyWindowFrame(animated: true)
            return
        }

        let mouse = NSEvent.mouseLocation
        if isPointerOverPill(mouse) || expandHoverScreenRect().insetBy(dx: -8, dy: -6).contains(mouse) {
            applyWindowFrame(animated: true)
            return
        }

        pillEngaged = false
        state.setExpanded(false)
        applyWindowFrame(animated: true)
    }

    /// Explicit dismissal of one peek (its ✕). Unlike tapping the row this does
    /// not focus the terminal, and unlike the fade timer it will clear a
    /// `.waiting` peek — which otherwise has no way to go away.
    private func dismissPeek(id: String) {
        noteAttended(id: id)
        waitingDismissItems[id]?.cancel()
        waitingDismissItems[id] = nil
        if state.replyCompose?.targetAlert.id == id { state.cancelReply() }
        LogStore.log("peek", "dismissed (single)")
        if state.devReadyAlerts.count == 1 { state.beginDevReadyDismissal() }
        state.removeDevReady(id: id)
        _ = peekHold.forget(id)
        guard state.devReadyAlerts.isEmpty else {
            if !state.devReadyAlerts.contains(where: { $0.kind == .finished }) {
                devReadyDismissItem?.cancel()
                devReadyDismissItem = nil
            }
            applyWindowFrame(animated: true)
            return
        }
        collapseAfterDevReady()
    }

    /// Explicit user dismissal of everything — Escape. Clears **every** peek
    /// including `.waiting`, which the auto-dismiss path deliberately spares.
    private func dismissAllDevReady() {
        guard !state.devReadyAlerts.isEmpty else { return }
        state.beginDevReadyDismissal()
        state.clearAllDevReady()
        collapseAfterDevReady()
    }

    /// Cancels the fade timer and collapses the pill, unless the pointer is still
    /// on it (in which case hover keeps it open and we only resize).
    ///
    /// Always clears the peek hold: a dismiss while the pointer is still over
    /// the pill used to leave `isHovered` set, and the next finished ping then
    /// skipped its fade timer with no log line to explain why.
    private func collapseAfterDevReady() {
        devReadyDismissItem?.cancel()
        devReadyDismissItem = nil
        waitingDismissItems.values.forEach { $0.cancel() }
        waitingDismissItems = [:]
        peekHold.reset()

        let mouse = NSEvent.mouseLocation
        if isPointerOverPill(mouse) || expandHoverScreenRect().insetBy(dx: -8, dy: -6).contains(mouse) {
            applyWindowFrame(animated: true)
            return
        }
        pillEngaged = false
        state.setExpanded(false)
        applyWindowFrame(animated: true)
    }

    /// Escape-to-dismiss, live **only** while a peek is actually on a rendered
    /// notch — the monitors are torn down the moment the last peek clears, so
    /// this is never a standing system-wide key watcher.
    /// Runs a slow sweep while any `.waiting` peek is up, so one that outlives its
    /// question loses its answer buttons instead of offering to type into a
    /// terminal that has moved on. Stops as soon as no waiting peek remains.
    private func syncWaitingStaleTimer() {
        let wantsTimer = state.devReadyAlerts.contains { $0.kind == .waiting }
        guard wantsTimer != (waitingStaleTimer != nil) else { return }

        guard wantsTimer else {
            waitingStaleTimer?.invalidate()
            waitingStaleTimer = nil
            return
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.demoteStaleWaiting()
                self.syncWaitingStaleTimer()
            }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        waitingStaleTimer = timer
    }

    private func handleWaitingQuestionKey(_ event: NSEvent) -> Bool {
        // While a card is still capturing, the key was typed for that card.
        guard keyboardCaptureObserver == nil else { return false }
        // Cmd/Ctrl shortcuts belong to the frontmost app; Option is used by
        // the dictation hotkey. Don't steal those for 1/2/3/o.
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return false
        }
        guard let alert = state.questionOnScreen,
              let parsed = alert.parsedQuestion else { return false }

        if let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
            if let matched = alert.typedOption(for: chars,
                                               replyEnabled: AppSettings.shared.agentReplyEnabled) {
                if matched.opensPlanRevision {
                    state.beginPlanRevision(for: alert)
                } else {
                    performAnswer(alert: alert, answer: matched.answer)
                }
                return true
            }
            if chars == "o", parsed.hasOther,
               alert.canReplyFromNotch(replyEnabled: AppSettings.shared.agentReplyEnabled) {
                state.beginReply(to: alert)
                return true
            }
        }
        return false
    }

    private func syncPeekEscapeMonitors() {
        // `window == nil` on an external-only/clamshell setup: the peek is
        // enqueued but never rendered and never fades, so without this the
        // monitors would stay installed forever with nothing to dismiss.
        let wantsMonitors = !state.devReadyAlerts.isEmpty && window != nil
        guard wantsMonitors != !peekEscapeMonitors.isEmpty else { return }

        guard wantsMonitors else {
            peekEscapeMonitors.forEach(NSEvent.removeMonitor)
            peekEscapeMonitors = []
            return
        }
        // Escape belongs to the composer whenever one is open (it cancels the
        // reply); only take it for the peek when no composer has it.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return }
            guard let self, self.state.replyCompose == nil else { return }
            // Escape in *another* app is that app's key, not ours — and in Claude
            // Code's own permission prompt it means "reject". Swallowing every
            // peek because the user rejected a prompt in the terminal would
            // destroy other sessions' still-blocked questions, which nothing else
            // records. So require the pointer near the notch — but use the same
            // generous zone hover-collapse uses, not the bare pill rect: aiming
            // at a 200pt strip before hitting Escape is not a real affordance.
            let mouse = NSEvent.mouseLocation
            guard self.isPointerOverPill(mouse)
                    || self.expandHoverScreenRect().insetBy(dx: -8, dy: -6).contains(mouse)
            else { return }
            self.dismissAllDevReady()
        }) {
            peekEscapeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self,
                  self.state.replyCompose == nil,
                  !self.state.devReadyAlerts.isEmpty else { return event }
            guard event.window === self.window else { return event }
            if event.keyCode == 53 {
                self.dismissAllDevReady()
                return nil
            }
            if self.handleWaitingQuestionKey(event) {
                return nil
            }
            return event
        }) {
            peekEscapeMonitors.append(local)
        }
    }

    private func focusSourceApp(bundleId: String) {
        // Never the bare `activate()`: from an accessory app it returns true and
        // does nothing. `AppActivator` escalates and checks the result.
        AppActivator.activate(bundleId: bundleId)
    }

    private func focusSourceApp(alert: DevReadyAlert) {
        // Stop at the first target that is *observed* frontmost. Trusting
        // `activate`'s return value here meant the first candidate always
        // "succeeded", so the fallbacks below were unreachable and the tap
        // silently did nothing.
        // First *running* candidate wins. Trusting `activate`'s return value
        // here meant the first candidate always "succeeded", so neither the
        // remaining candidates nor the launch fallback were ever reached.
        let running = alert.jumpTargetBundleIds.first {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first != nil
        }
        // Nothing running: only open the first verified application, rather than
        // launching every fallback candidate in sequence.
        guard let target = running ?? alert.jumpTargetBundleIds.first else { return }
        focusSourceApp(bundleId: target)
    }

    /// Renders a `ReplyError` into the composer's error line. The two call sites
    /// pass their own copy — the reply wording is v1.3.0's verbatim and must not
    /// drift, so it isn't derived from a shared verb.
    private func showReplyError(_ err: ReplyError, alert: DevReadyAlert,
                                grantCopy: String, failCopy: String) {
        let terminal = alert.source ?? "Terminal"
        switch err {
        case .accessibilityDenied:
            state.setReplyError(grantCopy)
            AccessibilityAuthorization.requestSystemPrompt()
        case .targetNotRunning:
            state.setReplyError("\(terminal) isn't running")
        case .focusTimeout:
            state.setReplyError("Couldn't focus \(terminal) — nothing was sent")
        case .sessionNotFound:
            state.setReplyError("Couldn't find this agent in \(terminal) — nothing was sent")
        case .automationDenied:
            state.setReplyError("Allow NotchPill to control \(terminal) in System Settings › "
                                + "Privacy & Security › Automation — nothing was sent")
        case .focusLostBeforeReturn:
            state.setReplyError("Typed into \(terminal) but not submitted — press Return there")
        case .deliveryFailed:
            state.setReplyError("Couldn't confirm it reached \(terminal) — check there before resending")
        case .emptyText, .noTarget:
            state.setReplyError(failCopy)
        }
    }

    /// Reopens the composer to show why a reply didn't go in. A reply being
    /// written to another agent stays as it is: the error names its own agent there.
    private func surfaceLateError(_ err: ReplyError, alert: DevReadyAlert, draft: String?,
                                  grantCopy: String, failCopy: String) {
        if let open = state.replyCompose, open.targetAlert.id != alert.id {
            showReplyError(err, alert: alert, grantCopy: grantCopy, failCopy: failCopy)
            if let message = state.replyCompose?.errorText { state.setReplyError("\(alert.title): \(message)") }
            return
        }
        state.beginReply(to: alert)
        if let draft { state.updateReplyDraft(draft) }
        showReplyError(err, alert: alert, grantCopy: grantCopy, failCopy: failCopy)
    }

    private func performReply(alert: DevReadyAlert, text: String) {
        let late: @MainActor (ReplyError?) -> Void = { [weak self] err in
            guard let self, let err else { return }
            // The composer was closed optimistically on the synchronous accept —
            // reopen it with the draft restored so the failure is visible and
            // the user can retry rather than assume the reply landed.
            self.surfaceLateError(err, alert: alert, draft: text,
                                  grantCopy: "Grant Accessibility to send replies",
                                  failCopy: "Couldn't send reply")
        }
        if let err = TerminalReplyInjector.send(
            text: text, bundleId: alert.bundleId,
            appendReturn: alert.submitsOnDelivery,
            returnFocus: AppSettings.shared.returnFocusAfterReply,
            origin: alert.origin, isAgentsOwnApp: alert.isFromItsOwnApp,
            completion: late) {
            showReplyError(err, alert: alert,
                           grantCopy: "Grant Accessibility to send replies",
                           failCopy: "Couldn't send reply")
            return
        }
        // Success: close composer and dismiss that agent's peek.
        state.cancelReply()
        dismissDevReady(id: alert.id)
    }

    private func performAnswer(alert: DevReadyAlert, answer: AgentAnswer) {
        noteAttended(id: alert.id)
        TerminalReplyInjector.log("performAnswer tapped: \(answer.label) -> "
            + "\(answer.keystroke.debugDescription) for alert=\(alert.title) "
            + "kind=\(alert.kind) bundleId=\(alert.bundleId ?? "nil")")
        // A `PreToolUse` request is answered by handing the blocked hook a
        // verdict, not by typing at a terminal. No focus to steal, no
        // Accessibility grant needed, and it reaches agents that have no
        // terminal window to type into at all.
        if alert.answersByDecision, let requestId = alert.requestId {
            let verdict = PermissionDecision.Verdict(answer.keystroke)
            do {
                try PermissionDecision(requestId: requestId, verdict: verdict,
                                       reason: "\(answer.label) from NotchPill").write()
                LogStore.log("permission", "\(verdict.rawValue) \(requestId)")
            } catch {
                // The hook times out on its own and falls back to Claude's
                // prompt, so a failure here costs one ordinary prompt.
                LogStore.log("permission", "could not answer: \(error)", level: .warn)
            }
            dismissDevReady(id: alert.id)
            return
        }
        // A tapped answer has no open composer; open one so an error is visible
        // and the user can retry by typing. Mirrors performReply's error surface.
        let surface: @MainActor (ReplyError) -> Void = { [weak self] err in
            self?.surfaceLateError(err, alert: alert, draft: nil,
                                   grantCopy: "Grant Accessibility to answer",
                                   failCopy: "Couldn't send answer")
        }
        // Key events by default: a TUI permission prompt selects on keypress, and
        // a bracketed paste lands in its composer instead. An agent that wants
        // otherwise says so in the signal (`delivery=paste`).
        if let err = TerminalReplyInjector.send(text: answer.keystroke,
                                                bundleId: alert.bundleId,
                                                appendReturn: answer.appendsReturn,
                                                delivery: alert.answerDelivery,
                                                returnFocus: AppSettings.shared.returnFocusAfterReply,
                                                origin: alert.origin, isAgentsOwnApp: alert.isFromItsOwnApp,
                                                completion: { err in if let err { surface(err) } }) {
            surface(err)
            return
        }
        dismissDevReady(id: alert.id)   // dismiss the answered waiting peek
    }

    /// Sends plan feedback over the same file-backed verdict channel as Allow.
    /// A plan is not terminal input: Claude's hook is still waiting, so this
    /// reaches the precise process even if no terminal app is open.
    private func performPlanRevision(alert: DevReadyAlert, feedback: String) {
        guard alert.permissionRequest?.isPlan == true, let requestId = alert.requestId else {
            state.setReplyError("This plan is no longer waiting")
            return
        }
        guard let reason = PermissionDecision.planRevisionReason(feedback) else {
            state.setReplyError("Add what you want changed")
            return
        }
        do {
            try PermissionDecision(requestId: requestId, verdict: .deny, reason: reason).write()
            LogStore.log("permission", "plan revision " + requestId)
            state.cancelReply()
            dismissDevReady(id: alert.id)
        } catch {
            // The hook's timeout falls back to Claude's normal prompt, which is
            // safer than claiming the feedback reached a process that never got it.
            LogStore.log("permission", "could not revise plan: \(error)", level: .warn)
            state.setReplyError("Couldn't send revision")
        }
    }

    /// Appends one line per peek to `~/.notchpill/peeks.log`.
    ///
    /// Mislabelled peeks ("Cursor finished" arriving as Claude Code) are the
    /// hardest thing to chase here, because by the time you notice one the
    /// evidence is a rectangle that already faded. Reading the hook scripts is
    /// not enough — the label can come from a queued payload written minutes
    /// earlier, or from a hook the app never installed. So every peek records
    /// the fields that decide its branding, and the log is capped so it can be
    /// left on permanently.
    private static let peekLogging = ProcessInfo.processInfo.environment["NOTCHPILL_LOG_PEEKS"] == "1"

    private static func logPeek(_ alert: DevReadyAlert, origin: String) {
        // Off by default: these lines carry project names and the text of
        // whatever an agent asked, which is not something to write to disk on
        // every machine. Turn it on only while chasing a peek.
        guard peekLogging else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".notchpill")
        let url = dir.appendingPathComponent("peeks.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) from=\(origin) kind=\(alert.kind) agent=\(alert.agent ?? "-") "
            + "source=\(alert.source ?? "-") bundle=\(alert.bundleId ?? "-") "
            + "shows=\(alert.knownAgent.map(String.init(describing:)) ?? "unknown") "
            + "title=\(alert.title.prefix(60).replacingOccurrences(of: "\n", with: " ")) "
            + "subtitle=\((alert.subtitle ?? "-").prefix(60).replacingOccurrences(of: "\n", with: " ")) "
            + "session=\(alert.sessionId ?? "-")\n"
        guard let data = line.data(using: .utf8) else { return }
        PrivateStore.prepareFile(url)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            // Keep the tail, not the head — a runaway log would otherwise fill
            // the disk of anyone who installs this and forgets about it.
            if (try? handle.seekToEnd()) ?? 0 > 512_000 {
                try? handle.close()
                try? FileManager.default.removeItem(at: url)
                try? data.write(to: url)
                return
            }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

/// A delivery id catches replay on either transport. A producer's event id
/// catches independent deliveries of the same turn or approval.
struct DevReadyDedup {
    private struct Delivery {
        var alert: DevReadyAlert
        var origin: String
        var receivedAt: Date
        var turnGroup: Int
        var matchedBackend = false
        var matchedObserver = false
    }

    private var recent: [Delivery] = []
    private var nextTurnGroup = 1
    private let replayWindow: TimeInterval = 600
    private let observerWindow: TimeInterval = 10
    private let cursorBackendWindow: TimeInterval = 5

    mutating func forget(id: String) {
        recent.removeAll { $0.alert.id == id }
    }

    mutating func shouldSuppress(_ alert: DevReadyAlert, origin: String = "?",
                                 now: Date = Date()) -> Bool {
        recent.removeAll { now.timeIntervalSince($0.receivedAt) > replayWindow }
        let agent = Self.agentKey(alert)
        let isReminder = FollowUpReminder.isReminder(id: alert.id)
        if recent.contains(where: { previous in
            let other = previous.alert
            if other.id == alert.id { return true }
            guard FollowUpReminder.isReminder(id: other.id) == isReminder else { return false }
            guard other.kind == alert.kind, Self.agentKey(other) == agent,
                  other.sessionId == alert.sessionId, other.subagentId == alert.subagentId else {
                return false
            }
            if let request = alert.requestId, request == other.requestId { return true }
            if let event = alert.eventId, event == other.eventId { return true }
            // Older anonymous senders only have presentation fields.
            return alert.kind == .finished && alert.sessionId == nil && alert.eventId == nil
                && other.eventId == nil && alert.title == other.title && alert.subtitle == other.subtitle
                && alert.bundleId == other.bundleId && now.timeIntervalSince(previous.receivedAt) <= 3
        }) { return true }

        // Correlate one Cursor turn when Cursor's own hook and its spawned Claude
        // Code backend both fire for the same turn. Their event ids live in
        // different namespaces (Cursor generation id vs Claude message uuid), and
        // both arrive as signals (or cursordb + signal). Distinct non-nil sessions
        // and distinct subagents stay separate.
        let cursorHost = "com.todesktop.230313mzl4w4u92"
        if alert.kind == .finished, !isReminder, alert.bundleId == cursorHost,
           let index = recent.lastIndex(where: { previous in
               let other = previous.alert
               guard !previous.matchedBackend,
                     !FollowUpReminder.isReminder(id: other.id),
                     other.kind == .finished,
                     other.bundleId == cursorHost,
                     other.subagentId == alert.subagentId,
                     now.timeIntervalSince(previous.receivedAt) <= cursorBackendWindow else {
                   return false
               }
               let distinctAgents = Self.agentKey(other) != agent
               let involvesCursor = other.knownAgent == .cursor || alert.knownAgent == .cursor
               guard distinctAgents && involvesCursor else { return false }
               if let mine = alert.sessionId, let theirs = other.sessionId {
                   return mine == theirs
               }
               return true
           }) {
            let group = recent[index].turnGroup
            let observerMatched = recent[index].matchedObserver
            for i in recent.indices where recent[i].turnGroup == group {
                recent[i].matchedBackend = true
            }
            recent.append(Delivery(alert: alert, origin: origin, receivedAt: now,
                                   turnGroup: group, matchedBackend: true,
                                   matchedObserver: observerMatched))
            return true
        }

        // An older hook or the Cursor database may not know the turn id.
        // Match a signal to one observation of the same session. A title,
        // terminal or time window alone cannot identify a turn.
        if alert.kind == .finished, !isReminder, let session = alert.sessionId,
           let index = recent.lastIndex(where: { previous in
               let other = previous.alert
               guard !previous.matchedObserver,
                     !FollowUpReminder.isReminder(id: other.id),
                     other.kind == .finished, other.sessionId == session,
                     other.subagentId == alert.subagentId,
                     now.timeIntervalSince(previous.receivedAt) <= observerWindow,
                     alert.eventId == nil || other.eventId == nil else { return false }
               let observerPair = (origin == "signal" && ["transcript", "cursordb"].contains(previous.origin))
                   || (previous.origin == "signal" && ["transcript", "cursordb"].contains(origin))
               let sameAgent = Self.agentKey(other) == agent
               return observerPair && sameAgent
           }) {
            let group = recent[index].turnGroup
            let backendMatched = recent[index].matchedBackend
            for i in recent.indices where recent[i].turnGroup == group {
                recent[i].matchedObserver = true
            }
            recent.append(Delivery(alert: alert, origin: origin, receivedAt: now,
                                   turnGroup: group, matchedBackend: backendMatched,
                                   matchedObserver: true))
            return true
        }

        let group = nextTurnGroup
        nextTurnGroup += 1
        recent.append(Delivery(alert: alert, origin: origin, receivedAt: now, turnGroup: group))
        return false
    }

    private static func agentKey(_ alert: DevReadyAlert) -> String {
        alert.knownAgent.map(String.init(describing:)) ?? (alert.agent ?? alert.source ?? "").lowercased()
    }
}
