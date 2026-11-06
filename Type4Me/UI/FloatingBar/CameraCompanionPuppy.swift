import AppKit
import QuartzCore

/// Rendering tokens for the black puppy with a white chest and paws.
enum CameraCompanionPuppyStyle {
    static let preferredSize = NSSize(width: 36, height: 28)
    static let compactSize = NSSize(width: 14, height: 18)
    static let menuBarSize = NSSize(width: 26, height: 22)
    static let appearDuration: TimeInterval = 0.16
    static let disappearDuration: TimeInterval = 0.16
    static let idleInterval: ClosedRange<TimeInterval> = 6...10
    static let minimumBackingScale: CGFloat = 1
    static let motionInset: CGFloat = 0.9
    static let compactInset: CGFloat = 0.6
    static let compactHeadBounds = NSRect(x: 10, y: 0, width: 25, height: 21)
    static let compactSignalSpace: CGFloat = 5.2
    static let headPivot = NSPoint(x: 17, y: 11)
    static let leftEarPivot = NSPoint(x: 15, y: 21)
    static let rightEarPivot = NSPoint(x: 24, y: 21)
    static let tailPivot = NSPoint(x: 9, y: 5)
    static let bodyLineWidth: CGFloat = 0.8
    static let headLineWidth: CGFloat = 0.85
    static let tailLineWidth: CGFloat = 3
    static let tailOutlineWidth = tailLineWidth + bodyLineWidth
    static let browLineWidth: CGFloat = 1.3
    static let mouthLineWidth: CGFloat = 0.75
    static let furColor = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.094, alpha: 1)
    static let darkFurColor = NSColor(srgbRed: 0.043, green: 0.047, blue: 0.055, alpha: 1)
    static let whiteFurColor = NSColor(srgbRed: 0.941, green: 0.949, blue: 0.957, alpha: 1)
    static let muzzleColor = NSColor(srgbRed: 0.110, green: 0.122, blue: 0.137, alpha: 1)
    static let innerEarColor = NSColor(srgbRed: 0.153, green: 0.165, blue: 0.184, alpha: 1)
    static let eyeColor = NSColor(srgbRed: 0.969, green: 0.976, blue: 0.984, alpha: 1)
    static let lightOutline = NSColor(srgbRed: 0.235, green: 0.255, blue: 0.282, alpha: 1)
    static let darkOutline = NSColor(srgbRed: 0.459, green: 0.478, blue: 0.506, alpha: 1)
    static let eyeSize = NSSize(width: 3.2, height: 4)
    static let eyeWidthScales: [CGFloat] = [1, 0.7]
    static let eyeCenters = [NSPoint(x: 19.2, y: 17.4), NSPoint(x: 24.7, y: 17)]
    static let pupilRect = NSRect(x: 1.4, y: 0.8, width: 1.1, height: 2.2)
    static let relaxedEyeOpening: CGFloat = 0.56
    static let waitingEyeOpening: CGFloat = 0.48
    static let closedEyeOpening: CGFloat = 0.10
    static let attentiveEyeOpening: CGFloat = 1.10
    static let restingHeadOffset: CGFloat = -2.2
    static let waitingHeadOffset = NSPoint(x: -0.2, y: -2.6)
    static let compactWaitingHeadOffset = NSPoint(x: -0.2, y: -2.0)
    static let waitingHeadTilt: CGFloat = -0.10
    static let attentiveHeadOffset = NSPoint(x: 0.25, y: 0.35)
    static let attentivePupilOffset = NSPoint(x: -0.25, y: 0.05)
    static let relaxedLeftEarTilt: CGFloat = 0.48
    static let relaxedRightEarTilt: CGFloat = -0.48
    static let listeningHeadOffset = NSPoint(x: 1.1, y: 0.55)
    static let listeningEarTilt: CGFloat = -0.035
    static let thinkingHeadTilt: CGFloat = 0.08
    static let thinkingPupilOffset = NSPoint(x: 0.15, y: 0.55)
    static let signalSize = NSSize(width: 7, height: 4)
    static let fullSignalOrigin = NSPoint(x: 10.5, y: 5.5)
    static let compactSignalBottom: CGFloat = 0.8
    static let signalBars = [
        NSRect(x: 0, y: 0.9, width: 1.2, height: 2.2),
        NSRect(x: 2.9, y: 0, width: 1.2, height: 4),
        NSRect(x: 5.8, y: 0.55, width: 1.2, height: 2.9),
    ]
    static let signalOutlineWidth: CGFloat = 0.4
    static let attentionLineWidth: CGFloat = 1.1
    static let attentionStart = NSPoint(x: 3.5, y: 1.9)
    static let attentionEnd = NSPoint(x: 3.5, y: 3.8)
    static let attentionDot = NSRect(x: 3.05, y: 0.2, width: 0.9, height: 0.9)
    static let listeningDuration: TimeInterval = 1.12
    static let listeningBarValues: [[NSNumber]] = [
        [1, 0.5, 0.8, 0.6, 1], [1, 0.75, 0.45, 0.85, 1], [1, 0.55, 0.95, 0.5, 1],
    ]
    static let listeningTimes: [NSNumber] = [0, 0.25, 0.5, 0.75, 1]
    static let tailWag: CGFloat = 0.18
    static let tailWagValues: [CGFloat] = [0, 1, 0, -1, 0]
    static let blinkDuration: TimeInterval = 0.28
    static let blinkValues: [CGFloat] = [1, 0.10, 0.10, 1]
    static let blinkTimes: [NSNumber] = [0, 0.28, 0.40, 1]
    static let glanceCadence: UInt = 3
    static let glanceBeat: UInt = 1
    static let glanceDuration: TimeInterval = 0.78
    static let glanceDistance: CGFloat = 0.50
    static let glanceValues: [CGFloat] = [0, 1, 1, 0]
    static let glanceTimes: [NSNumber] = [0, 0.30, 0.70, 1]
    static let idleEarTilt: CGFloat = 0.035
    static let nodDuration: TimeInterval = 0.46
    static let nodDistance: CGFloat = 0.60
    static let nodSettleDistance: CGFloat = -0.10
    static let nodTimes: [NSNumber] = [0, 0.60, 0.80, 1]
    static let poseTransitionDuration: TimeInterval = 0.30
    static let listeningTransitionDuration: TimeInterval = 0.22
    static let restingTransitionDuration: TimeInterval = 0.36
    static let eyeTransitionDuration: TimeInterval = 0.22
    static let earTransitionDuration: TimeInterval = 0.34
    static let signalTransitionDuration: TimeInterval = 0.14
}

/// Original short-coated puppy, sitting in three-quarter view within a 36-by-28 canvas.
private enum CameraCompanionPuppyPaths {
    static let tail = make { p in
        p.move(to: .init(x: 9, y: 23))
        p.addCurve(to: .init(x: 4, y: 15), control1: .init(x: 2, y: 24), control2: .init(x: 1, y: 18))
    }
    static let tailTip = make { p in
        p.move(to: .init(x: 4, y: 15))
        p.addQuadCurve(to: .init(x: 2.6, y: 18), control: .init(x: 2, y: 15.5))
    }
    static let body = make { p in
        p.move(to: .init(x: 12, y: 13))
        p.addQuadCurve(to: .init(x: 22, y: 17), control: .init(x: 18, y: 12))
        p.addLine(to: .init(x: 24, y: 23))
        p.addQuadCurve(to: .init(x: 19, y: 26), control: .init(x: 25, y: 26))
        p.addLine(to: .init(x: 9, y: 26))
        p.addQuadCurve(to: .init(x: 8, y: 21), control: .init(x: 6, y: 24))
        p.addLine(to: .init(x: 9, y: 17))
        p.closeSubpath()
    }
    static let saddle = make { p in
        p.move(to: .init(x: 12, y: 14))
        p.addQuadCurve(to: .init(x: 21, y: 17), control: .init(x: 17, y: 12))
        p.addLine(to: .init(x: 21.5, y: 21))
        p.addQuadCurve(to: .init(x: 10, y: 22), control: .init(x: 17, y: 19))
        p.addLine(to: .init(x: 9, y: 18))
        p.closeSubpath()
    }
    static let chest = make { p in
        p.move(to: .init(x: 18.1, y: 16.2))
        p.addQuadCurve(to: .init(x: 22.3, y: 17.4), control: .init(x: 20.5, y: 15.7))
        p.addQuadCurve(to: .init(x: 23, y: 21.3), control: .init(x: 23, y: 19.1))
        p.addLine(to: .init(x: 21.8, y: 22.5))
        p.addLine(to: .init(x: 21.2, y: 23.8))
        p.addLine(to: .init(x: 19.9, y: 22.6))
        p.addLine(to: .init(x: 18.5, y: 22.8))
        p.addLine(to: .init(x: 18.9, y: 21.2))
        p.addLine(to: .init(x: 17.5, y: 20.4))
        p.addQuadCurve(to: .init(x: 18.1, y: 16.2), control: .init(x: 18.9, y: 18.3))
        p.closeSubpath()
    }
    static let leftEar = make { p in
        p.move(to: .init(x: 14, y: 9))
        p.addQuadCurve(to: .init(x: 12, y: 2), control: .init(x: 11.5, y: 5))
        p.addQuadCurve(to: .init(x: 14, y: 2), control: .init(x: 12.5, y: 0.7))
        p.addLine(to: .init(x: 19, y: 7))
        p.closeSubpath()
    }
    static let rightEar = make { p in
        p.move(to: .init(x: 22, y: 7))
        p.addLine(to: .init(x: 24, y: 2.8))
        p.addQuadCurve(to: .init(x: 26, y: 4), control: .init(x: 25, y: 2))
        p.addLine(to: .init(x: 27, y: 9))
        p.closeSubpath()
    }
    static let leftInnerEar = make { p in
        p.move(to: .init(x: 13.5, y: 3.9))
        p.addLine(to: .init(x: 14.8, y: 7.1))
        p.addLine(to: .init(x: 17, y: 7.3))
        p.closeSubpath()
    }
    static let rightInnerEar = make { p in
        p.move(to: .init(x: 24.4, y: 4.5))
        p.addLine(to: .init(x: 23.8, y: 7.3))
        p.addLine(to: .init(x: 25.7, y: 7.7))
        p.closeSubpath()
    }
    static let head = make { p in
        p.move(to: .init(x: 14, y: 7.7))
        p.addQuadCurve(to: .init(x: 22.4, y: 6.7), control: .init(x: 18, y: 5))
        p.addQuadCurve(to: .init(x: 27.7, y: 10.6), control: .init(x: 26.8, y: 7.8))
        p.addLine(to: .init(x: 32.4, y: 12))
        p.addQuadCurve(to: .init(x: 32, y: 15.6), control: .init(x: 34, y: 13.2))
        p.addLine(to: .init(x: 27.1, y: 17.2))
        p.addQuadCurve(to: .init(x: 19.3, y: 18.3), control: .init(x: 24, y: 20))
        p.addLine(to: .init(x: 15.6, y: 17.5))
        p.addQuadCurve(to: .init(x: 11.8, y: 12), control: .init(x: 11.1, y: 15.9))
        p.addLine(to: .init(x: 12.6, y: 9.2))
        p.closeSubpath()
    }
    static let tuft = make { p in
        p.move(to: .init(x: 16, y: 7.2))
        p.addQuadCurve(to: .init(x: 22.4, y: 7.1), control: .init(x: 19.1, y: 5.8))
        p.addLine(to: .init(x: 20.6, y: 8.1))
        p.addLine(to: .init(x: 18.2, y: 7.5))
        p.closeSubpath()
    }
    static let brows = make { p in
        p.move(to: .init(x: 17.6, y: 8.7))
        p.addQuadCurve(to: .init(x: 20.5, y: 8.6), control: .init(x: 19, y: 8))
        p.move(to: .init(x: 23.4, y: 8.9))
        p.addQuadCurve(to: .init(x: 25.3, y: 9), control: .init(x: 24.4, y: 8.4))
    }
    static let closedEyes = make { p in
        p.move(to: .init(x: 17.6, y: 10.6))
        p.addQuadCurve(to: .init(x: 20.8, y: 10.6), control: .init(x: 19.2, y: 12))
        p.move(to: .init(x: 23.7, y: 11))
        p.addQuadCurve(to: .init(x: 25.7, y: 11), control: .init(x: 24.7, y: 12.1))
    }
    static let muzzle = make { p in
        p.move(to: .init(x: 26.3, y: 12))
        p.addQuadCurve(to: .init(x: 32.2, y: 12.3), control: .init(x: 29.3, y: 10.9))
        p.addQuadCurve(to: .init(x: 31.4, y: 15.5), control: .init(x: 34, y: 13.4))
        p.addLine(to: .init(x: 27.6, y: 16.7))
        p.addQuadCurve(to: .init(x: 26.3, y: 12), control: .init(x: 25.5, y: 15))
        p.closeSubpath()
    }
    static let nose = make { p in
        p.move(to: .init(x: 31.1, y: 12))
        p.addQuadCurve(to: .init(x: 33.1, y: 12.6), control: .init(x: 32.5, y: 11.6))
        p.addQuadCurve(to: .init(x: 32.2, y: 14.2), control: .init(x: 33.5, y: 13.6))
        p.addQuadCurve(to: .init(x: 31.1, y: 12), control: .init(x: 30.9, y: 13.9))
        p.closeSubpath()
    }
    static let mouth = make { p in
        p.move(to: .init(x: 31.7, y: 14.4))
        p.addQuadCurve(to: .init(x: 27.4, y: 15.6), control: .init(x: 30.7, y: 16))
    }
    static let paws = make { p in
        p.move(to: .init(x: 8.4, y: 24.5))
        p.addQuadCurve(to: .init(x: 13.8, y: 24.5), control: .init(x: 11, y: 23.7))
        p.addQuadCurve(to: .init(x: 12.8, y: 26.5), control: .init(x: 14.8, y: 26.5))
        p.addLine(to: .init(x: 8.9, y: 26.5))
        p.addQuadCurve(to: .init(x: 8.4, y: 24.5), control: .init(x: 7.6, y: 26))
        p.closeSubpath()
        p.move(to: .init(x: 18, y: 24.2))
        p.addQuadCurve(to: .init(x: 22.2, y: 24.3), control: .init(x: 20, y: 23.7))
        p.addLine(to: .init(x: 23.8, y: 25.6))
        p.addQuadCurve(to: .init(x: 21.9, y: 26.6), control: .init(x: 24.2, y: 26.6))
        p.addLine(to: .init(x: 18.8, y: 26.6))
        p.addQuadCurve(to: .init(x: 18, y: 24.2), control: .init(x: 17.2, y: 26.2))
        p.closeSubpath()
    }

    /// Converts the SVG's downward Y axis once while preserving its original path.
    ///
    /// Args:
    ///   build: Commands expressed in the original SVG's design coordinates.
    /// Returns:
    ///   A native path in AppKit's upward Y coordinate system.
    private static func make(_ build: (CGMutablePath) -> Void) -> CGPath {
        let original = CGMutablePath()
        build(original)
        let result = CGMutablePath()
        result.addPath(original, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CameraCompanionPuppyStyle.preferredSize.height))
        return result
    }
}

/// Native vector feedback that forwards activation to the shared session's owner.
@MainActor
final class CameraCompanionPuppyView: NSView {
    /// Requests the owner's primary action without opening any capture device here.
    var onPrimaryAction: (() -> Void)?

    private let puppyLayer = CALayer()
    private let tailLayer = CALayer()
    private let headLayer = CALayer()
    private let leftEarLayer = CALayer()
    private let rightEarLayer = CALayer()
    private let body = CAShapeLayer()
    private let saddle = CAShapeLayer()
    private let chest = CAShapeLayer()
    private let tailOutline = CAShapeLayer()
    private let tail = CAShapeLayer()
    private let tailTip = CAShapeLayer()
    private let leftEar = CAShapeLayer()
    private let rightEar = CAShapeLayer()
    private let leftInnerEar = CAShapeLayer()
    private let rightInnerEar = CAShapeLayer()
    private let head = CAShapeLayer()
    private let tuft = CAShapeLayer()
    private let brows = CAShapeLayer()
    private let closedEyes = CAShapeLayer()
    private let muzzle = CAShapeLayer()
    private let nose = CAShapeLayer()
    private let mouth = CAShapeLayer()
    private let paws = CAShapeLayer()
    private let eyeLayers = [CALayer(), CALayer()]
    private let eyeWhites = [CAShapeLayer(), CAShapeLayer()]
    private let pupils = [CAShapeLayer(), CAShapeLayer()]
    private let signalLayer = CALayer()
    private let signalBars = [CALayer(), CALayer(), CALayer()]
    private let attention = CAShapeLayer()
    private var presentation: LookToSpeakIndicatorPresentation = .hidden
    private var compact = true
    private var reduceMotion = false
    private var isVisible = false
    private var stateMotionActive = false
    private var scale = CameraCompanionPuppyStyle.minimumBackingScale
    private var drawingUnit: CGFloat = 1
    private var eyeOpening: CGFloat = 1
    private var renderedSize = NSSize.zero

    /// Captures the displayed pose before an interrupted animation is removed.
    private struct VisiblePose {
        let transforms: [(layer: CALayer, value: CATransform3D)]
        let opacities: [(layer: CALayer, value: Float)]
    }

    /// Builds the side-sitting puppy from native vector shapes with no image resources.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        layer?.masksToBounds = true
        layer?.addSublayer(puppyLayer)
        puppyLayer.addSublayer(tailLayer)
        tailLayer.addSublayer(tailOutline); tailLayer.addSublayer(tail); tailLayer.addSublayer(tailTip)
        puppyLayer.addSublayer(body); puppyLayer.addSublayer(saddle); puppyLayer.addSublayer(chest)
        puppyLayer.addSublayer(headLayer)
        headLayer.addSublayer(leftEarLayer); headLayer.addSublayer(rightEarLayer)
        leftEarLayer.addSublayer(leftEar); leftEarLayer.addSublayer(leftInnerEar)
        rightEarLayer.addSublayer(rightEar); rightEarLayer.addSublayer(rightInnerEar)
        for shape in [head, tuft, brows, closedEyes, muzzle, nose, mouth] { headLayer.addSublayer(shape) }
        for index in eyeLayers.indices {
            headLayer.addSublayer(eyeLayers[index])
            eyeLayers[index].addSublayer(eyeWhites[index])
            eyeLayers[index].addSublayer(pupils[index])
        }
        puppyLayer.addSublayer(paws)
        layer?.addSublayer(signalLayer)
        for bar in signalBars { signalLayer.addSublayer(bar) }
        signalLayer.addSublayer(attention)
        configurePaths()
        setAccessibilityRole(.button)
    }

    /// Rejects archive-based construction because all paths are configured in code.
    required init?(coder: NSCoder) { return nil }

    /// Handles the first click while the user's editor remains the active application.
    ///
    /// Args:
    ///   event: Optional first mouse event supplied by AppKit.
    /// Returns:
    ///   True so the nonactivating companion responds without a focus-changing click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Forwards a single left-button release inside the puppy to its owner.
    ///
    /// Args:
    ///   event: Mouse release expressed in the containing window's coordinates.
    override func mouseUp(with event: NSEvent) {
        guard event.type == .leftMouseUp, event.clickCount == 1,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPrimaryAction?()
    }

    /// Performs the same primary action when activated through accessibility.
    ///
    /// Returns:
    ///   Whether an owner supplied and received the primary action.
    override func accessibilityPerformPress() -> Bool {
        guard let onPrimaryAction else { return false }
        onPrimaryAction()
        return true
    }

    /// Applies a semantic expression without restarting an unchanged listening loop.
    ///
    /// Args:
    ///   presentation: Semantic state supplied by the shared session's owner.
    ///   language: Current product language for the complete accessible label.
    ///   compact: Whether menu occupancy permits only the simplified puppy head.
    ///   scale: Physical pixels per display point.
    ///   reduceMotion: Whether the user requests static feedback.
    ///   acknowledge: Whether a new ready interval should receive one short nod.
    ///   stopMotion: Whether earlier finite and state animations must be canceled.
    func configure(
        presentation: LookToSpeakIndicatorPresentation,
        language: AppLanguage,
        compact: Bool,
        scale: CGFloat,
        reduceMotion: Bool,
        acknowledge: Bool,
        stopMotion: Bool
    ) {
        let newScale = max(CameraCompanionPuppyStyle.minimumBackingScale, scale)
        let semanticChanged = self.presentation != presentation
        let previousPose = visiblePose()
        let changed = semanticChanged || self.compact != compact || self.scale != newScale
        let motionChanged = self.reduceMotion != reduceMotion
        let layoutChanged = renderedSize != bounds.size
        if stopMotion || changed || motionChanged || layoutChanged { stopCueMotion() }
        self.presentation = presentation
        self.compact = compact
        self.scale = newScale
        self.reduceMotion = reduceMotion
        if presentation == .minimal || compact || reduceMotion { finishVisibilityTransition() }
        setAccessibilityElement(presentation != .hidden)
        setAccessibilityLabel(presentation.accessibilityLabel(language: language))
        if changed || layoutChanged {
            layoutPuppy()
            refreshColors()
        }
        let animatePose = (changed || stopMotion || layoutChanged) && isVisible && !reduceMotion
            && presentation != .hidden
        if animatePose {
            animatePoseTransition(from: previousPose, acknowledge: acknowledge && presentation == .ready && !compact)
        }
        updateStateMotion(reduceMotion: reduceMotion,
                          settlingDuration: animatePose ? poseTransitionDuration : 0)
    }

    /// Removes every character and state animation while preserving static poses.
    func stopCueMotion() {
        for mark in poseLayers + [signalLayer, closedEyes] + signalBars {
            mark.removeAllAnimations()
        }
        stateMotionActive = false
    }

    /// Immediately settles an existing fade when reduced motion or Off requires it.
    func finishVisibilityTransition() {
        layer?.removeAnimation(forKey: "visibility")
    }

    /// Changes overall visibility and cancels character motion before hiding.
    ///
    /// Args:
    ///   visible: Requested final visibility.
    ///   animated: Whether a finite appearance or disappearance fade is permitted.
    func setVisible(_ visible: Bool, animated: Bool) {
        let previousPose = visiblePose()
        isVisible = visible
        if !visible {
            stopCueMotion()
            if animated && !reduceMotion && !compact {
                animatePoseTransition(from: previousPose, acknowledge: false)
            }
        }
        guard let layer else { return }
        let start = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: "visibility")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = visible ? 1 : 0
        CATransaction.commit()
        if animated && !reduceMotion && presentation != .minimal && !compact {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = start
            fade.toValue = layer.opacity
            fade.duration = visible ? CameraCompanionPuppyStyle.appearDuration : CameraCompanionPuppyStyle.disappearDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "visibility")
        }
        if visible { updateStateMotion(reduceMotion: reduceMotion) }
    }

    /// Blinks sparsely; only actual processing receives an unrelated idle glance.
    ///
    /// Args:
    ///   beat: Idle sequence number owned by the controller's cancelable task.
    func playIdleGesture(beat: UInt) {
        guard isVisible, presentation.permitsIdleMotion(compact: compact, reduceMotion: reduceMotion) else { return }
        for eye in eyeLayers {
            let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
            blink.values = CameraCompanionPuppyStyle.blinkValues.map { NSNumber(value: Double($0 * eyeOpening)) }
            blink.keyTimes = CameraCompanionPuppyStyle.blinkTimes
            blink.duration = CameraCompanionPuppyStyle.blinkDuration
            blink.timingFunctions = segmentTimingFunctions(count: CameraCompanionPuppyStyle.blinkTimes.count)
            eye.add(blink, forKey: "idleBlink")
        }
        // Waiting and ready keep their attention poses. An idle gesture must not
        // imitate the moment when the camera actually acquires attention.
        guard presentation == .thinking,
              beat % CameraCompanionPuppyStyle.glanceCadence == CameraCompanionPuppyStyle.glanceBeat else { return }
        for pupil in pupils {
            let glance = CAKeyframeAnimation(keyPath: "transform.translation.x")
            glance.values = CameraCompanionPuppyStyle.glanceValues.map {
                NSNumber(value: Double($0 * CameraCompanionPuppyStyle.glanceDistance))
            }
            glance.keyTimes = CameraCompanionPuppyStyle.glanceTimes
            glance.duration = CameraCompanionPuppyStyle.glanceDuration
            glance.isAdditive = true
            glance.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pupil.add(glance, forKey: "idleGlance")
        }
        let ear = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        ear.values = CameraCompanionPuppyStyle.glanceValues.map {
            NSNumber(value: Double($0 * CameraCompanionPuppyStyle.idleEarTilt))
        }
        ear.keyTimes = CameraCompanionPuppyStyle.glanceTimes
        ear.duration = CameraCompanionPuppyStyle.glanceDuration
        ear.isAdditive = true
        leftEarLayer.add(ear, forKey: "idleEar")
    }

    /// Runs compositor loops only while the shared session is visibly listening.
    ///
    /// Args:
    ///   reduceMotion: Latest accessibility preference supplied by the controller.
    ///   settlingDuration: Time for an interrupted tail to settle before its next loop.
    func updateStateMotion(reduceMotion: Bool, settlingDuration: TimeInterval = 0) {
        self.reduceMotion = reduceMotion
        guard isVisible, presentation == .listening, !reduceMotion else {
            if stateMotionActive {
                tailLayer.removeAnimation(forKey: "listeningTail")
                for bar in signalBars { bar.removeAnimation(forKey: "listeningBar") }
                stateMotionActive = false
            }
            if reduceMotion { stopCueMotion() }
            if reduceMotion { finishVisibilityTransition() }
            return
        }
        guard !stateMotionActive else { return }
        stateMotionActive = true
        if !compact {
            let wag = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            wag.values = CameraCompanionPuppyStyle.tailWagValues.map {
                NSNumber(value: Double($0 * CameraCompanionPuppyStyle.tailWag))
            }
            wag.keyTimes = CameraCompanionPuppyStyle.listeningTimes
            wag.duration = CameraCompanionPuppyStyle.listeningDuration
            wag.repeatCount = .infinity
            wag.isAdditive = true
            wag.calculationMode = .cubic
            wag.beginTime = tailLayer.convertTime(CACurrentMediaTime(), from: nil) + settlingDuration
            tailLayer.add(wag, forKey: "listeningTail")
        }
        for index in signalBars.indices {
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale.y")
            pulse.values = CameraCompanionPuppyStyle.listeningBarValues[index]
            pulse.keyTimes = CameraCompanionPuppyStyle.listeningTimes
            pulse.duration = CameraCompanionPuppyStyle.listeningDuration
            pulse.repeatCount = .infinity
            pulse.timingFunctions = segmentTimingFunctions(count: CameraCompanionPuppyStyle.listeningTimes.count)
            signalBars[index].add(pulse, forKey: "listeningBar")
        }
    }

    /// Adapts the complete puppy when system menu chrome clamps the view's size.
    override func layout() {
        super.layout()
        guard renderedSize != bounds.size else { return }
        stopCueMotion()
        layoutPuppy()
        refreshColors()
        updateStateMotion(reduceMotion: reduceMotion)
    }

    /// Refreshes outlines for the current menu appearance without replaying motion.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    /// Assigns the original vector paths once and preserves their SVG stroke styles.
    private func configurePaths() {
        let assignments: [(CAShapeLayer, CGPath)] = [
            (tail, CameraCompanionPuppyPaths.tail), (tailTip, CameraCompanionPuppyPaths.tailTip),
            (body, CameraCompanionPuppyPaths.body), (saddle, CameraCompanionPuppyPaths.saddle),
            (chest, CameraCompanionPuppyPaths.chest),
            (leftEar, CameraCompanionPuppyPaths.leftEar), (rightEar, CameraCompanionPuppyPaths.rightEar),
            (leftInnerEar, CameraCompanionPuppyPaths.leftInnerEar), (rightInnerEar, CameraCompanionPuppyPaths.rightInnerEar),
            (head, CameraCompanionPuppyPaths.head), (tuft, CameraCompanionPuppyPaths.tuft),
            (brows, CameraCompanionPuppyPaths.brows), (closedEyes, CameraCompanionPuppyPaths.closedEyes),
            (muzzle, CameraCompanionPuppyPaths.muzzle), (nose, CameraCompanionPuppyPaths.nose),
            (mouth, CameraCompanionPuppyPaths.mouth), (paws, CameraCompanionPuppyPaths.paws),
        ]
        for (shape, path) in assignments {
            shape.path = path
            shape.lineJoin = .round
            shape.lineCap = .round
        }
        let tailContour = CGMutablePath()
        tailContour.addPath(CameraCompanionPuppyPaths.tail)
        tailContour.addPath(CameraCompanionPuppyPaths.tailTip)
        tailOutline.path = tailContour
        tailOutline.lineCap = .round
        tailOutline.lineJoin = .round
        attention.lineCap = .round
    }

    /// Fits the complete puppy, reserving a simplified head only for compact bounds.
    private func layoutPuppy() {
        renderedSize = bounds.size
        let canvas = CameraCompanionPuppyStyle.preferredSize
        let simplified = compact
        let listening = presentation == .listening
        let showsSignal = listening || presentation.visualCue == .attention
        let anchor: NSPoint
        let position: NSPoint
        if simplified {
            let headBounds = CameraCompanionPuppyStyle.compactHeadBounds
            let reserved = CameraCompanionPuppyStyle.compactSignalSpace
            drawingUnit = max(0, min(
                (bounds.width - CameraCompanionPuppyStyle.compactInset * 2) / headBounds.width,
                (bounds.height - reserved - CameraCompanionPuppyStyle.compactInset * 2) / headBounds.height
            ))
            anchor = NSPoint(x: headBounds.midX, y: canvas.height - headBounds.midY)
            position = NSPoint(x: bounds.midX, y: reserved + (bounds.height - reserved) / 2)
        } else {
            drawingUnit = max(0, min(
                1, (bounds.width - CameraCompanionPuppyStyle.motionInset * 2) / canvas.width,
                (bounds.height - CameraCompanionPuppyStyle.motionInset * 2) / canvas.height
            ))
            anchor = NSPoint(x: canvas.width / 2, y: canvas.height / 2)
            position = NSPoint(x: bounds.midX, y: bounds.midY)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        puppyLayer.transform = CATransform3DIdentity
        puppyLayer.bounds = NSRect(origin: .zero, size: canvas)
        puppyLayer.anchorPoint = NSPoint(x: anchor.x / canvas.width, y: anchor.y / canvas.height)
        puppyLayer.position = position
        puppyLayer.setAffineTransform(CGAffineTransform(scaleX: drawingUnit, y: drawingUnit))
        puppyLayer.isHidden = presentation == .hidden
        for shape in [body, saddle, chest, tailOutline, tail, tailTip, leftEar, rightEar, leftInnerEar, rightInnerEar,
                      head, tuft, brows, closedEyes, muzzle, nose, mouth, paws] {
            shape.frame = NSRect(origin: .zero, size: canvas)
        }
        setPivot(tailLayer, point: CameraCompanionPuppyStyle.tailPivot)
        setPivot(headLayer, point: CameraCompanionPuppyStyle.headPivot)
        setPivot(leftEarLayer, point: CameraCompanionPuppyStyle.leftEarPivot)
        setPivot(rightEarLayer, point: CameraCompanionPuppyStyle.rightEarPivot)
        for shape in [body, saddle, chest, paws] { shape.isHidden = simplified }
        tailLayer.isHidden = simplified
        tuft.isHidden = simplified
        brows.isHidden = simplified
        layoutExpression(simplified: simplified)
        let signalSize = CameraCompanionPuppyStyle.signalSize
        if simplified {
            signalLayer.frame = NSRect(
                x: (bounds.width - signalSize.width) / 2, y: CameraCompanionPuppyStyle.compactSignalBottom,
                width: signalSize.width, height: signalSize.height
            )
        } else {
            let origin = CameraCompanionPuppyStyle.fullSignalOrigin
            signalLayer.frame = NSRect(
                x: position.x + (origin.x - anchor.x) * drawingUnit,
                y: position.y + (origin.y - anchor.y) * drawingUnit,
                width: signalSize.width * drawingUnit, height: signalSize.height * drawingUnit
            )
        }
        signalLayer.isHidden = presentation == .hidden
        signalLayer.opacity = showsSignal ? 1 : 0
        let signalUnit = signalLayer.bounds.width / signalSize.width
        for index in signalBars.indices {
            let rect = CameraCompanionPuppyStyle.signalBars[index]
            signalBars[index].frame = NSRect(x: rect.minX * signalUnit, y: rect.minY * signalUnit,
                                           width: rect.width * signalUnit, height: rect.height * signalUnit)
            signalBars[index].cornerRadius = signalBars[index].bounds.width / 2
            signalBars[index].isHidden = !listening
        }
        attention.frame = signalLayer.bounds
        let exclamation = CGMutablePath()
        let start = CameraCompanionPuppyStyle.attentionStart
        let end = CameraCompanionPuppyStyle.attentionEnd
        exclamation.move(to: NSPoint(x: start.x * signalUnit, y: start.y * signalUnit))
        exclamation.addLine(to: NSPoint(x: end.x * signalUnit, y: end.y * signalUnit))
        let dot = CameraCompanionPuppyStyle.attentionDot
        exclamation.addEllipse(in: NSRect(x: dot.minX * signalUnit, y: dot.minY * signalUnit,
                                         width: dot.width * signalUnit, height: dot.height * signalUnit))
        attention.path = exclamation
        attention.isHidden = presentation.visualCue != .attention
        CATransaction.commit()
    }

    /// Keeps attention visible after its acknowledgment, including at compact sizes.
    ///
    /// Args:
    ///   simplified: Whether only the quiet head is permitted in the menu strip.
    private func layoutExpression(simplified: Bool) {
        let attentive = presentation == .ready || presentation == .preparing || presentation == .listening
        let waiting = presentation == .waiting
        let relaxed = !attentive && presentation != .thinking
        let sleeping = presentation == .minimal || presentation == .hidden
        eyeOpening = sleeping ? CameraCompanionPuppyStyle.closedEyeOpening
            : attentive ? CameraCompanionPuppyStyle.attentiveEyeOpening
            : waiting ? CameraCompanionPuppyStyle.waitingEyeOpening
            : relaxed ? CameraCompanionPuppyStyle.relaxedEyeOpening : 1
        for index in eyeLayers.indices {
            let size = CameraCompanionPuppyStyle.eyeSize
            eyeLayers[index].transform = CATransform3DIdentity
            eyeLayers[index].bounds = NSRect(origin: .zero, size: size)
            eyeLayers[index].position = CameraCompanionPuppyStyle.eyeCenters[index]
            eyeLayers[index].setAffineTransform(CGAffineTransform(
                scaleX: CameraCompanionPuppyStyle.eyeWidthScales[index], y: eyeOpening
            ))
            eyeLayers[index].opacity = sleeping ? 0 : 1
            eyeWhites[index].frame = eyeLayers[index].bounds
            eyeWhites[index].path = CGPath(ellipseIn: eyeWhites[index].bounds, transform: nil)
            pupils[index].transform = CATransform3DIdentity
            pupils[index].frame = eyeLayers[index].bounds
            pupils[index].path = CGPath(ellipseIn: CameraCompanionPuppyStyle.pupilRect, transform: nil)
            let gaze = presentation == .thinking ? CameraCompanionPuppyStyle.thinkingPupilOffset
                : attentive ? CameraCompanionPuppyStyle.attentivePupilOffset : .zero
            pupils[index].setAffineTransform(CGAffineTransform(translationX: gaze.x, y: gaze.y))
        }
        closedEyes.opacity = sleeping ? 1 : 0
        var pose = CGAffineTransform.identity
        if waiting {
            let offset = simplified ? CameraCompanionPuppyStyle.compactWaitingHeadOffset
                : CameraCompanionPuppyStyle.waitingHeadOffset
            pose = pose.translatedBy(x: offset.x, y: offset.y)
                .rotated(by: CameraCompanionPuppyStyle.waitingHeadTilt)
        } else if relaxed {
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.restingHeadOffset)
        } else if attentive && presentation != .listening {
            let offset = CameraCompanionPuppyStyle.attentiveHeadOffset
            pose = pose.translatedBy(x: offset.x, y: offset.y)
        }
        if presentation == .listening {
            let offset = CameraCompanionPuppyStyle.listeningHeadOffset
            pose = pose.translatedBy(x: offset.x, y: offset.y)
        }
        if presentation == .thinking { pose = pose.rotated(by: CameraCompanionPuppyStyle.thinkingHeadTilt) }
        headLayer.setAffineTransform(pose)
        let leftTilt = relaxed ? CameraCompanionPuppyStyle.relaxedLeftEarTilt
            : presentation == .listening ? CameraCompanionPuppyStyle.listeningEarTilt : 0
        let rightTilt = relaxed ? CameraCompanionPuppyStyle.relaxedRightEarTilt
            : presentation == .listening ? CameraCompanionPuppyStyle.listeningEarTilt : 0
        leftEarLayer.setAffineTransform(CGAffineTransform(rotationAngle: leftTilt))
        rightEarLayer.setAffineTransform(CGAffineTransform(rotationAngle: rightTilt))
    }

    /// Places an articulated group around a stable design-space pivot.
    ///
    /// Args:
    ///   group: Layer whose children already use the complete design canvas.
    ///   point: Rotation pivot in AppKit design coordinates.
    private func setPivot(_ group: CALayer, point: NSPoint) {
        let canvas = CameraCompanionPuppyStyle.preferredSize
        group.transform = CATransform3DIdentity
        group.bounds = NSRect(origin: .zero, size: canvas)
        group.anchorPoint = NSPoint(x: point.x / canvas.width, y: point.y / canvas.height)
        group.position = point
    }

    /// Keeps the puppy black, with white fur confined to its chest and paws.
    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let outline = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? CameraCompanionPuppyStyle.darkOutline : CameraCompanionPuppyStyle.lightOutline
            layer?.contentsScale = scale
            for mark in allDrawingLayers { mark.contentsScale = scale }
            for shape in [body, head, tail] { shape.fillColor = CameraCompanionPuppyStyle.furColor.cgColor }
            for shape in [saddle, leftEar, rightEar, tuft, nose] { shape.fillColor = CameraCompanionPuppyStyle.darkFurColor.cgColor }
            for shape in [chest, paws] { shape.fillColor = CameraCompanionPuppyStyle.whiteFurColor.cgColor }
            muzzle.fillColor = CameraCompanionPuppyStyle.muzzleColor.cgColor
            for shape in [leftInnerEar, rightInnerEar] { shape.fillColor = CameraCompanionPuppyStyle.innerEarColor.cgColor }
            for shape in [body, leftEar, rightEar, paws] {
                shape.strokeColor = outline.cgColor
                shape.lineWidth = CameraCompanionPuppyStyle.bodyLineWidth
            }
            head.strokeColor = outline.cgColor
            head.lineWidth = CameraCompanionPuppyStyle.headLineWidth
            tail.fillColor = nil; tail.strokeColor = CameraCompanionPuppyStyle.furColor.cgColor
            tailTip.fillColor = nil; tailTip.strokeColor = CameraCompanionPuppyStyle.darkFurColor.cgColor
            tailOutline.fillColor = nil; tailOutline.strokeColor = outline.cgColor
            tailOutline.lineWidth = CameraCompanionPuppyStyle.tailOutlineWidth
            tail.lineWidth = CameraCompanionPuppyStyle.tailLineWidth
            tailTip.lineWidth = CameraCompanionPuppyStyle.tailLineWidth
            brows.fillColor = nil; brows.strokeColor = CameraCompanionPuppyStyle.innerEarColor.cgColor
            brows.lineWidth = CameraCompanionPuppyStyle.browLineWidth
            closedEyes.fillColor = nil; closedEyes.strokeColor = CameraCompanionPuppyStyle.eyeColor.cgColor
            closedEyes.lineWidth = CameraCompanionPuppyStyle.mouthLineWidth
            mouth.fillColor = nil; mouth.strokeColor = CameraCompanionPuppyStyle.darkFurColor.cgColor
            mouth.lineWidth = CameraCompanionPuppyStyle.mouthLineWidth
            for white in eyeWhites { white.fillColor = CameraCompanionPuppyStyle.eyeColor.cgColor }
            for pupil in pupils { pupil.fillColor = CameraCompanionPuppyStyle.darkFurColor.cgColor }
            for bar in signalBars {
                bar.backgroundColor = CameraCompanionPuppyStyle.eyeColor.cgColor
                bar.borderColor = CameraCompanionPuppyStyle.darkFurColor.cgColor
                bar.borderWidth = CameraCompanionPuppyStyle.signalOutlineWidth
            }
            attention.fillColor = CameraCompanionPuppyStyle.eyeColor.cgColor
            attention.strokeColor = CameraCompanionPuppyStyle.eyeColor.cgColor
            attention.lineWidth = CameraCompanionPuppyStyle.attentionLineWidth
            CATransaction.commit()
        }
    }

    /// Lists vector layers for consistent high-DPI rendering without raster assets.
    private var allDrawingLayers: [CALayer] {
        [puppyLayer, tailLayer, headLayer, leftEarLayer, rightEarLayer, body, saddle, chest, tailOutline, tail, tailTip,
         leftEar, rightEar, leftInnerEar, rightInnerEar, head, tuft, brows, closedEyes, muzzle, nose, mouth,
         paws, signalLayer, attention] + eyeLayers + eyeWhites + pupils + signalBars
    }

    /// Lists articulated layers whose visible transforms must survive interruption.
    private var poseLayers: [CALayer] {
        [puppyLayer, tailLayer, headLayer, leftEarLayer, rightEarLayer] + eyeLayers + pupils
    }

    /// Chooses a quick response when listening and a slower return to a resting pose.
    private var poseTransitionDuration: TimeInterval {
        switch presentation {
        case .listening: return CameraCompanionPuppyStyle.listeningTransitionDuration
        case .minimal, .standby, .paused, .waiting:
            return CameraCompanionPuppyStyle.restingTransitionDuration
        default: return CameraCompanionPuppyStyle.poseTransitionDuration
        }
    }

    /// Samples every moving part before removing its animations.
    ///
    /// Returns:
    ///   Transforms and opacity values currently displayed by the compositor.
    private func visiblePose() -> VisiblePose {
        VisiblePose(
            transforms: poseLayers.map { ($0, $0.presentation()?.transform ?? $0.transform) },
            opacities: (eyeLayers + [closedEyes, signalLayer]).map {
                ($0, $0.presentation()?.opacity ?? $0.opacity)
            }
        )
    }

    /// Applies an independent smooth acceleration and deceleration to each segment.
    ///
    /// Args:
    ///   count: Number of key times in a finite gesture or repeating signal.
    /// Returns:
    ///   One easing function per interval between consecutive keys.
    private func segmentTimingFunctions(count: Int) -> [CAMediaTimingFunction] {
        Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: max(0, count - 1))
    }

    /// Connects the complete face and tail to their next pose without snapping back.
    ///
    /// Args:
    ///   previous: Displayed values sampled before replacing the model pose.
    ///   acknowledge: Whether the head should settle through one small ready nod.
    private func animatePoseTransition(from previous: VisiblePose, acknowledge: Bool) {
        for item in previous.transforms {
            if item.layer === headLayer, acknowledge {
                let target = headLayer.transform
                let nod = CAKeyframeAnimation(keyPath: "transform")
                nod.values = [
                    item.value,
                    CATransform3DTranslate(target, 0, CameraCompanionPuppyStyle.nodDistance, 0),
                    CATransform3DTranslate(target, 0, CameraCompanionPuppyStyle.nodSettleDistance, 0),
                    target,
                ].map { NSValue(caTransform3D: $0) }
                nod.keyTimes = CameraCompanionPuppyStyle.nodTimes
                nod.duration = CameraCompanionPuppyStyle.nodDuration
                nod.timingFunctions = segmentTimingFunctions(count: CameraCompanionPuppyStyle.nodTimes.count)
                headLayer.add(nod, forKey: "poseResponse")
                continue
            }
            guard !CATransform3DEqualToTransform(item.value, item.layer.transform) else { continue }
            let response = CABasicAnimation(keyPath: "transform")
            response.fromValue = NSValue(caTransform3D: item.value)
            response.toValue = NSValue(caTransform3D: item.layer.transform)
            if eyeLayers.contains(where: { $0 === item.layer }) || pupils.contains(where: { $0 === item.layer }) {
                response.duration = CameraCompanionPuppyStyle.eyeTransitionDuration
            } else if item.layer === leftEarLayer || item.layer === rightEarLayer {
                response.duration = CameraCompanionPuppyStyle.earTransitionDuration
            } else {
                response.duration = poseTransitionDuration
            }
            response.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            item.layer.add(response, forKey: "poseResponse")
        }
        for item in previous.opacities {
            // Recording has ended as soon as its owner says so. Never keep an old
            // waveform visible merely to finish a decorative exit animation.
            if item.layer === signalLayer, signalLayer.opacity == 0 { continue }
            guard item.value != item.layer.opacity else { continue }
            let response = CABasicAnimation(keyPath: "opacity")
            response.fromValue = item.value
            response.toValue = item.layer.opacity
            response.duration = item.layer === signalLayer
                ? CameraCompanionPuppyStyle.signalTransitionDuration : CameraCompanionPuppyStyle.eyeTransitionDuration
            response.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            item.layer.add(response, forKey: "poseOpacity")
        }
    }
}
