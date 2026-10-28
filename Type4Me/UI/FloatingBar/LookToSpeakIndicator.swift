import AppKit
import QuartzCore

/// Drawing and motion tokens for the small camera-side companion.
private enum LookToSpeakIndicatorStyle {
    static let preferredSize = NSSize(width: 30, height: 24)
    static let compactSize = NSSize(width: 14, height: 18)
    static let dotDiameter: CGFloat = 6
    static let minimumScale: CGFloat = 1
    static let outlinePixels: CGFloat = 1
    static let bodyRect = NSRect(x: 2, y: 2, width: 26, height: 20)
    static let bodyCornerRadius: CGFloat = 10
    static let leftEyeRect = NSRect(x: 9, y: 11.3, width: 3.4, height: 5.1)
    static let rightEyeRect = NSRect(x: 17, y: 11.3, width: 3.4, height: 5.1)
    static let relaxedEyeHeight: CGFloat = 3.9
    static let listeningEyeHeight: CGFloat = 4.3
    static let upwardGaze: CGFloat = 1.1
    static let thinkingGaze: CGFloat = 0.8
    static let mouthStart = NSPoint(x: 13.4, y: 7.2)
    static let mouthEnd = NSPoint(x: 18.1, y: 7.2)
    static let smileControl = NSPoint(x: 15.7, y: 5.5)
    static let relaxedSmileControl = NSPoint(x: 15.7, y: 6.6)
    static let mouthLineWidth: CGFloat = 1.1
    static let thinkingMouth = NSRect(x: 16.7, y: 6.1, width: 2.3, height: 2.4)
    static let listeningMouth = NSRect(x: 14.5, y: 6.9, width: 3.7, height: 1)
    static let eyebrowStart = NSPoint(x: 9, y: 18.3)
    static let eyebrowEnd = NSPoint(x: 12.2, y: 19.1)
    static let signalSize = NSSize(width: 14, height: 14)
    static let listeningBars = [
        NSRect(x: 0.5, y: 4, width: 3, height: 6),
        NSRect(x: 5.5, y: 1, width: 3, height: 12),
        NSRect(x: 10.5, y: 3, width: 3, height: 8),
    ]
    static let listeningDuration: TimeInterval = 0.86
    static let listeningValues: [[NSNumber]] = [
        [1, 0.45, 0.8, 0.6, 1], [1, 0.75, 0.45, 0.85, 1], [1, 0.5, 0.95, 0.55, 1],
    ]
    static let listeningTimes: [NSNumber] = [0, 0.25, 0.5, 0.75, 1]
    static let signalOutlineWidth: CGFloat = 0.5
    static let noticeStrokeStart = NSPoint(x: 7, y: 5.5)
    static let noticeStrokeEnd = NSPoint(x: 7, y: 12)
    static let noticeDot = NSRect(x: 6, y: 1, width: 2, height: 2)
    static let noticeLineWidth: CGFloat = 2.4
    static let bodyColor = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 0.98)
    static let noticeColor = NSColor(srgbRed: 0.96, green: 0.72, blue: 0.34, alpha: 1)
    static let outlineAlpha: CGFloat = 0.36
    static let relaxedEyeOpacity: Float = 0.84
    static let thinkingTilt: CGFloat = -0.045
    static let appearDuration: TimeInterval = 0.16
    static let disappearDuration: TimeInterval = 0.16
    static let idleInterval: ClosedRange<TimeInterval> = 6...10
    static let glanceCadence: UInt = 3
    static let glanceBeat: UInt = 1
    static let blinkDuration: TimeInterval = 0.42
    static let blinkValues: [NSNumber] = [1, 1, 0.12, 0.12, 1, 1]
    static let blinkTimes: [NSNumber] = [0, 0.20, 0.28, 0.40, 0.53, 1]
    static let glanceDuration: TimeInterval = 0.88
    static let glanceDistance: CGFloat = 1.1
    static let glanceValues: [CGFloat] = [0, 0.5, 1, 1, 0]
    static let glanceTimes: [NSNumber] = [0, 0.25, 0.45, 0.73, 1]
    static let glanceTilt: CGFloat = 0.055
    static let tiltValues: [CGFloat] = [0, 1, 1, 0]
    static let tiltTimes: [NSNumber] = [0, 0.30, 0.68, 1]
    static let acknowledgmentDuration: TimeInterval = 0.46
    static let nodDistance: CGFloat = 1.3
    static let nodValues: [CGFloat] = [0, 1, 0, -0.25, 0]
    static let nodTimes: [NSNumber] = [0, 0.30, 0.57, 0.76, 1]
}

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
            return language == .zh ? "暂时无法判断朝向" : "Visual direction unavailable"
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

    /// Uses a whole-face waveform only for capture and a large exclamation for actionable failures.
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
    ///   lookEnabled: Whether the companion may show its expanded face.
    ///   recording: Whether the shared recognition session is actually recording.
    ///   processing: Whether the shared session is actually processing its result.
    /// Returns:
    ///   A visible minimal dot when Look is off, or the current semantic expression.
    static func resolve(
        state: LookToSpeakState,
        preparing: Bool,
        paused: Bool = false,
        lookEnabled: Bool = true,
        recording: Bool = false,
        processing: Bool = false
    ) -> Self {
        if !lookEnabled { return .minimal }
        if recording { return .listening }
        if processing { return .thinking }
        if paused { return .paused }
        if preparing { return .preparing }
        switch state {
        case .disabled: return .standby
        case .waitingForFace, .waitingForAttention: return .waiting
        case .attentive: return .ready
        case .requestingPermission: return .notice(.cameraPermission)
        case .permissionDenied: return .notice(.permissionDenied)
        case .cameraUnavailable: return .notice(.cameraUnavailable)
        case .calibrating: return .notice(.calibration)
        case .analysisUnavailable: return .notice(.analysisUnavailable)
        }
    }

    /// Restricts the idle task to an expanded companion with motion permitted.
    ///
    /// Args:
    ///   compact: Whether menu occupancy permits only the small status dot.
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
    /// Creates a passive surface above menu chrome and below open system menus.
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .stationary, .ignoresCycle]
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns visual feedback only; the caller owns preferences, camera, and audio.
@MainActor
final class LookToSpeakIndicatorController {
    private let panel = LookToSpeakIndicatorPanel()
    private let indicatorView = LookToSpeakIndicatorView()
    private let workspaceNotifications = NSWorkspace.shared.notificationCenter
    private var requestedPresentation: LookToSpeakIndicatorPresentation?
    private var requestedLayout: CameraCompanionLayout?
    private var compact = true
    private var reduceMotion = false
    private var isPresented = false
    private var generation: UInt = 0
    private var idleTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private var motionObserver: NSObjectProtocol?

    /// Creates the companion without starting a camera, recording, or idle task.
    init() {
        panel.contentView = indicatorView
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        motionObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.motionPreferenceDidChange() }
        }
    }

    deinit {
        idleTask?.cancel()
        visibilityTask?.cancel()
        if let motionObserver { workspaceNotifications.removeObserver(motionObserver) }
    }

    /// Updates expressions and placement without replaying a ready acknowledgment.
    ///
    /// Args:
    ///   state: Current visual gate state supplied by the caller.
    ///   preparing: Whether automatic audio admission is still pending.
    ///   paused: Whether automatic dictation is disabled while Look stays enabled.
    ///   lookEnabled: Whether to show a face instead of a static minimal dot.
    ///   recording: Whether the shared session is actually recording.
    ///   processing: Whether the shared session is actually processing its result.
    ///   language: Current product language supplied by the owner.
    ///   screen: Target display, with a main-display fallback when nil.
    ///   occupiedMenuFrames: Known menu item bounds, or nil while layout is unknown.
    func update(
        state: LookToSpeakState,
        preparing: Bool,
        paused: Bool = false,
        lookEnabled: Bool = true,
        recording: Bool = false,
        processing: Bool = false,
        language: AppLanguage,
        screen: NSScreen?,
        occupiedMenuFrames: [NSRect]? = nil
    ) {
        let presentation = LookToSpeakIndicatorPresentation.resolve(
            state: state, preparing: preparing, paused: paused, lookEnabled: lookEnabled,
            recording: recording, processing: processing
        )
        let changed = requestedPresentation != presentation
        let newReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motionChanged = reduceMotion != newReduceMotion
        reduceMotion = newReduceMotion
        if changed {
            invalidatePendingWork()
            requestedPresentation = presentation
        }
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first,
              let layout = CameraCompanionGeometry.layout(
                preferredSize: presentation == .minimal
                    ? LookToSpeakIndicatorStyle.compactSize : LookToSpeakIndicatorStyle.preferredSize,
                compactSize: LookToSpeakIndicatorStyle.compactSize,
                screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top, menuBarHeight: NSStatusBar.system.thickness,
                auxiliaryLeftArea: screen.auxiliaryTopLeftArea, auxiliaryRightArea: screen.auxiliaryTopRightArea,
                occupiedMenuFrames: occupiedMenuFrames, backingScale: screen.backingScaleFactor
              ) else {
            invalidatePendingWork()
            dismissPanel(animated: false)
            return
        }

        // WindowServer may round half-point origins; compare requested geometry
        // so repeated state updates do not restart an unchanged listening cue.
        let layoutChanged = requestedLayout != layout
        if layoutChanged || motionChanged { invalidatePendingWork() }
        requestedLayout = layout
        compact = layout.compact
        panel.title = language == .zh ? "镜头边的小伙伴" : "Camera companion"
        if layoutChanged { panel.setFrame(layout.frame, display: false) }
        indicatorView.frame = NSRect(origin: .zero, size: layout.frame.size)
        indicatorView.configure(
            presentation: presentation, language: language, compact: compact, scale: screen.backingScaleFactor,
            reduceMotion: reduceMotion,
            acknowledge: changed && presentation == .ready && !compact && !reduceMotion,
            stopMotion: changed || layoutChanged || motionChanged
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
        if changed || layoutChanged || newlyPresented {
            let cameraLeft = screen.auxiliaryTopLeftArea?.maxX ?? screen.frame.midX
            let menuBottom = screen.frame.maxY - max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
            DebugFileLogger.log(
                "camera companion: pose=\(presentation) compact=\(compact) frame=\(layout.frame) "
                    + "cameraLeft=\(cameraLeft) menuBottom=\(menuBottom)"
            )
        }
        scheduleIdleIfNeeded()
    }

    /// Removes the companion and invalidates every delayed beat or fade callback.
    ///
    /// Args:
    ///   animated: Whether an already visible companion may use a short exit fade.
    func hide(animated: Bool = true) {
        invalidatePendingWork()
        requestedPresentation = nil
        dismissPanel(animated: animated)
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
                let interval = TimeInterval.random(in: LookToSpeakIndicatorStyle.idleInterval)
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
        isPresented = false
        indicatorView.stopCueMotion()
        guard panel.isVisible else { return }
        guard animated, !reduceMotion, wasPresented else {
            indicatorView.setVisible(false, animated: false)
            panel.orderOut(nil)
            return
        }
        indicatorView.setVisible(false, animated: true)
        let expectedGeneration = generation
        visibilityTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(LookToSpeakIndicatorStyle.disappearDuration)) } catch { return }
            guard let self, self.generation == expectedGeneration, !self.isPresented, !Task.isCancelled else { return }
            self.panel.orderOut(nil)
            self.visibilityTask = nil
        }
    }
}

@MainActor
private final class LookToSpeakIndicatorView: NSView {
    private let characterLayer = CALayer()
    private let bodyLayer = CAShapeLayer()
    private let faceLayer = CALayer()
    private let leftEye = CALayer()
    private let rightEye = CALayer()
    private let mouthLayer = CAShapeLayer()
    private let eyebrowLayer = CAShapeLayer()
    private let noticeGlyph = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private let listeningBars = LookToSpeakIndicatorStyle.listeningBars.map { _ in CAShapeLayer() }
    private var presentation: LookToSpeakIndicatorPresentation = .hidden
    private var compact = true
    private var scale = LookToSpeakIndicatorStyle.minimumScale
    private var drawingScale: CGFloat = 1

    /// Builds the dark bean and full-size shape signals without a colored corner dot.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        layer?.masksToBounds = true
        layer?.addSublayer(characterLayer)
        characterLayer.addSublayer(bodyLayer)
        characterLayer.addSublayer(faceLayer)
        for eye in [leftEye, rightEye] { faceLayer.addSublayer(eye) }
        faceLayer.addSublayer(mouthLayer)
        faceLayer.addSublayer(eyebrowLayer)
        layer?.addSublayer(dotLayer)
        for bar in listeningBars { layer?.addSublayer(bar) }
        layer?.addSublayer(noticeGlyph)
        for shape in [mouthLayer, eyebrowLayer, noticeGlyph] { shape.lineCap = .round }
        setAccessibilityRole(.image)
    }

    /// Rejects archive-based creation because the companion is configured in code.
    required init?(coder: NSCoder) { return nil }

    /// Updates a stable expression without interrupting an unchanged idle gesture.
    ///
    /// Args:
    ///   presentation: Semantic expression to render.
    ///   language: Language for the complete accessible label.
    ///   compact: Whether available menu space permits only a small status dot.
    ///   scale: Number of physical pixels per display point.
    ///   reduceMotion: Whether state signals must remain static.
    ///   acknowledge: Whether to play one nod for a new ready interval.
    ///   stopMotion: Whether previous finite gestures must be brought to rest.
    func configure(
        presentation: LookToSpeakIndicatorPresentation,
        language: AppLanguage,
        compact: Bool,
        scale: CGFloat,
        reduceMotion: Bool,
        acknowledge: Bool,
        stopMotion: Bool
    ) {
        self.presentation = presentation
        self.compact = compact
        self.scale = max(LookToSpeakIndicatorStyle.minimumScale, scale)
        if stopMotion { stopCueMotion() }
        setAccessibilityElement(presentation != .hidden)
        setAccessibilityLabel(presentation.accessibilityLabel(language: language))
        layoutCharacter()
        refreshColors()
        updateStateMotion(reduceMotion: reduceMotion)
        if acknowledge { acknowledgeReady() }
    }

    /// Stops all finite character gestures at their static model-layer poses.
    func stopCueMotion() {
        for mark in [characterLayer, faceLayer, leftEye, rightEye, mouthLayer, eyebrowLayer, noticeGlyph] + listeningBars {
            mark.removeAllAnimations()
        }
    }

    /// Animates a recording-state symbol without claiming that bar height measures sound level.
    ///
    /// Args:
    ///   reduceMotion: Keeps a recognizable static waveform when motion is disabled.
    func updateStateMotion(reduceMotion: Bool) {
        for (index, bar) in listeningBars.enumerated() {
            guard presentation.visualCue == .listening, !reduceMotion else {
                bar.removeAnimation(forKey: "listening")
                continue
            }
            guard bar.animation(forKey: "listening") == nil else { continue }
            let motion = CAKeyframeAnimation(keyPath: "transform.scale.y")
            motion.values = LookToSpeakIndicatorStyle.listeningValues[index]
            motion.keyTimes = LookToSpeakIndicatorStyle.listeningTimes
            motion.duration = LookToSpeakIndicatorStyle.listeningDuration
            motion.repeatCount = .infinity
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.add(motion, forKey: "listening")
        }
    }

    /// Settles an active visibility transition immediately for reduced motion.
    func finishVisibilityTransition() {
        layer?.removeAnimation(forKey: "visibility")
    }

    /// Changes opacity with a single finite, replaceable compositor animation.
    ///
    /// Args:
    ///   visible: Requested visibility after the transition.
    ///   animated: Whether a short fade is permitted.
    func setVisible(_ visible: Bool, animated: Bool) {
        guard let layer else { return }
        if !visible { stopCueMotion() }
        let start = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: "visibility")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = visible ? 1 : 0
        CATransaction.commit()
        guard animated else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = start
        animation.toValue = layer.opacity
        animation.duration = visible ? LookToSpeakIndicatorStyle.appearDuration : LookToSpeakIndicatorStyle.disappearDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "visibility")
    }

    /// Plays one blink, occasionally paired with a small glance toward the camera.
    ///
    /// Args:
    ///   beat: Sparse idle sequence number supplied by the controller.
    func playIdleGesture(beat: UInt) {
        guard !compact, presentation != .minimal, presentation != .hidden else { return }
        for eye in [leftEye, rightEye] {
            let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
            blink.values = LookToSpeakIndicatorStyle.blinkValues
            blink.keyTimes = LookToSpeakIndicatorStyle.blinkTimes
            blink.duration = LookToSpeakIndicatorStyle.blinkDuration
            eye.add(blink, forKey: "idleBlink")
        }
        guard presentation != .listening,
              beat % LookToSpeakIndicatorStyle.glanceCadence == LookToSpeakIndicatorStyle.glanceBeat else { return }
        let glance = CAKeyframeAnimation(keyPath: "transform.translation.x")
        glance.values = LookToSpeakIndicatorStyle.glanceValues.map {
            NSNumber(value: Double($0 * LookToSpeakIndicatorStyle.glanceDistance * drawingScale))
        }
        glance.keyTimes = LookToSpeakIndicatorStyle.glanceTimes
        glance.duration = LookToSpeakIndicatorStyle.glanceDuration
        glance.isAdditive = true
        glance.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        faceLayer.add(glance, forKey: "idleGlance")
        let tilt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        tilt.values = LookToSpeakIndicatorStyle.tiltValues.map {
            NSNumber(value: Double($0 * LookToSpeakIndicatorStyle.glanceTilt))
        }
        tilt.keyTimes = LookToSpeakIndicatorStyle.tiltTimes
        tilt.duration = LookToSpeakIndicatorStyle.glanceDuration
        tilt.isAdditive = true
        tilt.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        characterLayer.add(tilt, forKey: "idleTilt")
    }

    /// Recomputes all drawing bounds when the menu strip clamps the canvas height.
    override func layout() {
        super.layout()
        layoutCharacter()
    }

    /// Refreshes resolved colors without restarting any motion.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    /// Draws entirely within the canvas without depending on a shadow.
    private func layoutCharacter() {
        let canvas = LookToSpeakIndicatorStyle.preferredSize
        drawingScale = max(0, min(1, bounds.width / canvas.width, bounds.height / canvas.height))
        let dotOnly = compact || presentation == .minimal
        let signal = presentation.visualCue != .face && presentation != .hidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        characterLayer.isHidden = dotOnly || presentation == .hidden
        dotLayer.isHidden = !dotOnly || presentation == .hidden
        faceLayer.isHidden = signal
        characterLayer.transform = CATransform3DIdentity
        characterLayer.frame = NSRect(
            x: (bounds.width - canvas.width * drawingScale) / 2,
            y: (bounds.height - canvas.height * drawingScale) / 2,
            width: canvas.width * drawingScale, height: canvas.height * drawingScale
        )
        characterLayer.transform = CATransform3DMakeRotation(
            presentation == .thinking ? LookToSpeakIndicatorStyle.thinkingTilt : 0, 0, 0, 1
        )
        bodyLayer.frame = scaled(LookToSpeakIndicatorStyle.bodyRect)
        bodyLayer.path = CGPath(
            roundedRect: NSRect(origin: .zero, size: bodyLayer.bounds.size),
            cornerWidth: LookToSpeakIndicatorStyle.bodyCornerRadius * drawingScale,
            cornerHeight: LookToSpeakIndicatorStyle.bodyCornerRadius * drawingScale, transform: nil
        )
        faceLayer.frame = NSRect(origin: .zero, size: characterLayer.bounds.size)
        layoutFace()
        layoutSignal()
        dotLayer.frame = bounds
        let dotDiameter = min(LookToSpeakIndicatorStyle.dotDiameter, bounds.width, bounds.height)
        if signal {
            dotLayer.path = CGPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: bounds.width / 2, cornerHeight: bounds.width / 2, transform: nil
            )
        } else {
            dotLayer.path = CGPath(ellipseIn: NSRect(
                x: bounds.midX - dotDiameter / 2, y: bounds.midY - dotDiameter / 2,
                width: dotDiameter, height: dotDiameter
            ), transform: nil)
        }
        CATransaction.commit()
    }

    /// Gives paused, listening, and thinking faces distinct quiet static poses.
    private func layoutFace() {
        var left = LookToSpeakIndicatorStyle.leftEyeRect
        var right = LookToSpeakIndicatorStyle.rightEyeRect
        if presentation == .paused {
            left.size.height = LookToSpeakIndicatorStyle.relaxedEyeHeight
            right.size.height = LookToSpeakIndicatorStyle.relaxedEyeHeight
        } else if presentation == .listening {
            left.size.height = LookToSpeakIndicatorStyle.listeningEyeHeight
            right.size.height = LookToSpeakIndicatorStyle.listeningEyeHeight
        } else if presentation == .thinking || presentation == .preparing {
            left.origin.y += LookToSpeakIndicatorStyle.upwardGaze
            right.origin.y += LookToSpeakIndicatorStyle.upwardGaze
            left.origin.x += LookToSpeakIndicatorStyle.thinkingGaze
            right.origin.x += LookToSpeakIndicatorStyle.thinkingGaze
        }
        leftEye.frame = scaled(left)
        rightEye.frame = scaled(right)
        leftEye.cornerRadius = leftEye.bounds.width / 2
        rightEye.cornerRadius = rightEye.bounds.width / 2
        mouthLayer.frame = faceLayer.bounds
        let mouth = CGMutablePath()
        if presentation == .thinking || presentation == .preparing {
            mouth.addEllipse(in: scaled(LookToSpeakIndicatorStyle.thinkingMouth))
        } else if presentation == .listening {
            let rect = scaled(LookToSpeakIndicatorStyle.listeningMouth)
            mouth.addRoundedRect(in: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2)
        } else {
            mouth.move(to: scaled(LookToSpeakIndicatorStyle.mouthStart))
            mouth.addQuadCurve(
                to: scaled(LookToSpeakIndicatorStyle.mouthEnd),
                control: scaled(presentation == .ready ? LookToSpeakIndicatorStyle.smileControl : LookToSpeakIndicatorStyle.relaxedSmileControl)
            )
        }
        mouthLayer.path = mouth
        eyebrowLayer.frame = faceLayer.bounds
        let eyebrow = CGMutablePath()
        eyebrow.move(to: scaled(LookToSpeakIndicatorStyle.eyebrowStart))
        eyebrow.addLine(to: scaled(LookToSpeakIndicatorStyle.eyebrowEnd))
        eyebrowLayer.path = eyebrow
        eyebrowLayer.isHidden = presentation != .thinking && presentation != .preparing
    }

    /// Centers distinct, legible symbols; transient visual uncertainty keeps the normal face.
    private func layoutSignal() {
        let size = LookToSpeakIndicatorStyle.signalSize
        let origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        for (index, bar) in listeningBars.enumerated() {
            bar.isHidden = presentation.visualCue != .listening
            let rect = LookToSpeakIndicatorStyle.listeningBars[index].offsetBy(dx: origin.x, dy: origin.y)
            bar.frame = rect
            bar.path = CGPath(roundedRect: NSRect(origin: .zero, size: rect.size),
                              cornerWidth: rect.width / 2, cornerHeight: rect.width / 2, transform: nil)
        }
        noticeGlyph.frame = NSRect(origin: origin, size: size)
        noticeGlyph.isHidden = presentation.visualCue != .attention
        let glyph = CGMutablePath()
        glyph.move(to: LookToSpeakIndicatorStyle.noticeStrokeStart)
        glyph.addLine(to: LookToSpeakIndicatorStyle.noticeStrokeEnd)
        glyph.addEllipse(in: LookToSpeakIndicatorStyle.noticeDot)
        noticeGlyph.path = glyph
    }

    /// Scales a design-space rectangle and aligns it with physical pixels.
    ///
    /// Args:
    ///   rect: Rectangle in the preferred-size design canvas.
    /// Returns:
    ///   Rectangle scaled for the available menu strip.
    private func scaled(_ rect: NSRect) -> NSRect {
        NSRect(
            x: (rect.minX * drawingScale * scale).rounded() / scale,
            y: (rect.minY * drawingScale * scale).rounded() / scale,
            width: (rect.width * drawingScale * scale).rounded() / scale,
            height: (rect.height * drawingScale * scale).rounded() / scale
        )
    }

    /// Applies the same design-space scale to a path control point.
    ///
    /// Args:
    ///   point: Point in the preferred-size design canvas.
    /// Returns:
    ///   Point scaled for the available menu strip.
    private func scaled(_ point: NSPoint) -> NSPoint {
        NSPoint(x: point.x * drawingScale, y: point.y * drawingScale)
    }

    /// Keeps the bean and eyes legible on light and dark menu bar backgrounds.
    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let layers: [CALayer] = [
                characterLayer, bodyLayer, faceLayer, leftEye, rightEye, mouthLayer,
                eyebrowLayer, noticeGlyph, dotLayer,
            ] + listeningBars
            layer?.contentsScale = scale
            for mark in layers { mark.contentsScale = scale }
            let outline = NSColor.white.withAlphaComponent(LookToSpeakIndicatorStyle.outlineAlpha).cgColor
            bodyLayer.fillColor = LookToSpeakIndicatorStyle.bodyColor.cgColor
            bodyLayer.strokeColor = outline
            bodyLayer.lineWidth = LookToSpeakIndicatorStyle.outlinePixels / scale
            dotLayer.fillColor = LookToSpeakIndicatorStyle.bodyColor.cgColor
            dotLayer.strokeColor = outline
            dotLayer.lineWidth = LookToSpeakIndicatorStyle.outlinePixels / scale
            for eye in [leftEye, rightEye] {
                eye.backgroundColor = NSColor.white.cgColor
                eye.opacity = presentation == .paused ? LookToSpeakIndicatorStyle.relaxedEyeOpacity : 1
            }
            mouthLayer.fillColor = presentation == .listening ? NSColor.white.cgColor : nil
            mouthLayer.strokeColor = NSColor.white.cgColor
            mouthLayer.lineWidth = max(1 / scale, LookToSpeakIndicatorStyle.mouthLineWidth * drawingScale)
            eyebrowLayer.fillColor = nil
            eyebrowLayer.strokeColor = NSColor.white.cgColor
            eyebrowLayer.lineWidth = mouthLayer.lineWidth
            for bar in listeningBars {
                bar.fillColor = NSColor.white.cgColor
                bar.strokeColor = LookToSpeakIndicatorStyle.bodyColor.cgColor
                bar.lineWidth = LookToSpeakIndicatorStyle.signalOutlineWidth
            }
            noticeGlyph.fillColor = LookToSpeakIndicatorStyle.noticeColor.cgColor
            noticeGlyph.strokeColor = LookToSpeakIndicatorStyle.noticeColor.cgColor
            noticeGlyph.lineWidth = LookToSpeakIndicatorStyle.noticeLineWidth
            CATransaction.commit()
        }
    }

    /// Plays one small upward nod when a new ready interval is first presented.
    private func acknowledgeReady() {
        let nod = CAKeyframeAnimation(keyPath: "transform.translation.y")
        nod.values = LookToSpeakIndicatorStyle.nodValues.map {
            NSNumber(value: Double($0 * LookToSpeakIndicatorStyle.nodDistance * drawingScale))
        }
        nod.keyTimes = LookToSpeakIndicatorStyle.nodTimes
        nod.duration = LookToSpeakIndicatorStyle.acknowledgmentDuration
        nod.isAdditive = true
        nod.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        characterLayer.add(nod, forKey: "readyNod")
    }
}
