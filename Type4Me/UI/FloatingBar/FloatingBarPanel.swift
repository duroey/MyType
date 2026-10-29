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
        animationBehavior = .utilityWindow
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
    private let menuBarMonitor = CameraMenuBarMonitor()
    private let state: AppState
    private var currentLayout = FloatingBarPanelLayout.hidden
    private var anchorDisplayID: CGDirectDisplayID?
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
            onPanelLayoutChange: { [weak self] layout in
                self?.updatePanelLayout(layout)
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
        lookToSpeakIndicator.onAnchorChange = { anchor in
            AgentInboxPanelController.shared.updateCompanionAnchor(anchor)
        }
        companionInboxObserver = AgentInboxStore.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLookToSpeakFeedback() }
        observeLookToSpeakFeedback()
        feedbackPreferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshLookToSpeakFeedback() }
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
        lookToSpeakIndicator.configureInteraction(menu: menu) { anchor in
            guard AgentSessionPrivacy.requestAccess() else { return }
            AgentInboxPanelController.shared.toggleFromCompanion(anchor: anchor)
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
            _ = state.gazeAgentStatus
            _ = state.isLookToSpeakStartPending
            _ = state.quietCalibrationSecondsRemaining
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

    /// Resolves current menu geometry before an explicit calibration reads its anchor.
    ///
    /// Returns:
    ///   True after a real companion window has supplied its current screen position.
    func prepareGazeCalibrationAnchor() async -> Bool {
        guard await menuBarMonitor.refreshForCalibration(), !Task.isCancelled else { return false }
        presentLookToSpeakIndicator()
        let ready = lookToSpeakIndicator.publishVisibleCalibrationAnchor()
        DebugFileLogger.log("gaze-agent: visible companion anchor prepared ready=\(ready)")
        return ready
    }

    /// Updates a passive camera-side companion independently of dictation-bar visibility.
    private func presentLookToSpeakIndicator() {
        let recording = !isSuppressedForManualInput && state.barPhase == .recording
        let cameraScreen = NSScreen.screens.first {
            $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil
        } ?? NSScreen.main ?? NSScreen.screens.first
        lookToSpeakIndicator.update(
            state: state.barPhase == .hidden ? .disabled : state.lookToSpeakState,
            preparing: state.barPhase == .preparing || state.needsLookToSpeakPreparationGuidance,
            paused: !isFocusWakeupEnabled,
            lookEnabled: LookToSpeakSettings.isEnabled(),
            recording: recording,
            processing: state.barPhase == .processing || state.barPhase == .recovering,
            gazeStatus: state.gazeAgentStatus,
            language: AppLanguage.current,
            screen: cameraScreen,
            occupiedMenuFrames: menuBarMonitor.occupiedFrames,
            badge: CameraCompanionBadge.resolve(
                calibrationSeconds: state.quietCalibrationSecondsRemaining,
                sessionCount: AgentInboxSummary(items: AgentInboxStore.shared.items).count,
                agentEngaged: PersonalAgentEngagement.resolve(
                    gazeStatus: state.gazeAgentStatus, phase: state.barPhase, modeID: state.currentMode.id,
                    lookEnabled: LookToSpeakSettings.isEnabled(), gazeEnabled: GazeAgentSettings.isEnabled()
                )
            ),
            interactionFeedback: PersonalAgentFeedback.resolve(
                gazeStatus: state.gazeAgentStatus, phase: state.barPhase,
                modeName: state.currentMode.localizedDisplayName, language: AppLanguage.current
            )
        )
    }

    func updatePanelLayout(_ layout: FloatingBarPanelLayout) {
        let previousLayout = currentLayout
        currentLayout = layout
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
            && !panel.isVisible
            && panelGeneration > 0
        resizePanel(from: previousLayout, to: layout, display: panel.isVisible)

        if shouldShow {
            show()
        }
    }

    func show() {
        presentLookToSpeakIndicator()
        guard !isSuppressedForManualInput else { return }
        panelGeneration &+= 1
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

        let layout = layoutForShow()
        guard layout.hasVisibleContent else {
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }

        resizePanel(from: currentLayout, to: layout, display: panel.isVisible)
        panel.ignoresMouseEvents = state.barPhase == .focusWaiting

        panel.contentView?.layer?.removeAllAnimations()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    /// Hides the floating panel with a short fade-out animation.
    func hide() {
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
        cancelPendingPanelShrink()
        panel.ignoresMouseEvents = true
        panel.contentView?.layer?.removeAllAnimations()
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    private func layoutForShow() -> FloatingBarPanelLayout {
        if state.barPhase == .focusWaiting && LookToSpeakSettings.isEnabled(userDefaults: .standard) {
            return .lookToSpeakWaiting(message: state.lookToSpeakWaitingMessage(for: AppLanguage.current))
        }
        if currentLayout.hasVisibleContent {
            return currentLayout
        }

        return .fallback(for: RecordingIndicatorStyle.current())
    }

    private func resizePanel(
        from previousLayout: FloatingBarPanelLayout,
        to layout: FloatingBarPanelLayout,
        display: Bool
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
        let delaysWidth = display
            && targetSize.width < currentSize.width - 0.5
            && capsuleWidthShrinks
        let delaysHeight = display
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
