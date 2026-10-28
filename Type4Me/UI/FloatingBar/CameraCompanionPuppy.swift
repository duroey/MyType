import AppKit
import QuartzCore

/// Rendering tokens for the single original black-and-tan camera companion.
enum CameraCompanionPuppyStyle {
    static let preferredSize = NSSize(width: 36, height: 28)
    static let compactSize = NSSize(width: 14, height: 18)
    static let appearDuration: TimeInterval = 0.16
    static let disappearDuration: TimeInterval = 0.16
    static let idleInterval: ClosedRange<TimeInterval> = 6...10
    static let minimumBackingScale: CGFloat = 1
    static let motionInset: CGFloat = 0.9
    static let compactInset: CGFloat = 0.6
    static let compactHeadBounds = NSRect(x: 4, y: 0, width: 28, height: 24)
    static let compactSignalSpace: CGFloat = 5.2
    static let headPivot = NSPoint(x: 18, y: 8)
    static let leftEarPivot = NSPoint(x: 10, y: 19)
    static let rightEarPivot = NSPoint(x: 26, y: 19)
    static let tailPivot = NSPoint(x: 8, y: 5)
    static let bodyLineWidth: CGFloat = 0.8
    static let headLineWidth: CGFloat = 0.85
    static let tailLineWidth: CGFloat = 3
    static let browLineWidth: CGFloat = 1.3
    static let mouthLineWidth: CGFloat = 0.75
    static let furColor = NSColor(srgbRed: 0.176, green: 0.176, blue: 0.196, alpha: 1)
    static let darkFurColor = NSColor(srgbRed: 0.137, green: 0.137, blue: 0.161, alpha: 1)
    static let tanColor = NSColor(srgbRed: 0.706, green: 0.580, blue: 0.439, alpha: 1)
    static let innerEarColor = NSColor(srgbRed: 0.502, green: 0.396, blue: 0.302, alpha: 1)
    static let eyeColor = NSColor(srgbRed: 0.953, green: 0.929, blue: 0.882, alpha: 1)
    static let lightOutline = NSColor(srgbRed: 0.420, green: 0.408, blue: 0.435, alpha: 1)
    static let darkOutline = NSColor(srgbRed: 0.570, green: 0.553, blue: 0.580, alpha: 1)
    static let eyeSize = NSSize(width: 3.8, height: 5)
    static let eyeCenters = [NSPoint(x: 13.2, y: 15.5), NSPoint(x: 23.3, y: 15.5)]
    static let pupilRect = NSRect(x: 1.6, y: 1.1, width: 1.4, height: 2.6)
    static let relaxedEyeOpening: CGFloat = 0.56
    static let restingHeadOffset: CGFloat = -1
    static let listeningHeadOffset = NSPoint(x: 1.1, y: 0.55)
    static let listeningEarTilt: CGFloat = -0.035
    static let thinkingHeadTilt: CGFloat = 0.08
    static let thinkingPupilOffset = NSPoint(x: 0.15, y: 0.55)
    static let signalSize = NSSize(width: 7, height: 4)
    static let fullSignalOrigin = NSPoint(x: 15.5, y: 1.6)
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
    static let listeningDuration: TimeInterval = 0.9
    static let listeningBarValues: [[NSNumber]] = [
        [1, 0.5, 0.8, 0.6, 1], [1, 0.75, 0.45, 0.85, 1], [1, 0.55, 0.95, 0.5, 1],
    ]
    static let listeningTimes: [NSNumber] = [0, 0.25, 0.5, 0.75, 1]
    static let tailWag: CGFloat = 0.14
    static let tailWagValues: [CGFloat] = [0, 1, 0, -1, 0]
    static let blinkDuration: TimeInterval = 0.34
    static let blinkValues: [CGFloat] = [1, 1, 0.10, 0.10, 1, 1]
    static let blinkTimes: [NSNumber] = [0, 0.18, 0.30, 0.42, 0.64, 1]
    static let glanceCadence: UInt = 3
    static let glanceBeat: UInt = 1
    static let glanceDuration: TimeInterval = 0.78
    static let glanceDistance: CGFloat = 0.65
    static let glanceValues: [CGFloat] = [0, 1, 1, 0]
    static let glanceTimes: [NSNumber] = [0, 0.30, 0.70, 1]
    static let idleEarTilt: CGFloat = 0.035
    static let nodDuration: TimeInterval = 0.44
    static let nodDistance: CGFloat = 0.9
    static let nodValues: [CGFloat] = [0, 1, 0, -0.25, 0]
    static let nodTimes: [NSNumber] = [0, 0.28, 0.55, 0.76, 1]
    static let poseTransitionDuration: TimeInterval = 0.32
}

/// Native vector paths transcribed from the approved 36-by-28 original SVG.
private enum CameraCompanionPuppyPaths {
    static let tail = make { p in
        p.move(to: .init(x: 8, y: 23))
        p.addCurve(to: .init(x: 3, y: 15), control1: .init(x: 2, y: 25), control2: .init(x: 0, y: 19))
    }
    static let tailTip = make { p in
        p.move(to: .init(x: 3, y: 15))
        p.addQuadCurve(to: .init(x: 2, y: 18), control: .init(x: 1, y: 17))
    }
    static let body = make { p in
        p.move(to: .init(x: 10, y: 17))
        p.addQuadCurve(to: .init(x: 8, y: 24), control: .init(x: 7, y: 19))
        p.addQuadCurve(to: .init(x: 29, y: 25), control: .init(x: 15, y: 28))
        p.addQuadCurve(to: .init(x: 28, y: 17), control: .init(x: 32, y: 21))
        p.closeSubpath()
    }
    static let saddle = make { p in
        p.move(to: .init(x: 11, y: 17))
        p.addQuadCurve(to: .init(x: 29, y: 18), control: .init(x: 20, y: 14))
        p.addLine(to: .init(x: 29, y: 22))
        p.addQuadCurve(to: .init(x: 11, y: 21), control: .init(x: 21, y: 20))
        p.closeSubpath()
    }
    static let leftEar = make { p in
        p.move(to: .init(x: 8, y: 11)); p.addLine(to: .init(x: 6, y: 2))
        p.addQuadCurve(to: .init(x: 8, y: 1), control: .init(x: 6, y: 0))
        p.addLine(to: .init(x: 15, y: 8))
    }
    static let rightEar = make { p in
        p.move(to: .init(x: 23, y: 8)); p.addLine(to: .init(x: 29, y: 1))
        p.addQuadCurve(to: .init(x: 30, y: 3), control: .init(x: 31, y: 0))
        p.addLine(to: .init(x: 29, y: 12))
    }
    static let leftInnerEar = make { p in
        p.move(to: .init(x: 8, y: 4)); p.addLine(to: .init(x: 9.5, y: 9)); p.addLine(to: .init(x: 12, y: 8))
        p.closeSubpath()
    }
    static let rightInnerEar = make { p in
        p.move(to: .init(x: 28, y: 4)); p.addLine(to: .init(x: 24.5, y: 8)); p.addLine(to: .init(x: 27.5, y: 9))
        p.closeSubpath()
    }
    static let head = make { p in
        p.move(to: .init(x: 8, y: 10))
        p.addQuadCurve(to: .init(x: 18, y: 7), control: .init(x: 11, y: 6))
        p.addQuadCurve(to: .init(x: 29, y: 10), control: .init(x: 26, y: 6))
        p.addQuadCurve(to: .init(x: 30, y: 16), control: .init(x: 31, y: 12))
        p.addLine(to: .init(x: 32, y: 17)); p.addLine(to: .init(x: 29, y: 18)); p.addLine(to: .init(x: 30, y: 20))
        p.addQuadCurve(to: .init(x: 18, y: 22), control: .init(x: 25, y: 24))
        p.addQuadCurve(to: .init(x: 6, y: 20), control: .init(x: 11, y: 24))
        p.addLine(to: .init(x: 7, y: 18)); p.addLine(to: .init(x: 4, y: 17)); p.addLine(to: .init(x: 6, y: 16))
        p.addQuadCurve(to: .init(x: 8, y: 10), control: .init(x: 5, y: 13))
        p.closeSubpath()
    }
    static let tuft = make { p in
        p.move(to: .init(x: 13, y: 7)); p.addQuadCurve(to: .init(x: 23, y: 7), control: .init(x: 18, y: 5))
        p.addLine(to: .init(x: 21, y: 8.5)); p.addLine(to: .init(x: 18, y: 7.8)); p.addLine(to: .init(x: 15, y: 8.5))
        p.closeSubpath()
    }
    static let brows = make { p in
        p.move(to: .init(x: 11.5, y: 9.2)); p.addQuadCurve(to: .init(x: 14.5, y: 9.2), control: .init(x: 13, y: 8.2))
        p.move(to: .init(x: 21.8, y: 9.2)); p.addQuadCurve(to: .init(x: 24.8, y: 9.2), control: .init(x: 23.3, y: 8.2))
    }
    static let closedEyes = make { p in
        p.move(to: .init(x: 11.4, y: 12.4)); p.addQuadCurve(to: .init(x: 15, y: 12.4), control: .init(x: 13.2, y: 14))
        p.move(to: .init(x: 21.5, y: 12.4)); p.addQuadCurve(to: .init(x: 25.1, y: 12.4), control: .init(x: 23.3, y: 14))
    }
    static let muzzle = make { p in
        p.move(to: .init(x: 14, y: 16)); p.addQuadCurve(to: .init(x: 23, y: 16), control: .init(x: 18.5, y: 14))
        p.addQuadCurve(to: .init(x: 22, y: 20.6), control: .init(x: 26, y: 20))
        p.addQuadCurve(to: .init(x: 14.8, y: 20.6), control: .init(x: 18.5, y: 22))
        p.addQuadCurve(to: .init(x: 14, y: 16), control: .init(x: 11, y: 20))
        p.closeSubpath()
    }
    static let nose = make { p in
        p.move(to: .init(x: 16, y: 16.8)); p.addQuadCurve(to: .init(x: 21, y: 16.8), control: .init(x: 18.5, y: 15.7))
        p.addQuadCurve(to: .init(x: 18.5, y: 19), control: .init(x: 20.8, y: 19))
        p.addQuadCurve(to: .init(x: 16, y: 16.8), control: .init(x: 16.2, y: 19))
        p.closeSubpath()
    }
    static let mouth = make { p in
        p.move(to: .init(x: 18.5, y: 19)); p.addLine(to: .init(x: 18.5, y: 19.6))
        p.addQuadCurve(to: .init(x: 14.8, y: 19.5), control: .init(x: 16.7, y: 21.2))
        p.move(to: .init(x: 18.5, y: 19.6))
        p.addQuadCurve(to: .init(x: 22.2, y: 19.5), control: .init(x: 20.3, y: 21.2))
    }
    static let paws = make { p in
        p.addEllipse(in: .init(x: 8.1, y: 23.1, width: 6.8, height: 4))
        p.addEllipse(in: .init(x: 24, y: 23.1, width: 6.8, height: 4))
    }

    /// Converts the SVG's downward Y axis once while preserving its original path.
    ///
    /// Args:
    ///   build: Commands expressed in the approved SVG's design coordinates.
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

/// Passive native vector feedback; this view never opens audio or camera devices.
@MainActor
final class CameraCompanionPuppyView: NSView {
    private let puppyLayer = CALayer()
    private let tailLayer = CALayer()
    private let headLayer = CALayer()
    private let leftEarLayer = CALayer()
    private let rightEarLayer = CALayer()
    private let body = CAShapeLayer()
    private let saddle = CAShapeLayer()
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

    /// Builds the approved puppy from native vector shapes with no image resources.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        layer?.masksToBounds = true
        layer?.addSublayer(puppyLayer)
        puppyLayer.addSublayer(tailLayer)
        tailLayer.addSublayer(tail); tailLayer.addSublayer(tailTip)
        puppyLayer.addSublayer(body); puppyLayer.addSublayer(saddle)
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
        setAccessibilityRole(.image)
    }

    /// Rejects archive-based construction because all paths are configured in code.
    required init?(coder: NSCoder) { return nil }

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
        let previousHeadPose = headLayer.presentation()?.transform ?? headLayer.transform
        let changed = self.presentation != presentation || self.compact != compact || self.scale != newScale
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
        if semanticChanged, isVisible, !compact, !reduceMotion, !acknowledge,
           presentation != .minimal, presentation != .hidden {
            animatePoseTransition(from: previousHeadPose)
        }
        if acknowledge, presentation == .ready, !compact, !reduceMotion { acknowledgeReady() }
        updateStateMotion(reduceMotion: reduceMotion)
    }

    /// Removes every character and state animation while preserving static poses.
    func stopCueMotion() {
        for mark in [puppyLayer, tailLayer, headLayer, leftEarLayer, rightEarLayer] + eyeLayers + pupils + signalBars {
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
        isVisible = visible
        if !visible { stopCueMotion() }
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

    /// Adds one sparse blink and, occasionally, a finite glance toward the camera.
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
            eye.add(blink, forKey: "idleBlink")
        }
        guard presentation == .waiting || presentation == .ready,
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
    func updateStateMotion(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard isVisible, presentation == .listening, !reduceMotion else {
            if stateMotionActive || reduceMotion || presentation == .minimal { stopCueMotion() }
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
            wag.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            tailLayer.add(wag, forKey: "listeningTail")
        }
        for index in signalBars.indices {
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale.y")
            pulse.values = CameraCompanionPuppyStyle.listeningBarValues[index]
            pulse.keyTimes = CameraCompanionPuppyStyle.listeningTimes
            pulse.duration = CameraCompanionPuppyStyle.listeningDuration
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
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

    /// Assigns the approved vector paths once and preserves their SVG stroke styles.
    private func configurePaths() {
        let assignments: [(CAShapeLayer, CGPath)] = [
            (tail, CameraCompanionPuppyPaths.tail), (tailTip, CameraCompanionPuppyPaths.tailTip),
            (body, CameraCompanionPuppyPaths.body), (saddle, CameraCompanionPuppyPaths.saddle),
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
        attention.lineCap = .round
    }

    /// Fits the original drawing with motion clearance or a simplified sleeping head.
    private func layoutPuppy() {
        renderedSize = bounds.size
        let canvas = CameraCompanionPuppyStyle.preferredSize
        let simplified = compact || presentation == .minimal
        let listening = presentation == .listening
        let showsSignal = listening || presentation.visualCue == .attention
        let anchor: NSPoint
        let position: NSPoint
        if simplified {
            let headBounds = CameraCompanionPuppyStyle.compactHeadBounds
            let reserved = showsSignal ? CameraCompanionPuppyStyle.compactSignalSpace : 0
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
        for shape in [body, saddle, tail, tailTip, leftEar, rightEar, leftInnerEar, rightInnerEar,
                      head, tuft, brows, closedEyes, muzzle, nose, mouth, paws] {
            shape.frame = NSRect(origin: .zero, size: canvas)
        }
        setPivot(tailLayer, point: CameraCompanionPuppyStyle.tailPivot)
        setPivot(headLayer, point: CameraCompanionPuppyStyle.headPivot)
        setPivot(leftEarLayer, point: CameraCompanionPuppyStyle.leftEarPivot)
        setPivot(rightEarLayer, point: CameraCompanionPuppyStyle.rightEarPivot)
        body.isHidden = simplified; saddle.isHidden = simplified; paws.isHidden = simplified; tailLayer.isHidden = simplified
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
        signalLayer.isHidden = !showsSignal || presentation == .hidden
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

    /// Preserves the dog's muzzle and nose through rest, capture, and thinking poses.
    ///
    /// Args:
    ///   simplified: Whether only the quiet head is permitted in the menu strip.
    private func layoutExpression(simplified: Bool) {
        let resting = presentation == .standby || presentation == .paused
        let sleeping = simplified && presentation != .listening
        eyeOpening = resting ? CameraCompanionPuppyStyle.relaxedEyeOpening : 1
        for index in eyeLayers.indices {
            let size = CameraCompanionPuppyStyle.eyeSize
            eyeLayers[index].transform = CATransform3DIdentity
            eyeLayers[index].bounds = NSRect(origin: .zero, size: size)
            eyeLayers[index].position = CameraCompanionPuppyStyle.eyeCenters[index]
            eyeLayers[index].setAffineTransform(CGAffineTransform(scaleX: 1, y: eyeOpening))
            eyeLayers[index].isHidden = sleeping
            eyeWhites[index].frame = eyeLayers[index].bounds
            eyeWhites[index].path = CGPath(ellipseIn: eyeWhites[index].bounds, transform: nil)
            pupils[index].transform = CATransform3DIdentity
            pupils[index].frame = eyeLayers[index].bounds
            pupils[index].path = CGPath(ellipseIn: CameraCompanionPuppyStyle.pupilRect, transform: nil)
            let gaze = presentation == .thinking ? CameraCompanionPuppyStyle.thinkingPupilOffset : .zero
            pupils[index].setAffineTransform(CGAffineTransform(translationX: gaze.x, y: gaze.y))
        }
        closedEyes.isHidden = !sleeping
        var pose = CGAffineTransform.identity
        if resting { pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.restingHeadOffset) }
        if presentation == .listening {
            let offset = CameraCompanionPuppyStyle.listeningHeadOffset
            pose = pose.translatedBy(x: offset.x, y: offset.y)
        }
        if presentation == .thinking { pose = pose.rotated(by: CameraCompanionPuppyStyle.thinkingHeadTilt) }
        headLayer.setAffineTransform(pose)
        let earTilt = presentation == .listening ? CameraCompanionPuppyStyle.listeningEarTilt : 0
        leftEarLayer.setAffineTransform(CGAffineTransform(rotationAngle: earTilt))
        rightEarLayer.setAffineTransform(CGAffineTransform(rotationAngle: earTilt))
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

    /// Applies the SVG palette, keeping dark fur dominant and tan accents restrained.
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
            for shape in [muzzle, paws] { shape.fillColor = CameraCompanionPuppyStyle.tanColor.cgColor }
            for shape in [leftInnerEar, rightInnerEar] { shape.fillColor = CameraCompanionPuppyStyle.innerEarColor.cgColor }
            for shape in [body, leftEar, rightEar, paws] {
                shape.strokeColor = outline.cgColor
                shape.lineWidth = CameraCompanionPuppyStyle.bodyLineWidth
            }
            head.strokeColor = outline.cgColor
            head.lineWidth = CameraCompanionPuppyStyle.headLineWidth
            tail.fillColor = nil; tail.strokeColor = CameraCompanionPuppyStyle.furColor.cgColor
            tailTip.fillColor = nil; tailTip.strokeColor = CameraCompanionPuppyStyle.darkFurColor.cgColor
            tail.lineWidth = CameraCompanionPuppyStyle.tailLineWidth
            tailTip.lineWidth = CameraCompanionPuppyStyle.tailLineWidth
            brows.fillColor = nil; brows.strokeColor = CameraCompanionPuppyStyle.tanColor.cgColor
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
        [puppyLayer, tailLayer, headLayer, leftEarLayer, rightEarLayer, body, saddle, tail, tailTip,
         leftEar, rightEar, leftInnerEar, rightInnerEar, head, tuft, brows, closedEyes, muzzle, nose, mouth,
         paws, signalLayer, attention] + eyeLayers + eyeWhites + pupils + signalBars
    }

    /// Plays one small upward nod without changing the default character or palette.
    private func acknowledgeReady() {
        let nod = CAKeyframeAnimation(keyPath: "transform.translation.y")
        nod.values = CameraCompanionPuppyStyle.nodValues.map {
            NSNumber(value: Double($0 * CameraCompanionPuppyStyle.nodDistance))
        }
        nod.keyTimes = CameraCompanionPuppyStyle.nodTimes
        nod.duration = CameraCompanionPuppyStyle.nodDuration
        nod.isAdditive = true
        nod.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        headLayer.add(nod, forKey: "readyNod")
    }

    /// Softens a state response from the pose currently visible on screen.
    ///
    /// Args:
    ///   previous: Presentation-layer pose sampled before replacing the model pose.
    private func animatePoseTransition(from previous: CATransform3D) {
        let response = CABasicAnimation(keyPath: "transform")
        response.fromValue = NSValue(caTransform3D: previous)
        response.toValue = NSValue(caTransform3D: headLayer.transform)
        response.duration = CameraCompanionPuppyStyle.poseTransitionDuration
        response.timingFunction = CAMediaTimingFunction(name: .easeOut)
        headLayer.add(response, forKey: "poseResponse")
    }
}
