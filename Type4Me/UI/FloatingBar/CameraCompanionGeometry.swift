import AppKit

struct CameraCompanionLayout: Equatable {
    let frame: NSRect
    let compact: Bool
}

/// Anchors the companion to free menu space immediately left of the camera.
enum CameraCompanionGeometry {
    private enum Configuration {
        static let expandedPuppySize = NSSize(width: 56, height: 50)
        static let cameraGap: CGFloat = 8
        static let edgeInset: CGFloat = 4
        static let notchedVerticalInset: CGFloat = 2
        static let standardVerticalInset: CGFloat = 0.5
        static let menuClearance: CGFloat = 3
        static let visibleMenuFraction: CGFloat = 0.5
    }

    /// Selects a full character, a compact head, or no safe placement.
    ///
    /// Args:
    ///   preferredSize: Character canvas requested by the renderer.
    ///   compactSize: Quiet fallback canvas when menu space is limited.
    ///   screenFrame: Display bounds in AppKit coordinates.
    ///   visibleFrame: Available area used to detect a hidden non-notched menu bar.
    ///   safeAreaTop: Height reserved for the physical camera notch.
    ///   menuBarHeight: Normal system menu strip height.
    ///   auxiliaryLeftArea: Menu area left of a physical notch, when available.
    ///   auxiliaryRightArea: Corresponding right area, used to validate the notch.
    ///   occupiedMenuFrames: Current app menu item bounds; nil means unknown.
    ///   backingScale: Physical pixels per point.
    /// Returns:
    ///   A placement wholly inside the menu strip without known menu collisions.
    static func layout(
        preferredSize: NSSize,
        compactSize: NSSize,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        safeAreaTop: CGFloat,
        menuBarHeight: CGFloat,
        auxiliaryLeftArea: NSRect?,
        auxiliaryRightArea: NSRect?,
        occupiedMenuFrames: [NSRect]?,
        backingScale: CGFloat
    ) -> CameraCompanionLayout? {
        guard screenFrame.width > 0, screenFrame.height > 0,
              menuBarHeight.isFinite, menuBarHeight > 0,
              safeAreaTop.isFinite, backingScale.isFinite, backingScale > 0 else { return nil }
        let notchLeft: CGFloat
        let hasNotch: Bool
        if let left = auxiliaryLeftArea, let right = auxiliaryRightArea,
           left.maxX < right.minX, left.height > 0, right.height > 0 {
            notchLeft = left.maxX
            hasNotch = true
        } else {
            notchLeft = screenFrame.midX
            hasNotch = false
        }
        if !hasNotch,
           screenFrame.maxY - visibleFrame.maxY < menuBarHeight * Configuration.visibleMenuFraction {
            return nil
        }
        let height = min(screenFrame.height, max(safeAreaTop, menuBarHeight))
        let strip = NSRect(x: screenFrame.minX, y: screenFrame.maxY - height,
                           width: screenFrame.width, height: height)
        let verticalInset = hasNotch ? Configuration.notchedVerticalInset : Configuration.standardVerticalInset
        let menuFrames = occupiedMenuFrames?.filter { $0.intersects(strip) && $0.width > 0 && $0.height > 0 }
        let known = occupiedMenuFrames != nil
            && (occupiedMenuFrames?.isEmpty == true || menuFrames?.isEmpty == false)
        guard known else { return nil }

        func candidate(_ size: NSSize, compact: Bool) -> CameraCompanionLayout? {
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
            let width = ceil(size.width * backingScale) / backingScale
            let canvasHeight = floor(min(size.height, height - verticalInset * 2) * backingScale) / backingScale
            guard canvasHeight > 0 else { return nil }
            let right = floor((notchLeft - Configuration.cameraGap) * backingScale) / backingScale
            let y = ((strip.midY - canvasHeight / 2) * backingScale).rounded() / backingScale
            let frame = NSRect(x: right - width, y: y, width: width, height: canvasHeight)
            guard frame.minX >= strip.minX + Configuration.edgeInset,
                  frame.minY >= strip.minY, frame.maxY <= strip.maxY,
                  !(menuFrames ?? []).contains(where: {
                      $0.insetBy(dx: -Configuration.menuClearance, dy: -Configuration.menuClearance).intersects(frame)
                  }) else { return nil }
            return CameraCompanionLayout(frame: frame, compact: compact)
        }

        if let preferred = candidate(preferredSize, compact: false) { return preferred }
        return candidate(compactSize, compact: true)
    }

    /// Extends a verified, full-sized placement downward for a short acknowledgment.
    ///
    /// Args:
    ///   menuLayout: Resting placement including the badge that actually fits.
    ///   badge: Badge currently displayed beside the puppy.
    ///   screenFrame: Bounds of the same display in AppKit coordinates.
    ///   visibleFrame: Display area available to applications.
    ///   menuBarHeight: Normal system menu height used to recognize a hidden strip.
    ///   occupiedMenuFrames: Fresh menu bounds, or nil while the menu owner is unknown.
    /// Returns:
    ///   A larger panel with the same top-right anchor, or nil when space is unavailable.
    static func expandedLayout(
        from menuLayout: CameraCompanionLayout, badge: CameraCompanionBadge,
        screenFrame: NSRect, visibleFrame: NSRect, menuBarHeight: CGFloat,
        occupiedMenuFrames: [NSRect]?
    ) -> CameraCompanionLayout? {
        guard !menuLayout.compact, let occupiedMenuFrames,
              screenFrame.maxY - visibleFrame.maxY >= menuBarHeight * Configuration.visibleMenuFraction else { return nil }
        let size = CameraCompanionSurfaceLayout.panelSize(puppySize: Configuration.expandedPuppySize, badge: badge)
        let frame = NSRect(x: menuLayout.frame.maxX - size.width, y: menuLayout.frame.maxY - size.height,
                           width: size.width, height: size.height)
        guard screenFrame.contains(frame), frame.minX >= screenFrame.minX + Configuration.edgeInset,
              !occupiedMenuFrames.contains(where: {
                  $0.insetBy(dx: -Configuration.menuClearance, dy: -Configuration.menuClearance).intersects(frame)
              }) else { return nil }
        return CameraCompanionLayout(frame: frame, compact: false)
    }
}
