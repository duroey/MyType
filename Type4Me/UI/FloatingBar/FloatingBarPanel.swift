import AppKit
import Combine
import Observation
import SwiftUI

struct FloatingBarPanelLayout: Equatable {
    static let hidden = FloatingBarPanelLayout(contentSize: .zero)

    let contentSize: NSSize
    var horizontalOverflow: CGFloat = 0
    var capsuleSize: NSSize? = nil

    var hasVisibleContent: Bool {
        contentSize.width > 0 && contentSize.height > 0
    }

    var panelSize: NSSize {
        guard hasVisibleContent else { return NSSize(width: 1, height: 1) }
        // The width is rounded up to an even number of points so that
        // `midX - width / 2` always lands on the same pixel phase. AppKit rounds
        // the window origin, so an odd width would round the other way and shift
        // the (centered) capsule by half a point whenever an overlay appears.
        return NSSize(
            width: Self.evenCeil(contentSize.width + 2 * (horizontalOverflow + TF.floatingPanelShadowInset)),
            height: ceil(contentSize.height + 2 * TF.floatingPanelShadowInset)
        )
    }

    private static func evenCeil(_ value: CGFloat) -> CGFloat {
        let rounded = ceil(value)
        return rounded.truncatingRemainder(dividingBy: 2) == 0 ? rounded : rounded + 1
    }

    static func fallback(
        for style: RecordingIndicatorStyle,
        showsLiveTranscript: Bool = LiveTranscriptDisplayPreference.isEnabled()
    ) -> FloatingBarPanelLayout {
        let height: CGFloat
        if style == .compact {
            height = showsLiveTranscript
                ? TF.compactTranscriptExpandedHeight
                : TF.compactIndicatorHeight
        } else {
            height = TF.barHeight
        }
        let size = NSSize(
            width: TF.barWidthCompact,
            height: height
        )
        return FloatingBarPanelLayout(contentSize: size, capsuleSize: size)
    }

    /// Measures the passive attention status using the same spacing as its view.
    ///
    /// Args:
    ///   message: Localized guidance for the current attention state.
    ///
    /// Returns:
    ///   A compact capsule layout that fits the displayed status.
    static func lookToSpeakWaiting(message: String) -> FloatingBarPanelLayout {
        let font = NSFont.systemFont(ofSize: TF.compactTranscriptFontSize, weight: .medium)
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width)
        let chromeWidth = FocusWaitingDot.size + TF.recordingControlGap + 2 * TF.compactTranscriptHorizontalInset
        let size = NSSize(
            width: min(TF.compactStatusMaxWidth, textWidth + chromeWidth),
            height: TF.compactIndicatorHeight
        )
        return FloatingBarPanelLayout(contentSize: size, capsuleSize: size)
    }
}

// MARK: - NSPanel Subclass

/// Non-activating floating panel that never steals focus from the target app.
/// Forces dark appearance for the sci-fi themed floating bar.
final class FloatingBarPanel: NSPanel {

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        // Keep dictation visible above ordinary app panels without activating the app.
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        updateAppearance()
    }

    func updateAppearance() {
        let themeRaw = UserDefaults.standard.string(forKey: RecordingTheme.storageKey) ?? RecordingTheme.defaultValue.rawValue
        let theme = RecordingTheme(rawValue: themeRaw) ?? .dark
        appearance = theme == .light ? NSAppearance(named: .aqua) : NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func screenUnderMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value
    }

    static func bottomCenteredFrame(size: NSSize, visibleFrame: NSRect) -> NSRect {
        // Pixel-aligned so the capsule cannot drift sideways when the panel is
        // resized for an overlay; AppKit would otherwise round the origin itself.
        NSRect(
            x: (visibleFrame.midX - size.width / 2).rounded(),
            y: (visibleFrame.minY + TF.barBottomOffset - TF.floatingPanelShadowInset).rounded(),
            width: size.width,
            height: size.height
        )
    }

    /// Positions the panel near the right side of the camera/notch area.
    func positionAtTopCenter() {
        guard let screen = activeScreen() else { return }
        let visible = screen.visibleFrame
        let x = visible.midX + TF.focusIndicatorNotchSideOffset - frame.width / 2
        let y = visible.maxY - frame.height - TF.focusIndicatorTopOffset
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Returns the screen that should host transient status UI.
    ///
    /// Returns:
    ///   The screen containing the mouse cursor, or the main screen as fallback.
    private func activeScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}

// MARK: - Controller

/// Manages the floating bar panel lifecycle and keeps its mouse hit area at the
/// smallest single rectangle containing the currently visible bar and overlay.
@MainActor
final class FloatingBarController {

    private static let capsuleShrinkDelay: Duration = .seconds(TF.recordingCapsuleSpringResponse)

    let panel: FloatingBarPanel
    private let lookToSpeakIndicator = LookToSpeakIndicatorController()
    private var companionPresentation = CameraCompanionPresentationStability()
    private var companionActivity = CompanionActivityReducer()
    private var companionRecentOccurrence: CompanionActivity?
    private var companionReactionTask: Task<Void, Never>?
    private var companionAgentObserver: AnyCancellable?
    private var companionReadinessTask: Task<Void, Never>?
    private var companionReadinessDeadline: TimeInterval?
    private let menuBarMonitor = CameraMenuBarMonitor()
    private let state: AppState
    private var currentLayout = FloatingBarPanelLayout.hidden
    private var currentLayoutPhase: FloatingBarPhase = .hidden
    private var isPresentationRequested = false
    private var anchorDisplayID: CGDirectDisplayID?
    private var companionDisplayID: CGDirectDisplayID?
    private var panelGeneration = 0
    private var panelShrinkTask: Task<Void, Never>?
    private var isSuppressedForManualInput = false
    private var isDeferringBarToCompanion = false
    private var feedbackPreferenceObserver: NSObjectProtocol?
    private var feedbackScreenObserver: NSObjectProtocol?
    private var feedbackAccessibilityObserver: NSObjectProtocol?
    private var companionInboxObserver: AnyCancellable?
    private let workspaceNotifications = NSWorkspace.shared.notificationCenter

    func setManualInputEditing(_ editing: Bool) {
        isSuppressedForManualInput = editing
        if editing {
            panelGeneration &+= 1
            cancelPendingPanelShrink()
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            anchorDisplayID = nil
        }
        refreshLookToSpeakFeedback()
    }

    init(state: AppState) {
        self.state = state

        let initialLayout = FloatingBarPanelLayout.fallback(for: RecordingIndicatorStyle.current())
        let frame = NSRect(origin: .zero, size: initialLayout.panelSize)
        panel = FloatingBarPanel(contentRect: frame)

        let barView = FloatingBarView<AppState>(
            state: state,
            onPanelLayoutChange: { [weak self] layout, phase in
                self?.updatePanelLayout(layout, phase: phase)
            }
        )
        let hosting = NSHostingView(rootView: barView)
        hosting.sizingOptions = []
        hosting.layer?.backgroundColor = .clear
        hosting.frame = frame
        hosting.autoresizingMask = [.width, .height]

        panel.contentView = hosting
        panel.setFrame(frame, display: false)

        state.onShowPanel = { [weak self] in self?.show() }
        state.onHidePanel = { [weak self] in self?.hide() }
        menuBarMonitor.onChange = { [weak self] _ in self?.refreshLookToSpeakFeedback() }
        companionInboxObserver = AgentInboxStore.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLookToSpeakFeedback() }
        _ = companionActivity.updateLifecycle(state.companionLifecycle)
        _ = companionActivity.updateAgent(.init(state: CompanionActivity.Agent.resolve(AgentInboxStore.shared.items), events: []))
        state.onCompanionLifecycleChange = { [weak self] lifecycle, occurrence in
            guard let self, let activity = self.companionActivity.updateLifecycle(lifecycle, newOccurrence: occurrence) else { return }
            self.publishCompanionActivity(activity)
        }
        companionAgentObserver = AgentInboxStore.shared.companionChanges.sink { [weak self] change in
            guard let self else { return }
            for activity in self.companionActivity.updateAgent(change) { self.publishCompanionActivity(activity) }
        }
        observeLookToSpeakFeedback()
        feedbackPreferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Font/layout initialization can post defaults changes inside another SwiftUI render.
            Task { @MainActor [weak self] in self?.refreshLookToSpeakFeedback() }
        }
        feedbackScreenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuBarMonitor.refresh()
                self?.refreshLookToSpeakFeedback()
            }
        }
        feedbackAccessibilityObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuBarMonitor.refresh()
                self?.refreshLookToSpeakFeedback()
            }
        }
        menuBarMonitor.start()
        refreshLookToSpeakFeedback()
    }

    deinit {
        companionReactionTask?.cancel()
        companionReadinessTask?.cancel()
        if let feedbackPreferenceObserver {
            NotificationCenter.default.removeObserver(feedbackPreferenceObserver)
        }
        if let feedbackScreenObserver {
            NotificationCenter.default.removeObserver(feedbackScreenObserver)
        }
        if let feedbackAccessibilityObserver {
            workspaceNotifications.removeObserver(feedbackAccessibilityObserver)
        }
    }

    /// Connects the same application controls to the nonactivating companion.
    ///
    /// Args:
    ///   menu: Existing status-menu content with its application action dependencies.
    func configureCompanionMenu(_ menu: AnyView) {
        lookToSpeakIndicator.configureInteraction(menu: menu) {
            guard AgentSessionPrivacy.requestAccess() else { return }
            AgentInboxPanelController.shared.toggle()
        }
    }

    /// Reads the dictation setting without changing an intentional microphone pause.
    private var isFocusWakeupEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "tf_focusWakeupEnabled") == nil
            || defaults.bool(forKey: "tf_focusWakeupEnabled")
    }

    /// Keeps waiting feedback beside the camera while reserving the bar for real capture.
    private var defersBarToCompanion: Bool {
        state.needsLookToSpeakPreparationGuidance || state.barPhase == .focusWaiting
    }

    /// Observes semantic changes even when the hidden bar's measured size is unchanged.
    private func observeLookToSpeakFeedback() {
        withObservationTracking {
            _ = state.barPhase
            _ = state.lookToSpeakState
            _ = state.isLookToSpeakStartPending
            _ = state.quietCalibrationSecondsRemaining
            _ = state.quietCalibrationPauseReason
            _ = state.currentMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeLookToSpeakFeedback()
                self?.refreshLookToSpeakFeedback()
            }
        }
    }

    /// Updates attention feedback and restores the recording bar after admission.
    private func refreshLookToSpeakFeedback() {
        presentLookToSpeakIndicator()
        guard !isSuppressedForManualInput else { return }
        if defersBarToCompanion {
            isDeferringBarToCompanion = true
            hideBarPanelImmediately()
            return
        }
        guard isDeferringBarToCompanion else { return }
        isDeferringBarToCompanion = false
        // The hidden hosting view may still report its previous guidance width.
        // Start the newly admitted recording at its normal size until it relayouts.
        currentLayout = .hidden
        if state.barPhase != .hidden { show() }
    }

    /// Updates a passive camera-side companion independently of dictation-bar visibility.
    private func presentLookToSpeakIndicator(activity occurrence: CompanionActivity? = nil) {
        let recording = !isSuppressedForManualInput && state.barPhase == .recording
        let visualState: LookToSpeakState = state.barPhase == .hidden ? .disabled : state.lookToSpeakState
        let preparing = state.barPhase == .preparing || state.needsLookToSpeakPreparationGuidance
        let paused = !isFocusWakeupEnabled
        let lookEnabled = LookToSpeakSettings.isEnabled()
        let processing = state.barPhase == .processing || state.barPhase == .recovering
        let language = AppLanguage.current
        let badge = CameraCompanionBadge.resolve(
            calibrationSeconds: state.quietCalibrationSecondsRemaining,
            sessionCount: AgentInboxSummary(items: AgentInboxStore.shared.items).count,
            agentEngaged: PersonalAgentEngagement.resolve(
                phase: state.barPhase, modeID: state.currentMode.id
            ),
            calibrationPauseReason: state.quietCalibrationPauseReason
        )
        let requestedPresentation = LookToSpeakIndicatorPresentation.resolve(
            state: visualState, preparing: preparing, paused: paused, lookEnabled: lookEnabled,
            recording: recording, processing: processing
        )
        let presentation = companionPresentation.resolve(
            requestedPresentation, visualState: visualState, now: ProcessInfo.processInfo.systemUptime
        )
        synchronizeCompanionReadiness()
        // Publish before desktop placement can hide or compact the menu-bar companion.
        HardwareCompanionBridge.shared.update(snapshot: HardwareCompanionSnapshot(
            presentation: presentation, badge: badge, language: language,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            activity: occurrence ?? companionActivity.snapshot
        ))
        let desktopActivity = companionRecentOccurrence.map { companionActivity.snapshot.carrying($0) }
            ?? companionActivity.snapshot
        lookToSpeakIndicator.update(
            state: visualState,
            preparing: preparing,
            paused: paused,
            lookEnabled: lookEnabled,
            recording: recording,
            processing: processing,
            language: language,
            screen: cameraCompanionScreen(),
            occupiedMenuFrames: menuBarMonitor.occupiedFrames,
            badge: badge,
            interactionFeedback: PersonalAgentFeedback.resolve(
                phase: state.barPhase,
                modeName: state.currentMode.localizedDisplayName, language: language
            ),
            resolvedPresentation: presentation,
            activity: desktopActivity
        )
    }

    /// Sends each occurrence before UI observation can collapse it into a later phase.
    /// Args: activity: Latest main state plus one process-qualified event.
    private func publishCompanionActivity(_ activity: CompanionActivity) {
        if activity.event != .none {
            companionRecentOccurrence = activity
            companionReactionTask?.cancel()
            companionReactionTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(HardwareCompanionConfiguration.reactionHoldSeconds)) }
                catch { return }
                guard let self, !Task.isCancelled,
                      self.companionRecentOccurrence?.eventSequence == activity.eventSequence else { return }
                self.companionRecentOccurrence = nil
                self.companionReactionTask = nil
                self.presentLookToSpeakIndicator()
            }
        }
        presentLookToSpeakIndicator(activity: activity)
    }

    /// Applies readiness acquisition or loss even when no further state notification arrives.
    private func synchronizeCompanionReadiness() {
        let deadline = companionPresentation.readinessDeadline
        guard deadline != companionReadinessDeadline else { return }
        companionReadinessTask?.cancel()
        companionReadinessTask = nil
        companionReadinessDeadline = deadline
        guard let deadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        companionReadinessTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, self.companionReadinessDeadline == deadline else { return }
            self.companionReadinessDeadline = nil
            self.companionReadinessTask = nil
            self.presentLookToSpeakIndicator()
        }
    }

    /// Keeps the companion on the built-in camera's display across focus changes.
    ///
    /// Returns:
    ///   The preferred connected display, or the normal AppKit fallback when identifiers are unavailable.
    private func cameraCompanionScreen() -> NSScreen? {
        let screens = NSScreen.screens
        let candidates = screens.compactMap { screen -> CameraCompanionScreenSelection.Candidate? in
            guard let displayID = FloatingBarPanel.displayID(for: screen) else { return nil }
            let hasNotch: Bool
            if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                hasNotch = left.maxX < right.minX && left.height > 0 && right.height > 0
            } else {
                hasNotch = false
            }
            return CameraCompanionScreenSelection.Candidate(
                displayID: displayID, isBuiltIn: CGDisplayIsBuiltin(displayID) != 0, hasNotch: hasNotch
            )
        }
        companionDisplayID = CameraCompanionScreenSelection.displayID(
            candidates: candidates, previousDisplayID: companionDisplayID,
            mainDisplayID: NSScreen.main.flatMap(FloatingBarPanel.displayID)
        )
        if let companionDisplayID,
           let screen = screens.first(where: { FloatingBarPanel.displayID(for: $0) == companionDisplayID }) {
            return screen
        }
        return NSScreen.main ?? screens.first
    }

    /// Applies a measured layout only to the phase that produced it.
    ///
    /// Args:
    ///   layout: Complete capsule and overlay bounds measured by the current view.
    ///   phase: Source phase, or nil for an explicitly injected current-phase layout.
    func updatePanelLayout(_ layout: FloatingBarPanelLayout, phase: FloatingBarPhase? = nil) {
        let measuredPhase = phase ?? state.barPhase
        guard measuredPhase == state.barPhase else { return }
        let previousLayout = currentLayout
        let previousPhase = currentLayoutPhase
        currentLayout = layout
        currentLayoutPhase = measuredPhase
        presentLookToSpeakIndicator()
        guard !isSuppressedForManualInput else { return }

        if defersBarToCompanion {
            isDeferringBarToCompanion = true
            hideBarPanelImmediately()
            return
        }
        isDeferringBarToCompanion = false

        panel.ignoresMouseEvents = !layout.hasVisibleContent
            || state.barPhase == .hidden
            || state.barPhase == .focusWaiting

        // Let the existing fade-out finish at its current size. Mouse events are
        // already disabled above, so the disappearing panel cannot block clicks.
        guard state.barPhase != .hidden || !panel.isVisible else {
            cancelPendingPanelShrink()
            return
        }

        let shouldShow = layout.hasVisibleContent
            && state.barPhase != .hidden
            && (isPresentationRequested || !panel.isVisible)
            && panelGeneration > 0
        resizePanel(from: previousLayout, to: layout, display: panel.isVisible,
                    animatesCapsule: measuredPhase == .recording && previousPhase == .recording
                        && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)

        if shouldShow {
            show()
        }
    }

    /// Reveals one fully laid-out window without replaying entry for visible updates.
    func show() {
        presentLookToSpeakIndicator()
        guard !isSuppressedForManualInput else { return }
        panelGeneration &+= 1
        isPresentationRequested = true
        if defersBarToCompanion {
            isDeferringBarToCompanion = true
            hideBarPanelImmediately()
            return
        }
        isDeferringBarToCompanion = false
        panel.updateAppearance()

        if anchorDisplayID == nil || state.barPhase == .preparing {
            anchorDisplayID = FloatingBarPanel.screenUnderMouse()
                .flatMap(FloatingBarPanel.displayID)
        }

        // Wait for the view's matching-phase measurement instead of briefly
        // exposing the fallback size or the preceding status capsule.
        guard currentLayoutPhase == state.barPhase, currentLayout.hasVisibleContent else {
            guard state.barPhase != .hidden else {
                isPresentationRequested = false
                return
            }
            // A hidden hosting view may defer its callbacks until its window is
            // ordered in. Mount it transparently without intercepting input;
            // the matching layout callback performs the only visible reveal.
            if !panel.isVisible {
                panel.ignoresMouseEvents = true
                panel.alphaValue = 0
                panel.orderFrontRegardless()
            }
            panel.contentView?.layoutSubtreeIfNeeded()
            return
        }
        isPresentationRequested = false

        let wasVisible = panel.isVisible
        resizePanel(from: currentLayout, to: currentLayout, display: wasVisible)
        panel.ignoresMouseEvents = state.barPhase == .focusWaiting
        panel.contentView?.layoutSubtreeIfNeeded()
        if !wasVisible {
            panel.contentView?.layer?.removeAllAnimations()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.displayIfNeeded()
        }
        if !wasVisible || panel.alphaValue < 1 {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = TF.recordingPanelAppearDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        }
    }

    /// Hides the floating panel with a short fade-out animation.
    func hide() {
        isPresentationRequested = false
        presentLookToSpeakIndicator()
        isDeferringBarToCompanion = false
        guard panel.isVisible else { return }
        cancelPendingPanelShrink()
        panel.ignoresMouseEvents = true

        let expectedGeneration = panelGeneration
        let panelRef = panel
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panelRef.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.panelGeneration == expectedGeneration else { return }
                panelRef.orderOut(nil)
                self.anchorDisplayID = nil
            }
        })
    }

    /// Removes the dictation bar while waiting feedback stays inside the menu strip.
    private func hideBarPanelImmediately() {
        isPresentationRequested = false
        cancelPendingPanelShrink()
        panel.ignoresMouseEvents = true
        panel.contentView?.layer?.removeAllAnimations()
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    private func resizePanel(
        from previousLayout: FloatingBarPanelLayout,
        to layout: FloatingBarPanelLayout,
        display: Bool,
        animatesCapsule: Bool = true
    ) {
        cancelPendingPanelShrink()

        let targetSize = layout.panelSize
        let currentSize = panel.frame.size
        guard !approximatelyEqual(currentSize, targetSize) else { return }

        let capsuleWidthShrinks = previousLayout.capsuleSize.map { previous in
            layout.capsuleSize.map { $0.width < previous.width - 0.5 } ?? false
        } ?? false
        let capsuleHeightShrinks = previousLayout.capsuleSize.map { previous in
            layout.capsuleSize.map { $0.height < previous.height - 0.5 } ?? false
        } ?? false
        let delaysWidth = display && animatesCapsule
            && targetSize.width < currentSize.width - 0.5
            && capsuleWidthShrinks
        let delaysHeight = display && animatesCapsule
            && targetSize.height < currentSize.height - 0.5
            && capsuleHeightShrinks

        // Overlay-only axes resize immediately. Only axes whose visible capsule
        // is still springing retain their old bounds until that spring ends.
        let transitionSize = NSSize(
            width: delaysWidth ? max(currentSize.width, targetSize.width) : targetSize.width,
            height: delaysHeight ? max(currentSize.height, targetSize.height) : targetSize.height
        )
        if !approximatelyEqual(currentSize, transitionSize) {
            applyPanelSize(transitionSize, display: display)
        }

        guard delaysWidth || delaysHeight else { return }

        panelShrinkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.capsuleShrinkDelay)
            guard !Task.isCancelled, let self else { return }
            guard self.state.barPhase != .hidden,
                  self.approximatelyEqual(self.currentLayout.panelSize, targetSize)
            else { return }

            self.applyPanelSize(targetSize, display: self.panel.isVisible)
            self.panelShrinkTask = nil
        }
    }

    private func cancelPendingPanelShrink() {
        panelShrinkTask?.cancel()
        panelShrinkTask = nil
    }

    private func applyPanelSize(_ size: NSSize, display: Bool) {
        guard let screen = resolvedAnchorScreen() else { return }
        let frame = FloatingBarPanel.bottomCenteredFrame(
            size: size,
            visibleFrame: screen.visibleFrame
        )
        panel.setFrame(frame, display: display)
    }

    private func resolvedAnchorScreen() -> NSScreen? {
        if let anchorDisplayID,
           let screen = NSScreen.screens.first(where: {
               FloatingBarPanel.displayID(for: $0) == anchorDisplayID
           }) {
            return screen
        }
        let replacement = FloatingBarPanel.screenUnderMouse()
        anchorDisplayID = replacement.flatMap(FloatingBarPanel.displayID)
        return replacement
    }

    private func approximatelyEqual(_ lhs: NSSize, _ rhs: NSSize) -> Bool {
        abs(lhs.width - rhs.width) < 0.5 && abs(lhs.height - rhs.height) < 0.5
    }
}
