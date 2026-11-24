import AppKit
import SwiftUI

/// Shape carries state so listening does not depend on a tiny red/yellow distinction.
enum LookToSpeakIndicatorCue: Equatable {
    case face
    case listening
    case attention
}

/// Guidance retained for accessibility while the visible companion stays tiny.
enum LookToSpeakIndicatorNotice: Hashable {
    case cameraPermission
    case permissionDenied
    case cameraUnavailable
    case calibration
    case analysisUnavailable
    case speakerUnavailable
    case enrollmentRequired
    case identityUnavailable

    /// Returns actionable guidance without opening a visible text bubble.
    ///
    /// Args:
    ///   language: Language currently displayed by the app.
    /// Returns:
    ///   Localized guidance for assistive technology.
    func message(language: AppLanguage) -> String {
        switch self {
        case .cameraPermission:
            return language == .zh ? "请允许摄像头访问" : "Allow camera access"
        case .permissionDenied:
            return language == .zh ? "请在系统设置中允许摄像头访问" : "Allow camera access in System Settings"
        case .cameraUnavailable:
            return language == .zh ? "请检查摄像头连接" : "Check the camera connection"
        case .calibration:
            return language == .zh ? "请短暂正对屏幕" : "Face the screen briefly"
        case .analysisUnavailable:
            return language == .zh ? "视觉输入暂不稳定，可使用录音快捷键"
                : "Visual input is not stable. Use your recording shortcut."
        case .speakerUnavailable:
            return language == .zh ? "本地说话者检测不可用，请重启 MyType 或使用录音快捷键"
                : "Local speaker detection unavailable. Restart MyType or use your recording shortcut."
        case .enrollmentRequired:
            return LookToSpeakState.enrollmentRequired.help(english: language == .en)
        case .identityUnavailable:
            return LookToSpeakState.identityUnavailable.help(english: language == .en)
        }
    }
}

/// A presentation-only mapping that never authorizes recording or camera access.
enum LookToSpeakIndicatorPresentation: Equatable {
    case hidden
    case minimal
    case standby
    case paused
    case waiting
    case preparing
    case ready
    case listening
    case thinking
    case notice(LookToSpeakIndicatorNotice)

    private static let expansionDuration: TimeInterval = 1.6

    /// Computes a fixed deadline when the face first becomes ready or starts listening.
    ///
    /// Args:
    ///   previous: The preceding semantic state, including states whose placement was unavailable.
    ///   existing: Deadline from an enlargement still on screen.
    ///   now: Monotonic uptime in seconds.
    /// Returns:
    ///   A new or continuing deadline, or nil once the cue ends.
    func expansionDeadline(after previous: Self?, existing: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        guard self == .ready || self == .listening else { return nil }
        if self != previous { return now + Self.expansionDuration }
        guard let existing, now < existing else { return nil }
        return existing
    }

    /// Classifies capture and actionable notices while keeping the puppy's identity visible.
    var visualCue: LookToSpeakIndicatorCue {
        switch self {
        case .listening: return .listening
        case .notice(.cameraPermission), .notice(.permissionDenied), .notice(.cameraUnavailable): return .attention
        default: return .face
        }
    }

    /// Selects the companion's expression from real states supplied by its owner.
    ///
    /// Args:
    ///   state: Current visual gate state.
    ///   preparing: Whether automatic recording is still being prepared.
    ///   paused: Whether automatic dictation is disabled while Look remains enabled.
    ///   lookEnabled: Whether the companion may wake up and respond.
    ///   recording: Whether the shared recognition session is actually recording.
    ///   processing: Whether the shared session is actually processing its result.
    /// Returns:
    ///   A quiet resting puppy when Look is off, or the current semantic expression.
    static func resolve(
        state: LookToSpeakState,
        preparing: Bool,
        paused: Bool = false,
        lookEnabled: Bool = true,
        recording: Bool = false,
        processing: Bool = false
    ) -> Self {
        if recording { return .listening }
        if processing { return .thinking }
        if !lookEnabled { return .minimal }
        if paused { return .paused }
        if preparing { return .preparing }
        switch state {
        case .disabled: return .standby
        case .waitingForFace, .waitingForAttention, .waitingForOwner: return .waiting
        case .attentive: return .ready
        case .requestingPermission: return .notice(.cameraPermission)
        case .permissionDenied: return .notice(.permissionDenied)
        case .cameraUnavailable: return .notice(.cameraUnavailable)
        case .calibrating: return .notice(.calibration)
        case .analysisUnavailable: return .notice(.analysisUnavailable)
        case .speakerUnavailable: return .notice(.speakerUnavailable)
        case .enrollmentRequired: return .notice(.enrollmentRequired)
        case .identityUnavailable: return .notice(.identityUnavailable)
        }
    }

    /// Restricts the idle task to an expanded companion with motion permitted.
    ///
    /// Args:
    ///   compact: Whether menu occupancy permits only the small resting puppy.
    ///   reduceMotion: Whether the user has requested a static interface.
    /// Returns:
    ///   Whether a slow, cancelable idle beat may be scheduled.
    func permitsIdleMotion(compact: Bool, reduceMotion: Bool) -> Bool {
        self != .hidden && self != .minimal && visualCue == .face && !compact && !reduceMotion
    }

    /// Describes the state without equating a paused face with readiness.
    ///
    /// Args:
    ///   language: Language currently displayed by the app.
    /// Returns:
    ///   A localized label for the complete companion.
    func accessibilityLabel(language: AppLanguage) -> String {
        switch self {
        case .hidden: return ""
        case .minimal:
            return language == .zh ? "注视启动已关闭" : "Look to Speak is off"
        case .standby:
            return language == .zh ? "注视启动待机" : "Look to Speak standby"
        case .paused:
            return language == .zh ? "注视启动已暂停，自动聚焦听写已关闭" : "Look to Speak paused. Focus Auto Dictation is off."
        case .waiting:
            return language == .zh ? "等待关注，尚未开始录音" : "Waiting for attention. Recording has not started."
        case .preparing:
            return language == .zh ? "正在准备，请继续面向屏幕" : "Preparing, keep facing the screen"
        case .ready:
            return language == .zh ? "看向屏幕开口已就绪，开口后开始录音" : "Look to Speak is ready. Start speaking to begin recording."
        case .listening:
            return language == .zh ? "正在听，录音进行中" : "Listening. Recording is in progress."
        case .thinking:
            return language == .zh ? "正在处理语音结果" : "Processing your speech"
        case .notice(let notice): return notice.message(language: language)
        }
    }
}

@MainActor
private final class LookToSpeakIndicatorPanel: NSPanel {
    /// Creates a nonactivating companion above menu chrome and below system menus.
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns visual feedback only; the caller owns preferences, camera, and audio.
@MainActor
final class LookToSpeakIndicatorController {
    private let panel = LookToSpeakIndicatorPanel()
    private let indicatorView = CameraCompanionPuppyView()
    private let workspaceNotifications = NSWorkspace.shared.notificationCenter
    private var requestedPresentation: LookToSpeakIndicatorPresentation?
    private var requestedLayout: CameraCompanionLayout?
    private var menuLayout: CameraCompanionLayout?
    private var expansionDeadline: TimeInterval?
    private var expansionTask: Task<Void, Never>?
    private var compact = true
    private var reduceMotion = false
    private var isPresented = false
    private var generation: UInt = 0
    private var idleTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private var placementRetention = CameraCompanionPlacementRetention()
    private var placementExpiryTask: Task<Void, Never>?
    private var scheduledPlacementDeadline: TimeInterval?
    private var motionObserver: NSObjectProtocol?
    private var surface: NSHostingView<CameraCompanionSurface>?
    private var menuContent: AnyView?
    private var currentBadge = CameraCompanionBadge.none
    private var requestedBadge = CameraCompanionBadge.none
    private var onPrimaryAction: (() -> Void)?

    /// Creates the companion without starting a camera, recording, or idle task.
    init() {
        panel.contentView = indicatorView
        indicatorView.onPrimaryAction = { [weak self] in self?.performPrimaryAction() }
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        motionObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.motionPreferenceDidChange() }
        }
    }

    /// Enables the shared queue action and the same menu offered by the status item.
    ///
    /// Args:
    ///   menu: Existing application menu with its live state and action coordinator.
    ///   onPrimaryAction: Action opening the same upper-right queue as the status item.
    func configureInteraction(menu: AnyView, onPrimaryAction: @escaping () -> Void) {
        menuContent = menu
        self.onPrimaryAction = onPrimaryAction
        updateSurface(force: true)
    }

    /// Invokes one explicit click without activating the app or starting a recording.
    private func performPrimaryAction() {
        guard publishVisibleAnchor() != nil else { return }
        onPrimaryAction?()
    }

    /// Rebuilds the lightweight host only when its count or available space changes.
    ///
    /// Args:
    ///   force: Whether a newly supplied menu must replace the initial native host.
    private func updateSurface(force: Bool = false) {
        let puppySize = requestedLayout.map {
            CameraCompanionSurfaceLayout.puppyFrame(panelFrame: $0.frame, badge: currentBadge).size
        } ?? (compact ? CameraCompanionPuppyStyle.compactSize : CameraCompanionPuppyStyle.preferredSize)
        let menuRowHeight = menuLayout?.frame.height ?? puppySize.height
        guard let menuContent else { return }
        if !force, let root = surface?.rootView, root.badge == currentBadge,
           root.puppySize == puppySize, root.menuRowHeight == menuRowHeight { return }
        let root = CameraCompanionSurface(
            puppy: indicatorView, badge: currentBadge, puppySize: puppySize, menuRowHeight: menuRowHeight, menu: menuContent,
            onBadgePress: { [weak self] in self?.performPrimaryAction() }
        )
        if let surface {
            surface.rootView = root
        } else {
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            panel.contentView = host
            surface = host
        }
    }

    deinit {
        idleTask?.cancel()
        visibilityTask?.cancel()
        placementExpiryTask?.cancel()
        expansionTask?.cancel()
        if let motionObserver { workspaceNotifications.removeObserver(motionObserver) }
    }

    /// Updates expressions and placement without replaying a ready acknowledgment.
    ///
    /// Args:
    ///   state: Current visual gate state supplied by the caller.
    ///   preparing: Whether automatic audio admission is still pending.
    ///   paused: Whether automatic dictation is disabled while Look stays enabled.
    ///   lookEnabled: Whether the puppy may wake up instead of resting as a minimal mark.
    ///   recording: Whether the shared session is actually recording.
    ///   processing: Whether the shared session is actually processing its result.
    ///   language: Current product language supplied by the owner.
    ///   screen: Target display, with a main-display fallback when nil.
    ///   occupiedMenuFrames: Known menu item bounds, or nil while layout is unknown.
    ///   badge: Desired mode or count, shown by the original status item if space is limited.
    ///   interactionFeedback: Captured destination wording while an utterance is active.
    ///   resolvedPresentation: Shared stabilized expression also sent to the companion board.
    ///   activity: Optional shared activity; real capture keeps the primary visual signal.
    func update(
        state: LookToSpeakState,
        preparing: Bool,
        paused: Bool = false,
        lookEnabled: Bool = true,
        recording: Bool = false,
        processing: Bool = false,
        language: AppLanguage,
        screen: NSScreen?,
        occupiedMenuFrames: [NSRect]? = nil,
        badge: CameraCompanionBadge = .none,
        interactionFeedback: PersonalAgentFeedback? = nil,
        resolvedPresentation: LookToSpeakIndicatorPresentation? = nil,
        activity: CompanionActivity? = nil
    ) {
        let presentation = resolvedPresentation ?? LookToSpeakIndicatorPresentation.resolve(
            state: state, preparing: preparing, paused: paused, lookEnabled: lookEnabled,
            recording: recording, processing: processing
        )
        guard presentation != .hidden else {
            hide(animated: false)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let cueDeadline = presentation.expansionDeadline(after: requestedPresentation, existing: expansionDeadline, now: now)
        requestedBadge = badge
        let changed = requestedPresentation != presentation
        let newReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motionChanged = reduceMotion != newReduceMotion
        reduceMotion = newReduceMotion
        if changed {
            invalidatePendingWork()
            requestedPresentation = presentation
        }
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            placementRetention.reset()
            synchronizePlacementExpiry()
            invalidatePendingWork()
            dismissPanel(animated: false)
            CameraCompanionControlState.shared.publish(frame: nil)
            return
        }
        let menuBarHeight = NSStatusBar.system.thickness
        let candidate = CameraCompanionSurfaceLayout.placement(badge: badge, resolve: { preferred, compact in
            CameraCompanionGeometry.layout(
                preferredSize: preferred, compactSize: compact,
                screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top, menuBarHeight: menuBarHeight,
                auxiliaryLeftArea: screen.auxiliaryTopLeftArea, auxiliaryRightArea: screen.auxiliaryTopRightArea,
                occupiedMenuFrames: occupiedMenuFrames, backingScale: screen.backingScaleFactor
            )
        })
        let context = CameraCompanionPlacementRetention.Context(
            displayID: (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
            screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top, menuBarHeight: menuBarHeight,
            auxiliaryLeftArea: screen.auxiliaryTopLeftArea, auxiliaryRightArea: screen.auxiliaryTopRightArea,
            backingScale: screen.backingScaleFactor
        )
        let placement = placementRetention.resolve(
            candidate: candidate.map { .init(layout: $0.layout, badge: $0.badge) }, context: context,
            menuGeometryUnknown: occupiedMenuFrames == nil,
            mayRetainVisiblePlacement: isPresented && panel.isVisible,
            now: now
        )
        synchronizePlacementExpiry()
        guard let placement else {
            invalidatePendingWork()
            dismissPanel(animated: false)
            CameraCompanionControlState.shared.publish(frame: nil)
            return
        }
        menuLayout = placement.layout
        currentBadge = placement.badge
        let layout: CameraCompanionLayout
        if let cueDeadline,
           NSApplication.shared.currentSystemPresentationOptions.isDisjoint(with: [.hideMenuBar, .autoHideMenuBar]),
           let expanded = CameraCompanionGeometry.expandedLayout(
               from: placement.layout, badge: currentBadge, screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
               menuBarHeight: menuBarHeight, occupiedMenuFrames: occupiedMenuFrames
           ) {
            setExpansionDeadline(cueDeadline)
            layout = expanded
        } else {
            setExpansionDeadline(nil)
            layout = placement.layout
        }

        // WindowServer may round half-point origins; compare requested geometry
        // so repeated state updates do not restart an unchanged listening cue.
        let layoutChanged = requestedLayout != layout
        if layoutChanged || motionChanged { invalidatePendingWork() }
        panel.title = "Personal Agent"
        applyLayout(layout)
        indicatorView.configure(
            presentation: presentation, language: language, compact: compact, scale: screen.backingScaleFactor,
            reduceMotion: reduceMotion,
            acknowledge: changed && presentation == .ready && !compact && !reduceMotion,
            stopMotion: changed || layoutChanged || motionChanged,
            activity: activity
        )
        visibilityTask?.cancel()
        visibilityTask = nil
        if reduceMotion || presentation == .minimal || compact { indicatorView.finishVisibilityTransition() }
        let newlyPresented = !isPresented || !panel.isVisible
        if newlyPresented {
            panel.orderFrontRegardless()
            indicatorView.setVisible(true, animated: !reduceMotion && presentation != .minimal && !compact)
        }
        isPresented = true
        guard let puppyFrame = publishVisibleAnchor() else { return }
        let semanticTitle = interactionFeedback?.title
            ?? presentation.accessibilityLabel(language: language)
        let reactionDescription = CompanionSignal.resolve(activity: activity, presentation: presentation)?.label(language: language) ?? ""
        let agentDescription = activity?.agentLabel(language: language) ?? ""
        let activityDescription = [reactionDescription, agentDescription == reactionDescription ? "" : agentDescription]
            .filter { !$0.isEmpty }.joined(separator: ". ")
        indicatorView.setAccessibilityLabel(["Personal Agent", semanticTitle, activityDescription]
            .filter { !$0.isEmpty }.joined(separator: ". "))
        let status = badge.accessibilityLabel(language: language)
        let phaseDescription = recording || processing || preparing
            ? presentation.accessibilityLabel(language: language) : ""
        let action = language == .zh ? "点击查看消息队列，右键打开菜单"
            : "Click for messages. Right-click to open the menu."
        indicatorView.setAccessibilityHelp([phaseDescription, activityDescription, status, interactionFeedback?.help ?? "", action]
            .filter { !$0.isEmpty }.joined(separator: ". "))
        indicatorView.toolTip = ["Personal Agent", semanticTitle, phaseDescription, activityDescription, status,
                                interactionFeedback?.help ?? "", action]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        if changed || layoutChanged || newlyPresented {
            let cameraLeft = screen.auxiliaryTopLeftArea?.maxX ?? screen.frame.midX
            let menuBottom = screen.frame.maxY - max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
            DebugFileLogger.log(
                "camera companion: pose=\(presentation) compact=\(compact) frame=\(layout.frame) "
                    + "cameraLeft=\(cameraLeft) menuBottom=\(menuBottom) puppyFrame=\(puppyFrame)"
                    + " actualFrame=\(panel.frame)"
            )
        }
        scheduleIdleIfNeeded()
    }

    /// Sizes the same interactive puppy for menu placement and temporary attention feedback.
    ///
    /// Args:
    ///   layout: The panel bounds validated for the current display and menu occupancy.
    private func applyLayout(_ layout: CameraCompanionLayout) {
        let frameChanged = requestedLayout != layout
        requestedLayout = layout
        compact = layout.compact
        updateSurface()
        if frameChanged { panel.setFrame(layout.frame, display: false) }
        let puppy = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: layout.frame, badge: currentBadge)
        indicatorView.frame = NSRect(origin: .zero, size: puppy.size)
    }

    /// Restores the latest menu placement even if no further semantic updates arrive.
    ///
    /// Args:
    ///   deadline: Monotonic expiry shared by repeated observations, or nil to cancel.
    private func setExpansionDeadline(_ deadline: TimeInterval?) {
        guard expansionDeadline != deadline else { return }
        expansionTask?.cancel()
        expansionTask = nil
        expansionDeadline = deadline
        guard let deadline else { return }
        expansionTask = Task { @MainActor [weak self] in
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard !Task.isCancelled, let self, self.expansionDeadline == deadline else { return }
            self.expansionTask = nil
            self.expansionDeadline = nil
            guard self.isPresented, let menuLayout = self.menuLayout else { return }
            self.applyLayout(menuLayout)
            _ = self.publishVisibleAnchor()
        }
    }

    /// Uses the actual placed window for feedback and the shared control surface.
    ///
    /// WindowServer may round a fractional requested origin, so derive the visible
    /// character bounds only after the window has been placed.
    ///
    /// Returns:
    ///   The physical character bounds, or nil while no reliable visible anchor exists.
    private func publishVisibleAnchor() -> NSRect? {
        guard isPresented, panel.isVisible, requestedLayout != nil,
              let screen = panel.screen, screen.frame.contains(panel.frame) else {
            CameraCompanionControlState.shared.publish(frame: nil)
            return nil
        }
        let frame = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: panel.frame, badge: currentBadge)
        indicatorView.frame = NSRect(origin: .zero, size: frame.size)
        CameraCompanionControlState.shared.publish(frame: frame, statusBadge: requestedBadge,
                                                  displayedBadge: currentBadge)
        return frame
    }

    /// Removes the companion and invalidates every delayed beat or fade callback.
    ///
    /// Args:
    ///   animated: Whether an already visible companion may use a short exit fade.
    func hide(animated: Bool = true) {
        CameraCompanionControlState.shared.publish(frame: nil)
        placementRetention.reset()
        synchronizePlacementExpiry()
        invalidatePendingWork()
        requestedPresentation = nil
        dismissPanel(animated: animated)
    }

    /// Keeps one fixed placement deadline independent of pose changes and idle animation tasks.
    private func synchronizePlacementExpiry() {
        let deadline = placementRetention.expiry
        guard scheduledPlacementDeadline != deadline else { return }
        placementExpiryTask?.cancel()
        placementExpiryTask = nil
        scheduledPlacementDeadline = deadline
        guard let deadline else { return }
        placementExpiryTask = Task { @MainActor [weak self] in
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard !Task.isCancelled, let self,
                  self.placementRetention.expire(expectedDeadline: deadline) else { return }
            self.placementExpiryTask = nil
            self.scheduledPlacementDeadline = nil
            self.invalidatePendingWork()
            self.dismissPanel(animated: false)
            CameraCompanionControlState.shared.publish(frame: nil)
        }
    }

    /// Invalidates every pending callback before a semantic or layout transition.
    private func invalidatePendingWork() {
        generation &+= 1
        idleTask?.cancel()
        visibilityTask?.cancel()
        idleTask = nil
        visibilityTask = nil
    }

    /// Schedules sparse finite gestures without retaining the controller in sleep.
    private func scheduleIdleIfNeeded() {
        guard isPresented,
              requestedPresentation?.permitsIdleMotion(compact: compact, reduceMotion: reduceMotion) == true else {
            idleTask?.cancel()
            idleTask = nil
            return
        }
        guard idleTask == nil else { return }
        let expectedGeneration = generation
        idleTask = Task { @MainActor [weak self] in
            var beat: UInt = 0
            while !Task.isCancelled {
                let interval = TimeInterval.random(in: CameraCompanionPuppyStyle.idleInterval)
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard !Task.isCancelled,
                      self?.performIdleGesture(expectedGeneration: expectedGeneration, beat: beat) == true else { return }
                beat &+= 1
            }
        }
    }

    /// Validates a delayed beat immediately before adding finite layer motion.
    ///
    /// Args:
    ///   expectedGeneration: State generation that originally scheduled the beat.
    ///   beat: Sequence number used to alternate blinks and small camera glances.
    /// Returns:
    ///   Whether this task still owns an expanded, visible companion.
    private func performIdleGesture(expectedGeneration: UInt, beat: UInt) -> Bool {
        guard generation == expectedGeneration, isPresented,
              requestedPresentation?.permitsIdleMotion(compact: compact, reduceMotion: reduceMotion) == true else { return false }
        indicatorView.playIdleGesture(beat: beat)
        return true
    }

    /// Stops current motion as soon as the system accessibility preference changes.
    private func motionPreferenceDidChange() {
        let newReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard reduceMotion != newReduceMotion else { return }
        reduceMotion = newReduceMotion
        invalidatePendingWork()
        indicatorView.stopCueMotion()
        indicatorView.finishVisibilityTransition()
        guard isPresented else {
            panel.orderOut(nil)
            return
        }
        indicatorView.setVisible(true, animated: false)
        indicatorView.updateStateMotion(reduceMotion: reduceMotion)
        scheduleIdleIfNeeded()
    }

    /// Fades out once while preventing stale dismissal from hiding a newer state.
    ///
    /// Args:
    ///   animated: Whether a visible companion should use the finite exit fade.
    private func dismissPanel(animated: Bool) {
        let wasPresented = isPresented
        let wasExpanded = expansionDeadline != nil
        setExpansionDeadline(nil)
        menuLayout = nil
        isPresented = false
        guard panel.isVisible else { return }
        guard animated, !wasExpanded, !reduceMotion, wasPresented else {
            indicatorView.setVisible(false, animated: false)
            panel.orderOut(nil)
            return
        }
        indicatorView.setVisible(false, animated: true)
        let expectedGeneration = generation
        visibilityTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(CameraCompanionPuppyStyle.disappearDuration)) } catch { return }
            guard let self, self.generation == expectedGeneration, !self.isPresented, !Task.isCancelled else { return }
            self.panel.orderOut(nil)
            self.visibilityTask = nil
        }
    }
}
