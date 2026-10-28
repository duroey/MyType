import AppKit
import QuartzCore

/// Visual constants for the quiet camera-edge acknowledgment.
private enum LookToSpeakIndicatorStyle {
    static let canvasWidth: CGFloat = 80
    static let strokesAreaHeight: CGFloat = 28
    static let strokeSize = NSSize(width: 18, height: 4)
    static let readyGap: CGFloat = 8
    static let neutralGap: CGFloat = 16
    static let acknowledgmentGap: CGFloat = 24
    static let readyOpacity: Float = 1
    static let neutralOpacity: Float = 0.72
    static let acknowledgmentStartOpacity: Float = 0.38
    static let acknowledgmentPeakOpacity: Float = 1
    static let acknowledgmentPeakTime: NSNumber = 0.35
    static let topInset: CGFloat = 12
    static let screenInset: CGFloat = 4
    static let minimumScale: CGFloat = 1
    static let noticeGap: CGFloat = 5
    static let noticeHeight: CGFloat = 26
    static let noticeHorizontalInset: CGFloat = 12
    static let noticeCornerRadius: CGFloat = 6
    static let noticeMaximumWidth: CGFloat = 360
    static let noticeFontSize: CGFloat = 11
    static let noticeTextHeight: CGFloat = 17
    static let lineShadowOpacity: Float = 0.28
    static let lineShadowRadius: CGFloat = 1
    static let lineShadowOffset = NSSize(width: 0, height: -1)
    static let noticeBackgroundAlpha: CGFloat = 0.96
    static let outlineAlpha: CGFloat = 0.30
    static let outlinePixelWidth: CGFloat = 0.5
    static let appearDuration: TimeInterval = 0.16
    static let disappearDuration: TimeInterval = 0.16
    static let acknowledgmentDuration: TimeInterval = 0.48
    static let approachDuration: TimeInterval = 0.26
    static let noticeDelay: Duration = .seconds(0.9)
    static let noticeVisibleDuration: Duration = .seconds(2.24)
    static let noticeCooldown: TimeInterval = 30
    static let badgeCornerRadius: CGFloat = 14
    static let badgeShadowOpacity: Float = 0.20
    static let badgeShadowRadius: CGFloat = 3
    static let badgeBackground = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 0.96)
    static let readyBackground = NSColor(srgbRed: 0.08, green: 0.36, blue: 0.50, alpha: 0.98)
}

/// The small set of useful notices, rather than the camera's full state stream.
enum LookToSpeakIndicatorNotice: Hashable {
    case cameraPermission
    case permissionDenied
    case cameraUnavailable
    case calibration
    case analysisUnavailable

    /// Returns brief, actionable guidance in the language supplied by the caller.
    ///
    /// Args:
    ///   language: Language currently displayed by the app.
    /// Returns:
    ///   A single line shown only after the state has remained stable.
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

/// A presentation-only mapping that never authorizes audio capture.
enum LookToSpeakIndicatorPresentation: Equatable {
    case hidden
    case standby
    case paused
    case waiting
    case preparing
    case ready
    case notice(LookToSpeakIndicatorNotice)

    /// Selects quiet feedback while keeping pending admission distinct from ready.
    ///
    /// Args:
    ///   state: Current visual gate state.
    ///   preparing: Whether automatic recording is still being prepared.
    ///   paused: Whether automatic dictation is disabled while visual feedback stays enabled.
    /// Returns:
    ///   A discoverable standby/waiting cue, separate from recording readiness.
    static func resolve(state: LookToSpeakState, preparing: Bool, paused: Bool = false) -> Self {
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

    /// Describes the semantic state for assistive technology without visible copy.
    ///
    /// Args:
    ///   language: Language currently displayed by the app.
    /// Returns:
    ///   A localized label that does not imply recording has already started.
    func accessibilityLabel(language: AppLanguage) -> String {
        switch self {
        case .hidden: return ""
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
        case .notice(let notice): return notice.message(language: language)
        }
    }
}

/// Pure geometry shared by the controller and hardware-free presentation checks.
enum LookToSpeakIndicatorGeometry {
    /// Places every pixel of the panel below both the menu bar and notch.
    ///
    /// Args:
    ///   size: Desired content size in points.
    ///   screenFrame: Entire display rectangle in global coordinates.
    ///   visibleFrame: Display area available below system chrome.
    ///   safeAreaTop: Height reserved for a camera notch.
    ///   menuBarHeight: System menu bar height, including when it auto-hides.
    ///   anchorX: Camera center, or nil to use the display center.
    ///   backingScale: Number of physical pixels per point.
    /// Returns:
    ///   A pixel-aligned frame below system chrome and within the visible width.
    static func frame(
        size: NSSize,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        safeAreaTop: CGFloat,
        menuBarHeight: CGFloat,
        anchorX: CGFloat? = nil,
        backingScale: CGFloat
    ) -> NSRect {
        let scale = max(LookToSpeakIndicatorStyle.minimumScale, backingScale)
        let horizontalInset = LookToSpeakIndicatorStyle.screenInset
        let width = min(size.width, max(0, visibleFrame.width - horizontalInset * 2))
        let center = anchorX ?? screenFrame.midX
        let x = min(max(center - width / 2, visibleFrame.minX + horizontalInset), visibleFrame.maxX - horizontalInset - width)
        let chromeBottom = min(visibleFrame.maxY, screenFrame.maxY - max(safeAreaTop, menuBarHeight))
        let top = chromeBottom - LookToSpeakIndicatorStyle.topInset
        return NSRect(
            x: (x * scale).rounded() / scale,
            y: ((top - size.height) * scale).rounded(.down) / scale,
            width: width,
            height: size.height
        )
    }
}

@MainActor
private final class LookToSpeakIndicatorPanel: NSPanel {
    /// Creates a transparent, passive surface below system menus.
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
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

/// Owns only visual feedback; its caller owns recording, camera, and preferences.
@MainActor
final class LookToSpeakIndicatorController {
    private let panel = LookToSpeakIndicatorPanel()
    private let indicatorView = LookToSpeakIndicatorView()
    private var requestedPresentation: LookToSpeakIndicatorPresentation?
    private var visiblePresentation: LookToSpeakIndicatorPresentation?
    private var language: AppLanguage = .en
    private var targetScreen: NSScreen?
    private var reduceMotion = false
    private var isPresented = false
    private var generation: UInt = 0
    private var noticeTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private var lastNoticeTimes: [LookToSpeakIndicatorNotice: TimeInterval] = [:]

    /// Creates the passive indicator without showing it or reading app preferences.
    init() {
        panel.contentView = indicatorView
    }

    deinit {
        noticeTask?.cancel()
        visibilityTask?.cancel()
    }

    /// Updates presentation without replaying acknowledgments on repeated frames.
    ///
    /// Args:
    ///   state: Current visual gate state.
    ///   preparing: Whether audio admission is still pending; overrides state.
    ///   paused: Whether automatic dictation is disabled without hiding the indicator.
    ///   language: Current product language supplied by the owner.
    ///   screen: Target display, with a safe main-display fallback when nil.
    func update(state: LookToSpeakState, preparing: Bool, paused: Bool = false, language: AppLanguage, screen: NSScreen?) {
        let presentation = LookToSpeakIndicatorPresentation.resolve(state: state, preparing: preparing, paused: paused)
        let changed = presentation != requestedPresentation
        let newReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motionChanged = reduceMotion != newReduceMotion
        self.language = language
        targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        reduceMotion = newReduceMotion
        guard targetScreen != nil, presentation != .hidden else {
            hide(animated: true)
            return
        }
        guard changed else {
            if motionChanged && reduceMotion {
                indicatorView.stopCueMotion()
                indicatorView.finishVisibilityTransition()
                if !isPresented {
                    visibilityTask?.cancel()
                    visibilityTask = nil
                    panel.orderOut(nil)
                }
            }
            if isPresented {
                refreshLayout(presentation: visiblePresentation ?? presentation, acknowledge: false, stopMotion: motionChanged)
            }
            return
        }

        invalidatePendingWork()
        requestedPresentation = presentation
        switch presentation {
        case .hidden: break
        case .standby, .paused, .waiting, .preparing, .ready:
            present(presentation, acknowledge: presentation == .ready)
        case .notice(let notice):
            present(.waiting, acknowledge: false)
            scheduleNotice(notice)
        }
    }

    /// Cancels pending feedback so a recording phase can completely own the UI.
    ///
    /// Args:
    ///   animated: Whether an already visible mark may fade before dismissal.
    func hide(animated: Bool = true) {
        invalidatePendingWork()
        requestedPresentation = nil
        visiblePresentation = nil
        dismissPanel(animated: animated)
    }

    /// Invalidates every delayed callback before applying a new semantic state.
    private func invalidatePendingWork() {
        generation &+= 1
        noticeTask?.cancel()
        visibilityTask?.cancel()
        noticeTask = nil
        visibilityTask = nil
    }

    /// Shows one stable notice after a delay and enforces a per-notice cooldown.
    ///
    /// Args:
    ///   notice: The localized guidance category to schedule.
    private func scheduleNotice(_ notice: LookToSpeakIndicatorNotice) {
        let now = ProcessInfo.processInfo.systemUptime
        if let lastTime = lastNoticeTimes[notice], now - lastTime < LookToSpeakIndicatorStyle.noticeCooldown { return }
        let expectedGeneration = generation
        noticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: LookToSpeakIndicatorStyle.noticeDelay) } catch { return }
            guard let self, self.generation == expectedGeneration,
                  self.requestedPresentation == .notice(notice), !Task.isCancelled else { return }
            self.lastNoticeTimes[notice] = ProcessInfo.processInfo.systemUptime
            self.present(.notice(notice), acknowledge: false)
            do { try await Task.sleep(for: LookToSpeakIndicatorStyle.noticeVisibleDuration) } catch { return }
            guard self.generation == expectedGeneration, !Task.isCancelled else { return }
            self.present(.waiting, acknowledge: false)
            self.noticeTask = nil
        }
    }

    /// Presents a mark or brief notice without activating the app.
    ///
    /// Args:
    ///   presentation: The requested content, already separated from audio state.
    ///   acknowledge: Whether this is a new ready interval.
    private func present(_ presentation: LookToSpeakIndicatorPresentation, acknowledge: Bool) {
        visibilityTask?.cancel()
        visibilityTask = nil
        visiblePresentation = presentation
        refreshLayout(presentation: presentation, acknowledge: acknowledge, stopMotion: true)
        isPresented = true
        panel.orderFrontRegardless()
        indicatorView.setVisible(true, animated: !reduceMotion)
        DebugFileLogger.log("attention indicator: presentation=\(presentation) visible=\(panel.isVisible) frame=\(NSStringFromRect(panel.frame))")
    }

    /// Applies new screen, language, and motion values without restarting timers.
    ///
    /// Args:
    ///   presentation: Currently visible semantic content.
    ///   acknowledge: Whether to play the single ready acknowledgment.
    ///   stopMotion: Whether existing cue motion must be brought to rest.
    private func refreshLayout(presentation: LookToSpeakIndicatorPresentation, acknowledge: Bool, stopMotion: Bool) {
        guard let screen = targetScreen else { return }
        panel.title = language == .zh ? "注视启动" : "Look to Speak"
        if reduceMotion { indicatorView.finishVisibilityTransition() }
        let widthLimit = max(0, screen.visibleFrame.width - LookToSpeakIndicatorStyle.screenInset * 2)
        let size = indicatorView.contentSize(presentation: presentation, language: language, widthLimit: widthLimit)
        let anchorX: CGFloat?
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, right.minX > left.maxX {
            anchorX = (left.maxX + right.minX) / 2
        } else {
            anchorX = nil
        }
        let frame = LookToSpeakIndicatorGeometry.frame(
            size: size, screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top, menuBarHeight: NSStatusBar.system.thickness,
            anchorX: anchorX, backingScale: screen.backingScaleFactor
        )
        panel.setFrame(frame, display: false)
        indicatorView.frame = NSRect(origin: .zero, size: frame.size)
        indicatorView.configure(presentation: presentation, language: language, scale: screen.backingScaleFactor,
                                acknowledge: acknowledge && !reduceMotion, stopMotion: stopMotion || reduceMotion)
        if let requestedPresentation {
            indicatorView.setAccessibilityLabel(requestedPresentation.accessibilityLabel(language: language))
        }
    }

    /// Fades out once; a second hide immediately clears a pending dismissal.
    ///
    /// Args:
    ///   animated: Whether a visible mark should use the short exit fade.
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
    private let badgeBackground = CALayer()
    private let leftStroke = CALayer()
    private let rightStroke = CALayer()
    private let noticeBackground = CALayer()
    private let noticeLabel = NSTextField(labelWithString: "")
    private var presentation: LookToSpeakIndicatorPresentation = .hidden
    private var scale = LookToSpeakIndicatorStyle.minimumScale

    /// Creates the two marks and a normally hidden single-line notice.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        badgeBackground.cornerRadius = LookToSpeakIndicatorStyle.badgeCornerRadius
        badgeBackground.shadowColor = NSColor.black.cgColor
        badgeBackground.shadowOpacity = LookToSpeakIndicatorStyle.badgeShadowOpacity
        badgeBackground.shadowRadius = LookToSpeakIndicatorStyle.badgeShadowRadius
        badgeBackground.shadowOffset = LookToSpeakIndicatorStyle.lineShadowOffset
        layer?.addSublayer(badgeBackground)
        for stroke in [leftStroke, rightStroke] {
            stroke.cornerRadius = LookToSpeakIndicatorStyle.strokeSize.height / 2
            stroke.shadowColor = NSColor.black.cgColor
            stroke.shadowOpacity = LookToSpeakIndicatorStyle.lineShadowOpacity
            stroke.shadowRadius = LookToSpeakIndicatorStyle.lineShadowRadius
            stroke.shadowOffset = LookToSpeakIndicatorStyle.lineShadowOffset
            layer?.addSublayer(stroke)
        }
        noticeBackground.cornerRadius = LookToSpeakIndicatorStyle.noticeCornerRadius
        layer?.addSublayer(noticeBackground)
        noticeLabel.font = .systemFont(ofSize: LookToSpeakIndicatorStyle.noticeFontSize, weight: .medium)
        noticeLabel.alignment = .center
        noticeLabel.lineBreakMode = .byTruncatingTail
        noticeLabel.maximumNumberOfLines = 1
        noticeLabel.setAccessibilityElement(false)
        addSubview(noticeLabel)
        setAccessibilityRole(.staticText)
    }

    /// Rejects archive-based creation because this view is configured in code.
    required init?(coder: NSCoder) { return nil }

    /// Measures the optional notice without constructing a window or reading state.
    ///
    /// Args:
    ///   presentation: Content whose dimensions are needed.
    ///   language: Language to use for text measurement.
    ///   widthLimit: Available display width after safe horizontal insets.
    /// Returns:
    ///   A compact transparent canvas, enlarged only for a temporary notice.
    func contentSize(presentation: LookToSpeakIndicatorPresentation, language: AppLanguage, widthLimit: CGFloat) -> NSSize {
        guard case .notice(let notice) = presentation else {
            return NSSize(width: min(widthLimit, LookToSpeakIndicatorStyle.canvasWidth), height: LookToSpeakIndicatorStyle.strokesAreaHeight)
        }
        let font = NSFont.systemFont(ofSize: LookToSpeakIndicatorStyle.noticeFontSize, weight: .medium)
        let width = (notice.message(language: language) as NSString).size(withAttributes: [.font: font]).width
        return NSSize(
            width: min(widthLimit, LookToSpeakIndicatorStyle.noticeMaximumWidth,
                       max(LookToSpeakIndicatorStyle.canvasWidth, ceil(width) + LookToSpeakIndicatorStyle.noticeHorizontalInset * 2)),
            height: LookToSpeakIndicatorStyle.strokesAreaHeight + LookToSpeakIndicatorStyle.noticeGap + LookToSpeakIndicatorStyle.noticeHeight
        )
    }

    /// Updates semantic content while keeping repeated state frames visually still.
    ///
    /// Args:
    ///   presentation: Content to render.
    ///   language: Language for both visible and accessible labels.
    ///   scale: Display backing scale used for crisp physical-pixel outlines.
    ///   acknowledge: Whether to bring the two ready marks together once.
    ///   stopMotion: Whether to stop an acknowledgment already in progress.
    func configure(presentation: LookToSpeakIndicatorPresentation, language: AppLanguage, scale: CGFloat,
                   acknowledge: Bool, stopMotion: Bool) {
        self.presentation = presentation
        self.scale = max(LookToSpeakIndicatorStyle.minimumScale, scale)
        if stopMotion { stopCueMotion() }
        if case .notice(let notice) = presentation {
            noticeLabel.stringValue = notice.message(language: language)
            noticeLabel.isHidden = false
            noticeBackground.isHidden = false
        } else {
            noticeLabel.isHidden = true
            noticeBackground.isHidden = true
        }
        setAccessibilityElement(presentation != .hidden)
        setAccessibilityLabel(presentation.accessibilityLabel(language: language))
        layoutMarks()
        refreshColors()
        if acknowledge { acknowledgeReady() }
    }

    /// Stops finite cue animations and leaves both marks at their model values.
    func stopCueMotion() {
        leftStroke.removeAllAnimations()
        rightStroke.removeAllAnimations()
    }

    /// Settles an active fade immediately when the user requests reduced motion.
    func finishVisibilityTransition() {
        layer?.removeAnimation(forKey: "visibility")
    }

    /// Changes overall opacity using a single cancelable compositor animation.
    ///
    /// Args:
    ///   visible: Target visibility.
    ///   animated: Whether to apply the short appearance or disappearance fade.
    func setVisible(_ visible: Bool, animated: Bool) {
        guard let layer else { return }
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

    override func layout() {
        super.layout()
        layoutMarks()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    /// Aligns both marks and the optional notice with the panel's fixed top edge.
    private func layoutMarks() {
        let gap = presentation == .ready ? LookToSpeakIndicatorStyle.readyGap : LookToSpeakIndicatorStyle.neutralGap
        let size = LookToSpeakIndicatorStyle.strokeSize
        let y = bounds.maxY - LookToSpeakIndicatorStyle.strokesAreaHeight / 2 - size.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badgeBackground.frame = NSRect(
            x: (bounds.width - LookToSpeakIndicatorStyle.canvasWidth) / 2,
            y: bounds.maxY - LookToSpeakIndicatorStyle.strokesAreaHeight,
            width: LookToSpeakIndicatorStyle.canvasWidth,
            height: LookToSpeakIndicatorStyle.strokesAreaHeight
        )
        leftStroke.frame = NSRect(x: bounds.midX - gap / 2 - size.width, y: y, width: size.width, height: size.height)
        rightStroke.frame = NSRect(x: bounds.midX + gap / 2, y: y, width: size.width, height: size.height)
        noticeBackground.frame = NSRect(x: 0, y: 0, width: bounds.width, height: LookToSpeakIndicatorStyle.noticeHeight)
        CATransaction.commit()
        noticeLabel.frame = NSRect(
            x: LookToSpeakIndicatorStyle.noticeHorizontalInset,
            y: (LookToSpeakIndicatorStyle.noticeHeight - LookToSpeakIndicatorStyle.noticeTextHeight) / 2,
            width: max(0, bounds.width - LookToSpeakIndicatorStyle.noticeHorizontalInset * 2),
            height: LookToSpeakIndicatorStyle.noticeTextHeight
        )
    }

    /// Resolves system appearance colors for crisp strokes on light and dark apps.
    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = scale
            badgeBackground.contentsScale = scale
            badgeBackground.backgroundColor = (presentation == .ready
                ? LookToSpeakIndicatorStyle.readyBackground : LookToSpeakIndicatorStyle.badgeBackground).cgColor
            badgeBackground.borderWidth = LookToSpeakIndicatorStyle.outlinePixelWidth / scale
            badgeBackground.borderColor = NSColor.white.withAlphaComponent(LookToSpeakIndicatorStyle.outlineAlpha).cgColor
            for stroke in [leftStroke, rightStroke] {
                stroke.contentsScale = scale
                stroke.backgroundColor = NSColor.white.cgColor
                stroke.opacity = presentation == .ready ? LookToSpeakIndicatorStyle.readyOpacity : LookToSpeakIndicatorStyle.neutralOpacity
                stroke.borderWidth = LookToSpeakIndicatorStyle.outlinePixelWidth / scale
                stroke.borderColor = NSColor.white.withAlphaComponent(LookToSpeakIndicatorStyle.outlineAlpha).cgColor
            }
            noticeBackground.contentsScale = scale
            noticeBackground.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(LookToSpeakIndicatorStyle.noticeBackgroundAlpha).cgColor
            noticeBackground.borderWidth = 1 / scale
            noticeBackground.borderColor = NSColor.separatorColor.cgColor
            CATransaction.commit()
            noticeLabel.textColor = .labelColor
        }
    }

    /// Plays one inward movement and one brightness accent, then stays still.
    private func acknowledgeReady() {
        let shift = (LookToSpeakIndicatorStyle.acknowledgmentGap - LookToSpeakIndicatorStyle.readyGap) / 2
        for (stroke, offset) in [(leftStroke, -shift), (rightStroke, shift)] {
            let position = CABasicAnimation(keyPath: "position.x")
            position.fromValue = stroke.position.x + offset
            position.toValue = stroke.position.x
            position.duration = LookToSpeakIndicatorStyle.approachDuration
            position.timingFunction = CAMediaTimingFunction(name: .easeOut)
            stroke.add(position, forKey: "acknowledgmentPosition")
            let brightness = CAKeyframeAnimation(keyPath: "opacity")
            brightness.values = [LookToSpeakIndicatorStyle.acknowledgmentStartOpacity,
                                 LookToSpeakIndicatorStyle.acknowledgmentPeakOpacity, LookToSpeakIndicatorStyle.readyOpacity]
            brightness.keyTimes = [0, LookToSpeakIndicatorStyle.acknowledgmentPeakTime, 1]
            brightness.duration = LookToSpeakIndicatorStyle.acknowledgmentDuration
            brightness.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            stroke.add(brightness, forKey: "acknowledgmentBrightness")
        }
    }
}
