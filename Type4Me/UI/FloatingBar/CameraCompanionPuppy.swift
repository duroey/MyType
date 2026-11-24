import AppKit
import CoreImage.CIFilterBuiltins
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
    static let motionInset: CGFloat = 0.9
    static let compactInset: CGFloat = 0.4
    static let faceBackplateColor = CGColor(srgbRed: 227 / 255, green: 223 / 255, blue: 214 / 255, alpha: 0.97)
    static let portraitShadowGamma: Float = 0.86
    // Normalized top-down source coordinates preserve the same dog in both layouts.
    static let headCrop = CGRect(x: 0.16, y: 0, width: 0.505, height: 0.585)
    static let neckFeather: CGFloat = 0.005
    static let furLight = CIColor(red: 0.98, green: 0.83, blue: 0.62, alpha: 0.83)
    static let furLightOffset = CGPoint(x: -0.006, y: 0.006)
    static let furLightBlur: CGFloat = 0.008
    static let furShade = CIColor(red: 0.10, green: 0.065, blue: 0.045, alpha: 0.65)
    static let furShadeOffset = CGPoint(x: 0.005, y: -0.008)
    static let furShadeBlur: CGFloat = 0.009
    static let eyeHighlights = [CGPoint(x: 0.309, y: 0.301), CGPoint(x: 0.459, y: 0.337)]
    static let sourceHighlightDiameter: CGFloat = 0.014
    static let minimumHighlightPixels: CGFloat = 1.15
    static let minimumHighlightPoints: CGFloat = 0.72
    static let eyeLight = CGColor(srgbRed: 1, green: 0.95, blue: 0.86, alpha: 0.75)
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
    static let listeningTilt: CGFloat = 0.074
    static let thinkingTilt: CGFloat = 0.035
    static let listeningDuration: TimeInterval = 1.12
    static let listeningTimes: [NSNumber] = [0, 0.25, 0.5, 0.75, 1]
    static let listeningBarValues: [[NSNumber]] = [
        [1, 0.7, 0.9, 0.75, 1], [1, 0.80, 0.70, 0.88, 1], [1, 0.55, 0.95, 0.5, 1],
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
    static let signalCanvas = CGSize(width: 8, height: 8)
    static let fullSignalSide: CGFloat = 7.5
    static let compactSignalSide: CGFloat = 5.8
    static let signalMargin: CGFloat = 1
    static let signalOutline: CGFloat = 0.58
    static let signalInk = CGColor(srgbRed: 0.17, green: 0.13, blue: 0.10, alpha: 0.96)
    static let signalPaper = CGColor(srgbRed: 1, green: 0.96, blue: 0.89, alpha: 1)
    static let glyphLineWidth: CGFloat = 1.3
    static let compactGlyphLineWidth: CGFloat = 1.5
    // Three centered amplitudes also identify listening when motion is reduced.
    static let signalBarRects = [
        CGRect(x: 0.3, y: 3, width: 1.6, height: 2),
        CGRect(x: 3.2, y: 0.25, width: 1.6, height: 7.5),
        CGRect(x: 6.1, y: 2, width: 1.6, height: 4),
    ]
    // Each outlined bar contains a solid one-pixel light stroke on a 1× display.
    static let singleScaleWaveRects = [
        CGRect(x: 0, y: 3, width: 3, height: 3),
        CGRect(x: 3, y: 0, width: 3, height: 8),
        CGRect(x: 5, y: 2, width: 3, height: 4),
    ]
    static let dotRects = [
        CGRect(x: 0.1, y: 3, width: 1.8, height: 1.8),
        CGRect(x: 3.1, y: 3, width: 1.8, height: 1.8),
        CGRect(x: 6.1, y: 3, width: 1.8, height: 1.8),
    ]
    static let thinkingDuration: TimeInterval = 0.9
    static let thinkingDelay: TimeInterval = 0.15
    static let reactionPulseDuration: TimeInterval = 0.42
}

/// Decodes each texture once; cached crops bound memory regardless of view refresh rate.
private enum CameraCompanionPuppyArtwork {
    private static let alert = load("puppy-alert")
    private static let resting = load("puppy-resting")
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

    /// Keeps the ears and face from the original alpha and separates the neck from the shoulder and tail.
    /// Args:
    ///   source: Full source dimensions in pixels.
    ///   crop: Top-down pixel bounds of the portrait inside the source.
    /// Returns:
    ///   A grayscale mask in the cropped image's coordinates.
    private static func bustMask(source: CGSize, crop: CGRect) -> CGImage? {
        guard let mask = CGContext(data: nil, width: Int(crop.width), height: Int(crop.height),
                                   bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        mask.setFillColor(gray: 0, alpha: 1)
        mask.fill(CGRect(origin: .zero, size: crop.size))
        mask.translateBy(x: -crop.minX, y: crop.maxY)
        mask.scaleBy(x: source.width, y: -source.height)
        // Top-down landmarks on the paired photos. The curve follows the tilted jaw into the pale chest tuft.
        mask.move(to: CGPoint(x: 0.14, y: -0.03))
        mask.addLine(to: CGPoint(x: 0.67, y: -0.03))
        mask.addLine(to: CGPoint(x: 0.66, y: 0.15))
        mask.addCurve(to: CGPoint(x: 0.647, y: 0.235), control1: CGPoint(x: 0.657, y: 0.19), control2: CGPoint(x: 0.652, y: 0.21))
        mask.addCurve(to: CGPoint(x: 0.593, y: 0.385), control1: CGPoint(x: 0.638, y: 0.30), control2: CGPoint(x: 0.615, y: 0.354))
        mask.addCurve(to: CGPoint(x: 0.479, y: 0.51), control1: CGPoint(x: 0.577, y: 0.434), control2: CGPoint(x: 0.528, y: 0.489))
        mask.addCurve(to: CGPoint(x: 0.378, y: 0.568), control1: CGPoint(x: 0.455, y: 0.536), control2: CGPoint(x: 0.404, y: 0.562))
        mask.addCurve(to: CGPoint(x: 0.286, y: 0.513), control1: CGPoint(x: 0.351, y: 0.558), control2: CGPoint(x: 0.309, y: 0.539))
        mask.addCurve(to: CGPoint(x: 0.14, y: 0.445), control1: CGPoint(x: 0.252, y: 0.497), control2: CGPoint(x: 0.213, y: 0.469))
        mask.closePath()
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fillPath()
        return mask.makeImage()
    }

    /// Casts a soft, directional light or shadow from the portrait's actual alpha.
    /// Args:
    ///   image: Isolated dog with a transparent surround.
    ///   color: Color and opacity of the light.
    ///   offset: Displacement in source pixels.
    ///   blur: Edge softness in source pixels.
    /// Returns:
    ///   A tinted silhouette to composite behind the fur.
    private static func silhouette(_ image: CIImage, color: CIColor, offset: CGPoint, blur: CGFloat) -> CIImage {
        CIImage(color: color).cropped(to: image.extent)
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
            .applyingGaussianBlur(sigma: blur)
    }

    /// Bakes matching transparent portraits once so blinks retain the dog's natural fur and lighting.
    /// Args:
    ///   rect: Normalized top-down source bounds.
    /// Returns:
    ///   Matching alert and resting textures; only resting eye patches are displayed.
    private static func cropped(to rect: CGRect) -> (alert: CGImage?, resting: CGImage?) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: colorSpace,
                                          .cacheIntermediates: false])
        /// Crops one decoded texture using the shared normalized bounds.
        /// Args:
        ///   image: Optional decoded artwork.
        /// Returns:
        ///   The requested crop, or nil if decoding failed.
        func crop(_ image: CGImage?) -> CGImage? {
            guard let image else { return nil }
            let source = CGSize(width: image.width, height: image.height)
            let crop = CGRect(x: rect.minX * source.width, y: rect.minY * source.height,
                              width: rect.width * source.width, height: rect.height * source.height).integral
            guard let head = image.cropping(to: crop) else { return nil }
            guard let mask = bustMask(source: source, crop: crop) else {
                DebugFileLogger.log("Companion portrait mask unavailable")
                return head
            }
            let original = CIImage(cgImage: head)
            let contrast = CIFilter.gammaAdjust()
            contrast.inputImage = original
            contrast.power = CameraCompanionPuppyStyle.portraitShadowGamma
            let cutout = CIFilter.blendWithMask()
            cutout.inputImage = contrast.outputImage ?? original
            cutout.backgroundImage = CIImage(color: .clear).cropped(to: original.extent)
            cutout.maskImage = CIImage(cgImage: mask).clampedToExtent()
                .applyingGaussianBlur(sigma: source.width * CameraCompanionPuppyStyle.neckFeather).cropped(to: original.extent)
            guard let dog = cutout.outputImage?.cropped(to: original.extent) else { return head.masking(mask) }
            let warm = CameraCompanionPuppyStyle.furLightOffset
            let light = silhouette(dog, color: CameraCompanionPuppyStyle.furLight,
                                   offset: CGPoint(x: warm.x * source.width, y: warm.y * source.height),
                                   blur: CameraCompanionPuppyStyle.furLightBlur * source.width)
            let dark = CameraCompanionPuppyStyle.furShadeOffset
            let shade = silhouette(dog, color: CameraCompanionPuppyStyle.furShade,
                                   offset: CGPoint(x: dark.x * source.width, y: dark.y * source.height),
                                   blur: CameraCompanionPuppyStyle.furShadeBlur * source.width)
            let lit = dog.composited(over: light.composited(over: shade))
            guard let rendered = context.createCGImage(lit, from: original.extent, format: .RGBA8, colorSpace: colorSpace) else {
                DebugFileLogger.log("Companion fur lighting unavailable")
                return head.masking(mask)
            }
            return rendered
        }
        return (crop(alert), crop(resting))
    }
}

/// Approved puppy artwork with local eyelids and the existing semantic controls.
@MainActor
final class CameraCompanionPuppyView: NSView {
    var onPrimaryAction: (() -> Void)?
    private let faceBackplate = CAShapeLayer()
    private let puppyLayer = CALayer()
    private let portrait = CALayer()
    private let eyeHighlights = CAShapeLayer()
    private let eyelids = CALayer()
    private let eyelidMask = CAShapeLayer()
    private let signalLayer = CALayer()
    private let signalBars = [CALayer(), CALayer(), CALayer()]
    private let glyphOutline = CAShapeLayer()
    private let glyph = CAShapeLayer()
    private let thinkingDots = [CALayer(), CALayer(), CALayer()]
    private var presentation: LookToSpeakIndicatorPresentation = .hidden
    private var activitySignal: CompanionSignal?
    private var lastOccurrence: CompanionActivity?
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

    /// Places a stationary oat-gray oval behind the dog and its moving eyelids.
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
        layer?.masksToBounds = true
        faceBackplate.fillColor = CameraCompanionPuppyStyle.faceBackplateColor
        layer?.addSublayer(faceBackplate)
        layer?.addSublayer(puppyLayer)
        puppyLayer.addSublayer(portrait)
        portrait.addSublayer(eyeHighlights)
        eyeHighlights.fillColor = CameraCompanionPuppyStyle.eyeLight
        puppyLayer.addSublayer(eyelids)
        eyelids.mask = eyelidMask
        eyelidMask.fillColor = NSColor.white.cgColor
        for image in [portrait, eyelids] {
            image.contentsGravity = .resize
            image.minificationFilter = .trilinear
            image.magnificationFilter = .linear
        }
        layer?.addSublayer(signalLayer)
        for bar in signalBars + thinkingDots {
            signalLayer.addSublayer(bar)
            bar.backgroundColor = CameraCompanionPuppyStyle.signalPaper
            bar.borderColor = CameraCompanionPuppyStyle.signalInk
            bar.borderWidth = CameraCompanionPuppyStyle.signalOutline
        }
        for stroke in [glyphOutline, glyph] {
            signalLayer.addSublayer(stroke)
            stroke.fillColor = nil
            stroke.lineCap = .round
            stroke.lineJoin = .round
        }
        glyphOutline.strokeColor = CameraCompanionPuppyStyle.signalInk
        glyph.strokeColor = CameraCompanionPuppyStyle.signalPaper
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
    ///   activity: Current lifecycle and Agent state plus an optional recent occurrence.
    func configure(
        presentation: LookToSpeakIndicatorPresentation, language: AppLanguage,
        compact: Bool, scale: CGFloat, reduceMotion: Bool, acknowledge: Bool, stopMotion: Bool,
        activity: CompanionActivity? = nil
    ) {
        let newScale = max(CameraCompanionPuppyStyle.minimumBackingScale, scale)
        let previous = visiblePose()
        let signal = CompanionSignal.resolve(activity: activity, presentation: presentation)
        let newOccurrence = activity.map {
            $0.event != .none && $0.eventSequence != 0
                && ($0.hostEpoch != lastOccurrence?.hostEpoch || $0.eventSequence != lastOccurrence?.eventSequence)
        } ?? false
        if newOccurrence { lastOccurrence = activity }
        let changed = self.presentation != presentation || self.compact != compact || self.scale != newScale
            || activitySignal != signal
        let motionChanged = self.reduceMotion != reduceMotion
        let layoutChanged = renderedSize != bounds.size
        if stopMotion || changed || motionChanged || layoutChanged { stopCueMotion() }
        self.presentation = presentation
        activitySignal = signal
        self.compact = compact
        self.scale = newScale
        self.reduceMotion = reduceMotion
        if presentation == .minimal || compact || reduceMotion { finishVisibilityTransition() }
        setAccessibilityElement(presentation != .hidden)
        setAccessibilityLabel([presentation.accessibilityLabel(language: language), signal?.label(language: language) ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ". "))
        if changed || layoutChanged { layoutPuppy() }
        let animate = (changed || stopMotion || layoutChanged) && isVisible && !reduceMotion && presentation != .hidden
        if animate {
            animatePoseTransition(from: previous, acknowledge: acknowledge && presentation == .ready && !compact)
        }
        updateStateMotion(reduceMotion: reduceMotion, settlingDuration: animate ? poseTransitionDuration : 0)
        if newOccurrence, signal != nil, isVisible, !reduceMotion { playActivityReaction() }
    }

    /// Gives a new result a finite, interruptible acknowledgment without moving the layout.
    private func playActivityReaction() {
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [1, 0.75, 1]
        pulse.keyTimes = [0, 0.35, 1]
        pulse.duration = CameraCompanionPuppyStyle.reactionPulseDuration
        signalLayer.add(pulse, forKey: "activityReceipt")
        guard !compact, activitySignal == .success || activitySignal == .completed else { return }
        animatePoseTransition(from: visiblePose(), acknowledge: true)
    }

    /// Stops character and signal motion while retaining their final semantic values.
    func stopCueMotion() {
        for mark in [puppyLayer, eyelids, signalLayer] + signalBars + thinkingDots { mark.removeAllAnimations() }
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

    /// Animates waveform bars or processing dots only while their actual state is visible.
    /// Args:
    ///   reduceMotion: Current accessibility preference.
    ///   settlingDuration: Retained caller contract; glyphs describe current state immediately.
    func updateStateMotion(reduceMotion: Bool, settlingDuration: TimeInterval = 0) {
        self.reduceMotion = reduceMotion
        let listening = presentation == .listening && activitySignal == nil
        let thinking = (presentation == .thinking && activitySignal == nil) || activitySignal == .running
        guard isVisible, !reduceMotion, listening || thinking else {
            if stateMotionActive {
                for mark in signalBars + thinkingDots { mark.removeAllAnimations() }
                stateMotionActive = false
            }
            if reduceMotion { stopCueMotion(); finishVisibilityTransition() }
            return
        }
        guard !stateMotionActive else { return }
        stateMotionActive = true
        if listening {
            for index in signalBars.indices {
                let pulse = CAKeyframeAnimation(keyPath: "transform.scale.y")
                pulse.values = CameraCompanionPuppyStyle.listeningBarValues[index]
                pulse.keyTimes = CameraCompanionPuppyStyle.listeningTimes
                pulse.duration = CameraCompanionPuppyStyle.listeningDuration
                pulse.repeatCount = .infinity
                pulse.timingFunctions = timingFunctions(count: CameraCompanionPuppyStyle.listeningTimes.count)
                signalBars[index].add(pulse, forKey: "listeningBar")
            }
        } else {
            for index in thinkingDots.indices {
                let pulse = CAKeyframeAnimation(keyPath: "opacity")
                pulse.values = [0.60, 1, 0.60]
                pulse.keyTimes = [0, 0.5, 1]
                pulse.duration = CameraCompanionPuppyStyle.thinkingDuration
                pulse.beginTime = thinkingDots[index].convertTime(CACurrentMediaTime(), from: nil)
                    + Double(index) * CameraCompanionPuppyStyle.thinkingDelay
                pulse.repeatCount = .infinity
                thinkingDots[index].add(pulse, forKey: "processingDot")
            }
        }
    }

    /// Refits cached textures when the system changes the available menu space.
    override func layout() {
        super.layout()
        guard renderedSize != bounds.size else { return }
        stopCueMotion()
        layoutPuppy()
        updateStateMotion(reduceMotion: reduceMotion)
    }

    /// Fits the portrait to the available height, with the compact signal below its trailing cheek.
    private func layoutPuppy() {
        renderedSize = bounds.size
        let crop = CameraCompanionPuppyStyle.headCrop
        let images = CameraCompanionPuppyArtwork.head
        let inset = compact ? CameraCompanionPuppyStyle.compactInset : CameraCompanionPuppyStyle.motionInset
        let available = CGSize(width: max(0, bounds.width - inset * 2),
                               height: max(0, bounds.height - inset * 2))
        let unit = min(available.width / crop.width, available.height / crop.height)
        let size = CGSize(width: crop.width * unit, height: crop.height * unit)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        puppyLayer.transform = CATransform3DIdentity
        puppyLayer.bounds = CGRect(origin: .zero, size: size)
        puppyLayer.position = compact
            ? CGPoint(x: bounds.midX, y: bounds.maxY - inset - size.height / 2)
            : CGPoint(x: bounds.minX + inset + size.width / 2, y: bounds.midY)
        puppyLayer.isHidden = presentation == .hidden
        // Use the resting portrait frame before applying any tilt or nod.
        var oval = puppyLayer.frame.insetBy(dx: -inset, dy: -inset / 2)
        if compact {
            // Fit the whole ellipse above the signals to keep their surrounding wallpaper visible.
            let bottom = max(oval.minY, bounds.minY + CameraCompanionPuppyStyle.signalCanvas.height)
            oval = CGRect(x: oval.minX, y: bottom, width: oval.width, height: max(0, oval.maxY - bottom))
        }
        faceBackplate.frame = oval
        faceBackplate.path = CGPath(ellipseIn: faceBackplate.bounds, transform: nil)
        faceBackplate.isHidden = puppyLayer.isHidden || images.alert == nil
        portrait.frame = puppyLayer.bounds
        eyelids.frame = puppyLayer.bounds
        portrait.contents = images.alert
        eyelids.contents = images.resting
        // Keep each original catchlight visible when downsampled; the closing eyelid covers it.
        eyeHighlights.frame = puppyLayer.bounds
        let catchlights = CGMutablePath()
        let diameter = max(unit * CameraCompanionPuppyStyle.sourceHighlightDiameter,
                           max(CameraCompanionPuppyStyle.minimumHighlightPoints,
                               CameraCompanionPuppyStyle.minimumHighlightPixels / scale))
        for point in CameraCompanionPuppyStyle.eyeHighlights {
            let center = CGPoint(x: (point.x - crop.minX) * unit, y: (crop.maxY - point.y) * unit)
            catchlights.addEllipse(in: CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2,
                                              width: diameter, height: diameter))
        }
        eyeHighlights.path = catchlights
        eyeHighlights.isHidden = images.alert == nil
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
                .rotated(by: CameraCompanionPuppyStyle.listeningTilt)
        case .thinking:
            eyelids.opacity = 0
            pose = pose.rotated(by: CameraCompanionPuppyStyle.thinkingTilt)
        default:
            eyelids.opacity = CameraCompanionPuppyStyle.relaxedLidOpacity
            pose = pose.translatedBy(x: 0, y: CameraCompanionPuppyStyle.restingOffset)
        }
        if activitySignal != nil {
            eyelids.opacity = 0
            pose = CGAffineTransform(translationX: 0, y: CameraCompanionPuppyStyle.attentiveOffset)
        }
        puppyLayer.setAffineTransform(pose)
        layoutSignal()
        layer?.contentsScale = scale
        for mark in [faceBackplate, puppyLayer, portrait, eyeHighlights, eyelids, eyelidMask] { mark.contentsScale = scale }
        CATransaction.commit()
    }

    /// Draws a non-color semantic glyph; recording is never inferred from an animated face.
    private func layoutSignal() {
        let design = CameraCompanionPuppyStyle.signalCanvas
        let singleScaleWave = scale == 1 && presentation == .listening && activitySignal == nil
        let side = singleScaleWave ? design.width
            : (compact ? CameraCompanionPuppyStyle.compactSignalSide : CameraCompanionPuppyStyle.fullSignalSide)
        let factor = side / design.width
        let edge = CameraCompanionPuppyStyle.signalMargin + side / 2
        let outline = CameraCompanionPuppyStyle.signalOutline
        signalLayer.transform = CATransform3DIdentity
        signalLayer.bounds = CGRect(origin: .zero, size: design)
        if singleScaleWave {
            // Integer origins prevent the single-pixel strokes from straddling neighboring columns.
            signalLayer.position = CGPoint(x: floor(bounds.maxX) - design.width / 2,
                                           y: compact ? floor(bounds.minY) + design.height / 2 : floor(bounds.midY))
        } else {
            signalLayer.position = CGPoint(x: bounds.maxX - edge, y: compact ? bounds.minY + edge : bounds.midY)
        }
        signalLayer.setAffineTransform(CGAffineTransform(scaleX: factor, y: factor))
        signalLayer.isHidden = presentation == .hidden
        for mark in [signalLayer, glyphOutline, glyph] + signalBars + thinkingDots { mark.contentsScale = scale }
        glyph.frame = signalLayer.bounds
        glyphOutline.frame = signalLayer.bounds
        glyph.lineWidth = compact ? CameraCompanionPuppyStyle.compactGlyphLineWidth : CameraCompanionPuppyStyle.glyphLineWidth
        glyphOutline.lineWidth = glyph.lineWidth + 2 * outline
        for index in signalBars.indices {
            let bar = signalBars[index]
            bar.transform = CATransform3DIdentity
            bar.frame = singleScaleWave ? CameraCompanionPuppyStyle.singleScaleWaveRects[index]
                : CameraCompanionPuppyStyle.signalBarRects[index].insetBy(dx: -outline, dy: -outline)
            bar.borderWidth = singleScaleWave ? 1 : outline
            bar.cornerRadius = singleScaleWave ? 1 : bar.bounds.width / 2
            bar.isHidden = presentation != .listening || activitySignal != nil
            thinkingDots[index].frame = CameraCompanionPuppyStyle.dotRects[index].insetBy(dx: -outline, dy: -outline)
            thinkingDots[index].cornerRadius = thinkingDots[index].bounds.width / 2
            thinkingDots[index].opacity = 1
            thinkingDots[index].isHidden = !((presentation == .thinking && activitySignal == nil) || activitySignal == .running)
        }
        let path = CGMutablePath()
        defer {
            glyphOutline.path = path
            glyph.path = path
        }
        if let activitySignal {
            layoutActivitySignal(activitySignal, path: path)
            return
        }
        switch presentation {
        case .ready:
            path.move(to: CGPoint(x: 0.6, y: 4)); path.addLine(to: CGPoint(x: 3, y: 1.7)); path.addLine(to: CGPoint(x: 7.4, y: 6.5))
        case .waiting:
            path.addEllipse(in: CGRect(x: 0.6, y: 0.6, width: 6.8, height: 6.8))
            path.move(to: CGPoint(x: 4, y: 6.2)); path.addLine(to: CGPoint(x: 4, y: 3.8)); path.addLine(to: CGPoint(x: 5.8, y: 2.8))
        case .paused:
            path.move(to: CGPoint(x: 2.2, y: 1)); path.addLine(to: CGPoint(x: 2.2, y: 7))
            path.move(to: CGPoint(x: 5.8, y: 1)); path.addLine(to: CGPoint(x: 5.8, y: 7))
        case .preparing:
            path.move(to: CGPoint(x: 1.3, y: 7)); path.addLine(to: CGPoint(x: 6.7, y: 7))
            path.addLine(to: CGPoint(x: 4, y: 4)); path.addLine(to: CGPoint(x: 1.3, y: 1))
            path.addLine(to: CGPoint(x: 6.7, y: 1)); path.addLine(to: CGPoint(x: 4, y: 4)); path.closeSubpath()
        case .notice:
            path.move(to: CGPoint(x: 4, y: 7)); path.addLine(to: CGPoint(x: 4, y: 3.1))
            path.move(to: CGPoint(x: 4, y: 0.9)); path.addLine(to: CGPoint(x: 4, y: 1.0))
        case .minimal:
            path.move(to: CGPoint(x: 1.4, y: 4)); path.addLine(to: CGPoint(x: 6.6, y: 4))
        case .standby:
            path.addEllipse(in: CGRect(x: 1.5, y: 1.5, width: 5, height: 5))
        default: break
        }
    }

    /// Draws distinct result/request symbols at the same small footprint as the voice signal.
    /// Args:
    ///   signal: Current shared semantic reaction.
    ///   path: Mutable path in the fixed eight-point signal canvas.
    private func layoutActivitySignal(_ signal: CompanionSignal, path: CGMutablePath) {
        switch signal {
        case .success, .completed:
            path.addEllipse(in: CGRect(x: 0.4, y: 0.4, width: 7.2, height: 7.2))
            path.move(to: CGPoint(x: 2, y: 4)); path.addLine(to: CGPoint(x: 3.4, y: 2.5)); path.addLine(to: CGPoint(x: 6, y: 5.6))
        case .failure, .agentFailure:
            path.move(to: CGPoint(x: 1.2, y: 1.2)); path.addLine(to: CGPoint(x: 6.8, y: 6.8))
            path.move(to: CGPoint(x: 1.2, y: 6.8)); path.addLine(to: CGPoint(x: 6.8, y: 1.2))
        case .warning:
            path.move(to: CGPoint(x: 4, y: 7.4)); path.addLine(to: CGPoint(x: 0.4, y: 0.8)); path.addLine(to: CGPoint(x: 7.6, y: 0.8)); path.closeSubpath()
            path.move(to: CGPoint(x: 4, y: 5)); path.addLine(to: CGPoint(x: 4, y: 3.5))
        case .input:
            path.addRoundedRect(in: CGRect(x: 0.5, y: 2, width: 7, height: 5.3), cornerWidth: 1, cornerHeight: 1)
            path.move(to: CGPoint(x: 2, y: 2)); path.addLine(to: CGPoint(x: 2, y: 0.4)); path.addLine(to: CGPoint(x: 4, y: 2))
            path.move(to: CGPoint(x: 2.5, y: 4.6)); path.addLine(to: CGPoint(x: 5.5, y: 4.6))
        case .approval:
            path.move(to: CGPoint(x: 4, y: 7.5)); path.addLine(to: CGPoint(x: 7.5, y: 4)); path.addLine(to: CGPoint(x: 4, y: 0.5)); path.addLine(to: CGPoint(x: 0.5, y: 4)); path.closeSubpath()
            path.move(to: CGPoint(x: 2.5, y: 4)); path.addLine(to: CGPoint(x: 3.5, y: 3)); path.addLine(to: CGPoint(x: 5.5, y: 5))
        case .recovering:
            path.addArc(center: CGPoint(x: 4, y: 4), radius: 3.1, startAngle: .pi * 0.1, endAngle: .pi * 1.8, clockwise: false)
            path.move(to: CGPoint(x: 5.8, y: 1)); path.addLine(to: CGPoint(x: 5.8, y: 3.1)); path.addLine(to: CGPoint(x: 7.6, y: 2))
        case .waiting:
            path.addEllipse(in: CGRect(x: 0.5, y: 0.5, width: 7, height: 7))
            path.move(to: CGPoint(x: 4, y: 6.3)); path.addLine(to: CGPoint(x: 4, y: 4)); path.addLine(to: CGPoint(x: 6, y: 4))
        case .interrupted:
            path.addRect(CGRect(x: 1.1, y: 1.1, width: 5.8, height: 5.8))
        case .idle:
            path.move(to: CGPoint(x: 1, y: 4)); path.addLine(to: CGPoint(x: 7, y: 4))
        case .unknown:
            path.move(to: CGPoint(x: 1.6, y: 5.8))
            path.addCurve(to: CGPoint(x: 4, y: 3), control1: CGPoint(x: 3, y: 9), control2: CGPoint(x: 9, y: 5.5))
            path.move(to: CGPoint(x: 4, y: 1)); path.addLine(to: CGPoint(x: 4, y: 1.1))
        case .running: break
        }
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
