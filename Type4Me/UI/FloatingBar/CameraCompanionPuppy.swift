import AppKit
import ImageIO
import QuartzCore

/// Layout, artwork coordinates and animation settings for the approved round-eyed puppy.
enum CameraCompanionPuppyStyle {
    static let preferredSize = NSSize(width: 36, height: 28)
    static let compactSize = NSSize(width: 14, height: 18)
    static let appearDuration: TimeInterval = 0.16
    static let disappearDuration: TimeInterval = 0.16
    static let idleInterval: ClosedRange<TimeInterval> = 6...10
    static let minimumBackingScale: CGFloat = 1
    static let texturePixelSize = 512
    static let motionInset: CGFloat = 1.2
    static let compactInset: CGFloat = 0.6
    static let compactSignalSpace: CGFloat = 5.2
    // Normalized top-down source coordinates preserve the same dog in both layouts.
    static let fullCrop = CGRect(x: 0.15, y: 0, width: 0.74, height: 0.97)
    static let headCrop = CGRect(x: 0.17, y: 0, width: 0.48, height: 0.53)
    static let eyelidRegions = [
        CGRect(x: 0.238, y: 0.268, width: 0.112, height: 0.108),
        CGRect(x: 0.410, y: 0.302, width: 0.112, height: 0.108),
    ]
    static let waitingLidOpacity: Float = 0.62
    static let relaxedLidOpacity: Float = 0.42
    static let restingOffset: CGFloat = -0.35
    static let waitingOffset = CGPoint(x: -0.15, y: -0.45)
    static let waitingTilt: CGFloat = -0.045
    static let attentiveOffset: CGFloat = 0.20
    static let listeningOffset: CGFloat = 0.35
    static let thinkingTilt: CGFloat = 0.035
    static let listeningSway: CGFloat = 0.025
    static let listeningDuration: TimeInterval = 1.12
    static let listeningValues: [CGFloat] = [0, 1, 0, -1, 0]
    static let listeningTimes: [NSNumber] = [0, 0.25, 0.5, 0.75, 1]
    static let listeningBarValues: [[NSNumber]] = [
        [1, 0.5, 0.8, 0.6, 1], [1, 0.75, 0.45, 0.85, 1], [1, 0.55, 0.95, 0.5, 1],
    ]
    static let blinkDuration: TimeInterval = 0.28
    static let blinkTimes: [NSNumber] = [0, 0.28, 0.40, 1]
    static let nodDuration: TimeInterval = 0.46
    static let nodDistance: CGFloat = 0.45
    static let nodSettleDistance: CGFloat = -0.10
    static let nodTimes: [NSNumber] = [0, 0.60, 0.80, 1]
    static let poseTransitionDuration: TimeInterval = 0.30
    static let listeningTransitionDuration: TimeInterval = 0.22
    static let restingTransitionDuration: TimeInterval = 0.36
    static let eyeTransitionDuration: TimeInterval = 0.22
    static let signalTransitionDuration: TimeInterval = 0.14
    static let signalSize = CGSize(width: 7, height: 4)
    static let signalOrigin = CGPoint(x: 4.5, y: 2.0)
    static let compactSignalBottom: CGFloat = 0.8
    static let signalBars = [
        CGRect(x: 0, y: 0.9, width: 1.2, height: 2.2),
        CGRect(x: 2.9, y: 0, width: 1.2, height: 4),
        CGRect(x: 5.8, y: 0.55, width: 1.2, height: 2.9),
    ]
    static let signalOutlineWidth: CGFloat = 0.4
    static let attentionLineWidth: CGFloat = 1.1
    static let attentionStart = CGPoint(x: 3.5, y: 1.9)
    static let attentionEnd = CGPoint(x: 3.5, y: 3.8)
    static let attentionDot = CGRect(x: 3.05, y: 0.2, width: 0.9, height: 0.9)
    static let silhouetteShadowRadius: CGFloat = 0.4
    static let silhouetteShadowOpacity: Float = 0.65
}

/// Decodes each texture once; cached crops bound memory regardless of view refresh rate.
private enum CameraCompanionPuppyArtwork {
    private static let alert = load("puppy-alert")
    private static let resting = load("puppy-resting")
    static let full = cropped(to: CameraCompanionPuppyStyle.fullCrop)
    static let head = cropped(to: CameraCompanionPuppyStyle.headCrop)

    /// Loads bounded-resolution artwork from the app or the SwiftPM source tree.
    /// Args:
    ///   name: PNG resource name without its extension.
    /// Returns:
    ///   An RGBA texture, or nil with a diagnostic when the resource is invalid.
    private static func load(_ name: String) -> CGImage? {
        let sourceDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Companion")
        let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Companion")
            ?? sourceDirectory.appendingPathComponent("\(name).png")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: CameraCompanionPuppyStyle.texturePixelSize,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else {
            DebugFileLogger.log("Companion artwork missing or unreadable: \(name).png")
            return nil
        }
        return image
    }

    /// Applies matching source bounds to both expressions, avoiding scale changes during blinks.
    /// Args:
    ///   rect: Normalized top-down source bounds.
    /// Returns:
    ///   Matching alert and resting textures; only resting eye patches are displayed.
    private static func cropped(to rect: CGRect) -> (alert: CGImage?, resting: CGImage?) {
        /// Crops one decoded texture using the shared normalized bounds.
        /// Args:
        ///   image: Optional decoded artwork.
        /// Returns:
        ///   The requested crop, or nil if decoding failed.
        func crop(_ image: CGImage?) -> CGImage? {
            guard let image else { return nil }
            return image.cropping(to: CGRect(
                x: rect.minX * CGFloat(image.width), y: rect.minY * CGFloat(image.height),
                width: rect.width * CGFloat(image.width), height: rect.height * CGFloat(image.height)
            ).integral)
        }
        return (crop(alert), crop(resting))
    }
}

/// Approved puppy artwork with local eyelids and the existing semantic controls.
@MainActor
final class CameraCompanionPuppyView: NSView {
    var onPrimaryAction: (() -> Void)?
    private let puppyLayer = CALayer()
    private let portrait = CALayer()
    private let eyelids = CALayer()
    private let eyelidMask = CAShapeLayer()
    private let signalLayer = CALayer()
    private let signalBars = [CALayer(), CALayer(), CALayer()]
    private let attention = CAShapeLayer()
    private var presentation: LookToSpeakIndicatorPresentation = .hidden
    private var compact = true
    private var reduceMotion = false
    private var isVisible = false
    private var stateMotionActive = false
    private var scale = CameraCompanionPuppyStyle.minimumBackingScale
    private var renderedSize = CGSize.zero

    /// Captures moving values without making a second whole-puppy image.
    private struct VisiblePose {
        let transform: CATransform3D
        let eyelids: Float
        let signal: Float
    }

    /// Builds one transparent dog and two local eyelid patches.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        layer?.masksToBounds = true
        layer?.addSublayer(puppyLayer)
        puppyLayer.addSublayer(portrait)
        puppyLayer.addSublayer(eyelids)
        eyelids.mask = eyelidMask
        eyelidMask.fillColor = NSColor.white.cgColor
        for image in [portrait, eyelids] {
            image.contentsGravity = .resize
            image.minificationFilter = .trilinear
            image.magnificationFilter = .linear
        }
        layer?.addSublayer(signalLayer)
        for bar in signalBars { signalLayer.addSublayer(bar) }
        signalLayer.addSublayer(attention)
        attention.lineCap = .round
        setAccessibilityRole(.button)
    }

    /// Rejects archive construction because resources and masks are configured in code.
    required init?(coder: NSCoder) { return nil }

    /// Accepts the first click without activating the user's background editor.
    /// Args:
    ///   event: Optional mouse event supplied by AppKit.
    /// Returns:
    ///   True so the nonactivating companion responds immediately.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Forwards one click to the existing owner without opening a capture device.
    /// Args:
    ///   event: Mouse release in window coordinates.
    override func mouseUp(with event: NSEvent) {
        guard event.type == .leftMouseUp, event.clickCount == 1,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPrimaryAction?()
    }

    /// Performs the same primary action through accessibility.
    /// Returns:
    ///   Whether the owner received the action.
    override func accessibilityPerformPress() -> Bool {
        guard let onPrimaryAction else { return false }
        onPrimaryAction()
        return true
    }

    /// Applies semantic state and localized accessibility without replaying unchanged motion.
    /// Args:
    ///   presentation: State supplied by the shared session owner.
    ///   language: Current product language.
    ///   compact: Whether available menu space permits only the puppy's face.
    ///   scale: Physical pixels per display point.
    ///   reduceMotion: Whether accessibility settings disable animation.
    ///   acknowledge: Whether a newly ready state should nod once.
    ///   stopMotion: Whether old finite and repeating animations must stop.
    func configure(
        presentation: LookToSpeakIndicatorPresentation, language: AppLanguage,
        compact: Bool, scale: CGFloat, reduceMotion: Bool, acknowledge: Bool, stopMotion: Bool
    ) {
        let newScale = max(CameraCompanionPuppyStyle.minimumBackingScale, scale)
        let previous = visiblePose()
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
        if changed || layoutChanged { layoutPuppy(); refreshColors() }
        let animate = (changed || stopMotion || layoutChanged) && isVisible && !reduceMotion && presentation != .hidden
        if animate {
            animatePoseTransition(from: previous, acknowledge: acknowledge && presentation == .ready && !compact)
        }
        updateStateMotion(reduceMotion: reduceMotion, settlingDuration: animate ? poseTransitionDuration : 0)
    }

    /// Stops character and signal motion while retaining their final semantic values.
    func stopCueMotion() {
        for mark in [puppyLayer, eyelids, signalLayer] + signalBars { mark.removeAllAnimations() }
        stateMotionActive = false
    }

    /// Settles a pending visibility fade immediately for Off or reduced motion.
    func finishVisibilityTransition() { layer?.removeAnimation(forKey: "visibility") }

    /// Shows or hides the existing character without changing capture state.
    /// Args:
    ///   visible: Requested final visibility.
    ///   animated: Whether a short fade is allowed.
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

    /// Blinks local eye patches while keeping the rest of the dog stationary.
    /// Args:
    ///   beat: Sequence number owned by the controller's cancelable idle task.
    func playIdleGesture(beat: UInt) {
        guard isVisible, presentation.permitsIdleMotion(compact: compact, reduceMotion: reduceMotion) else { return }
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values = [eyelids.opacity, 1, 1, eyelids.opacity]
        blink.keyTimes = CameraCompanionPuppyStyle.blinkTimes
        blink.duration = CameraCompanionPuppyStyle.blinkDuration
        blink.timingFunctions = timingFunctions(count: CameraCompanionPuppyStyle.blinkTimes.count)
        eyelids.add(blink, forKey: "idleBlink")
    }

    /// Runs a gentle sway and waveform only while the actual session is listening.
    /// Args:
    ///   reduceMotion: Current accessibility preference.
    ///   settlingDuration: Delay until the preceding pose transition has settled.
    func updateStateMotion(reduceMotion: Bool, settlingDuration: TimeInterval = 0) {
        self.reduceMotion = reduceMotion
        guard isVisible, presentation == .listening, !reduceMotion else {
            if stateMotionActive {
                puppyLayer.removeAnimation(forKey: "listeningSway")
                for bar in signalBars { bar.removeAnimation(forKey: "listeningBar") }
                stateMotionActive = false
            }
            if reduceMotion { stopCueMotion(); finishVisibilityTransition() }
            return
        }
        guard !stateMotionActive else { return }
        stateMotionActive = true
        if !compact {
            let sway = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            sway.values = CameraCompanionPuppyStyle.listeningValues.map { $0 * CameraCompanionPuppyStyle.listeningSway }
            sway.keyTimes = CameraCompanionPuppyStyle.listeningTimes
            sway.duration = CameraCompanionPuppyStyle.listeningDuration
            sway.repeatCount = .infinity
            sway.isAdditive = true
            sway.calculationMode = .cubic
            sway.beginTime = puppyLayer.convertTime(CACurrentMediaTime(), from: nil) + settlingDuration
            puppyLayer.add(sway, forKey: "listeningSway")
        }
        for index in signalBars.indices {
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale.y")
            pulse.values = CameraCompanionPuppyStyle.listeningBarValues[index]
            pulse.keyTimes = CameraCompanionPuppyStyle.listeningTimes
            pulse.duration = CameraCompanionPuppyStyle.listeningDuration
            pulse.repeatCount = .infinity
            pulse.timingFunctions = timingFunctions(count: CameraCompanionPuppyStyle.listeningTimes.count)
            signalBars[index].add(pulse, forKey: "listeningBar")
        }
    }

    /// Refits cached textures when the system changes the available menu space.
    override func layout() {
        super.layout()
        guard renderedSize != bounds.size else { return }
        stopCueMotion()
        layoutPuppy()
        refreshColors()
        updateStateMotion(reduceMotion: reduceMotion)
    }

    /// Keeps black fur readable on both menu appearances without recoloring the artwork.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    /// Fits the dog or its face proportionally and aligns eyelid patches to the source.
    private func layoutPuppy() {
        renderedSize = bounds.size
        let crop = compact ? CameraCompanionPuppyStyle.headCrop : CameraCompanionPuppyStyle.fullCrop
        let images = compact ? CameraCompanionPuppyArtwork.head : CameraCompanionPuppyArtwork.full
        let inset = compact ? CameraCompanionPuppyStyle.compactInset : CameraCompanionPuppyStyle.motionInset
        let reserved = compact ? CameraCompanionPuppyStyle.compactSignalSpace : 0
        let unit = max(0, min((bounds.width - inset * 2) / crop.width,
                             (bounds.height - reserved - inset * 2) / crop.height))
        let size = CGSize(width: crop.width * unit, height: crop.height * unit)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        puppyLayer.transform = CATransform3DIdentity
        puppyLayer.bounds = CGRect(origin: .zero, size: size)
        puppyLayer.position = CGPoint(x: bounds.midX, y: reserved + (bounds.height - reserved) / 2)
        puppyLayer.isHidden = presentation == .hidden
        portrait.frame = puppyLayer.bounds
        eyelids.frame = puppyLayer.bounds
        portrait.contents = images.alert
        eyelids.contents = images.resting
        eyelidMask.frame = puppyLayer.bounds
        let mask = CGMutablePath()
        for region in CameraCompanionPuppyStyle.eyelidRegions {
            mask.addEllipse(in: CGRect(x: (region.minX - crop.minX) * unit,
                                      y: (crop.maxY - region.maxY) * unit,
                                      width: region.width * unit, height: region.height * unit))
        }
        eyelidMask.path = mask
        var pose = CGAffineTransform.identity
        switch presentation {
        case .minimal, .hidden:
            eyelids.opacity = 1
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.restingOffset)
        case .waiting:
            eyelids.opacity = CameraCompanionPuppyStyle.waitingLidOpacity
            pose = pose.translatedBy(x: CameraCompanionPuppyStyle.waitingOffset.x, y: CameraCompanionPuppyStyle.waitingOffset.y)
                .rotated(by: CameraCompanionPuppyStyle.waitingTilt)
        case .ready, .preparing:
            eyelids.opacity = 0
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.attentiveOffset)
        case .listening:
            eyelids.opacity = 0
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.listeningOffset)
        case .thinking:
            eyelids.opacity = 0
            pose = pose.rotated(by: CameraCompanionPuppyStyle.thinkingTilt)
        default:
            eyelids.opacity = CameraCompanionPuppyStyle.relaxedLidOpacity
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.restingOffset)
        }
        puppyLayer.setAffineTransform(pose)
        layoutSignal()
        CATransaction.commit()
    }

    /// Keeps real recording and actionable notices separate from decorative motion.
    private func layoutSignal() {
        let size = CameraCompanionPuppyStyle.signalSize
        let listening = presentation == .listening
        let origin = compact
            ? CGPoint(x: (bounds.width - size.width) / 2, y: CameraCompanionPuppyStyle.compactSignalBottom)
            : CameraCompanionPuppyStyle.signalOrigin
        signalLayer.frame = CGRect(origin: origin, size: size)
        signalLayer.isHidden = presentation == .hidden
        signalLayer.opacity = listening || presentation.visualCue == .attention ? 1 : 0
        for index in signalBars.indices {
            signalBars[index].frame = CameraCompanionPuppyStyle.signalBars[index]
            signalBars[index].cornerRadius = signalBars[index].bounds.width / 2
            signalBars[index].isHidden = !listening
        }
        attention.frame = signalLayer.bounds
        let path = CGMutablePath()
        path.move(to: CameraCompanionPuppyStyle.attentionStart)
        path.addLine(to: CameraCompanionPuppyStyle.attentionEnd)
        path.addEllipse(in: CameraCompanionPuppyStyle.attentionDot)
        attention.path = path
        attention.isHidden = presentation.visualCue != .attention
    }

    /// Updates high-DPI rendering and contrast aids while retaining the chosen fur colors.
    private func refreshColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.contentsScale = scale
        for mark in [puppyLayer, portrait, eyelids, eyelidMask, signalLayer, attention] + signalBars { mark.contentsScale = scale }
        puppyLayer.shadowColor = (dark ? NSColor.white : NSColor.black).cgColor
        puppyLayer.shadowOpacity = dark ? CameraCompanionPuppyStyle.silhouetteShadowOpacity : 0
        puppyLayer.shadowOffset = .zero
        puppyLayer.shadowRadius = CameraCompanionPuppyStyle.silhouetteShadowRadius
        for bar in signalBars {
            bar.backgroundColor = NSColor.white.cgColor
            bar.borderColor = NSColor.black.cgColor
            bar.borderWidth = CameraCompanionPuppyStyle.signalOutlineWidth
        }
        let attentionColor = dark ? NSColor.white : NSColor.black
        attention.fillColor = attentionColor.cgColor
        attention.strokeColor = attentionColor.cgColor
        attention.lineWidth = CameraCompanionPuppyStyle.attentionLineWidth
        CATransaction.commit()
    }

    /// Uses a short listening response and a quieter return to rest.
    private var poseTransitionDuration: TimeInterval {
        switch presentation {
        case .listening: return CameraCompanionPuppyStyle.listeningTransitionDuration
        case .minimal, .standby, .paused, .waiting: return CameraCompanionPuppyStyle.restingTransitionDuration
        default: return CameraCompanionPuppyStyle.poseTransitionDuration
        }
    }

    /// Samples presentation values before removing an interrupted animation.
    /// Returns:
    ///   The visible transform and local cue opacities.
    private func visiblePose() -> VisiblePose {
        VisiblePose(transform: puppyLayer.presentation()?.transform ?? puppyLayer.transform,
                    eyelids: eyelids.presentation()?.opacity ?? eyelids.opacity,
                    signal: signalLayer.presentation()?.opacity ?? signalLayer.opacity)
    }

    /// Supplies one easing function per keyframe interval.
    /// Args:
    ///   count: Number of animation keys.
    /// Returns:
    ///   Smooth timing functions between consecutive keys.
    private func timingFunctions(count: Int) -> [CAMediaTimingFunction] {
        Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: max(0, count - 1))
    }

    /// Settles one dog smoothly and acknowledges readiness with an optional nod.
    /// Args:
    ///   previous: Values displayed before applying the new state.
    ///   acknowledge: Whether readiness should include a small nod.
    private func animatePoseTransition(from previous: VisiblePose, acknowledge: Bool) {
        if acknowledge {
            let target = puppyLayer.transform
            let nod = CAKeyframeAnimation(keyPath: "transform")
            nod.values = [previous.transform,
                          CATransform3DTranslate(target, 0, CameraCompanionPuppyStyle.nodDistance, 0),
                          CATransform3DTranslate(target, 0, CameraCompanionPuppyStyle.nodSettleDistance, 0), target]
                .map { NSValue(caTransform3D: $0) }
            nod.keyTimes = CameraCompanionPuppyStyle.nodTimes
            nod.duration = CameraCompanionPuppyStyle.nodDuration
            nod.timingFunctions = timingFunctions(count: CameraCompanionPuppyStyle.nodTimes.count)
            puppyLayer.add(nod, forKey: "poseResponse")
        } else if !CATransform3DEqualToTransform(previous.transform, puppyLayer.transform) {
            let response = CABasicAnimation(keyPath: "transform")
            response.fromValue = NSValue(caTransform3D: previous.transform)
            response.toValue = NSValue(caTransform3D: puppyLayer.transform)
            response.duration = poseTransitionDuration
            response.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            puppyLayer.add(response, forKey: "poseResponse")
        }
        for (mark, start) in [(eyelids, previous.eyelids), (signalLayer, previous.signal)] {
            // Recording has ended as soon as its owner says so; never retain its waveform.
            if mark === signalLayer, mark.opacity == 0 { continue }
            guard start != mark.opacity else { continue }
            let response = CABasicAnimation(keyPath: "opacity")
            response.fromValue = start
            response.toValue = mark.opacity
            response.duration = mark === signalLayer
                ? CameraCompanionPuppyStyle.signalTransitionDuration : CameraCompanionPuppyStyle.eyeTransitionDuration
            response.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            mark.add(response, forKey: "poseOpacity")
        }
    }
}
