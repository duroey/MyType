import CoreGraphics
import Foundation

/// Converts transient face-local landmarks into rotation-independent scalar measurements.
enum LookToSpeakLandmarkGeometry {
    private struct RegionAxes {
        let center: CGPoint
        let horizontal: CGPoint
        let vertical: CGPoint
        let horizontalRange: ClosedRange<CGFloat>
        let verticalRange: ClosedRange<CGFloat>

        var width: CGFloat { horizontalRange.upperBound - horizontalRange.lowerBound }
        var height: CGFloat { verticalRange.upperBound - verticalRange.lowerBound }
    }

    /// Measures inner-lip opening after removing translation, scale and in-plane head rotation.
    ///
    /// Args:
    ///   innerLips: Vision face-local normalized inner-lip points, without retained camera images.
    ///   faceSize: Face rectangle width and height in camera pixels, before any mirroring.
    ///   configuration: Minimum usable landmark scale and other named visual settings.
    /// Returns:
    ///   Lip height divided by lip width in its principal frame, or nil for unusable geometry.
    static func mouthOpenness(
        innerLips: [CGPoint], faceSize: CGSize,
        configuration: LookToSpeakSettings.Configuration = .init()
    ) -> Double? {
        guard configuration.isValid,
              let axes = regionAxes(points: innerLips, faceSize: faceSize),
              axes.width >= configuration.mouthMinimumWidthPixels else { return nil }
        let ratio = Double(axes.height / axes.width)
        return ratio.isFinite && ratio >= 0 ? ratio : nil
    }

    /// Ignores closed or poorly resolved eyes instead of amplifying their pupil-position noise.
    ///
    /// Args:
    ///   eye: Vision face-local normalized eye-contour points.
    ///   pupil: A measured pupil in the same coordinate space, or nil when unavailable.
    ///   faceSize: Face rectangle dimensions in camera pixels.
    ///   configuration: Named eye-size and openness quality requirements.
    /// Returns:
    ///   A position inside the aligned eye bounds, or nil for a blink or unreliable measurement.
    static func pupilPosition(
        eye: [CGPoint], pupil: CGPoint?, faceSize: CGSize,
        configuration: LookToSpeakSettings.Configuration = .init()
    ) -> CGPoint? {
        guard configuration.isValid, let pupil,
              pupil.x.isFinite, pupil.y.isFinite,
              let axes = regionAxes(points: eye, faceSize: faceSize),
              axes.width >= configuration.eyeMinimumWidthPixels,
              axes.height >= configuration.eyeMinimumHeightPixels,
              axes.height / axes.width >= configuration.eyeMinimumAspectRatio else { return nil }
        let offset = CGPoint(x: pupil.x * faceSize.width - axes.center.x,
                             y: pupil.y * faceSize.height - axes.center.y)
        let x = (dot(offset, axes.horizontal) - axes.horizontalRange.lowerBound) / axes.width
        let y = (dot(offset, axes.vertical) - axes.verticalRange.lowerBound) / axes.height
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Fits a bounded two-dimensional principal frame in pixel space without an image dependency.
    ///
    /// Args:
    ///   points: Face-local normalized points from one landmark region.
    ///   faceSize: Positive finite face-rectangle dimensions in pixels.
    /// Returns:
    ///   Region axes and projected bounds, or nil for missing, invalid or degenerate points.
    private static func regionAxes(points: [CGPoint], faceSize: CGSize) -> RegionAxes? {
        guard points.count >= LookToSpeakSettings.Configuration.minimumRegionPointCount,
              points.count <= LookToSpeakSettings.Configuration.maximumBufferedSamples,
              faceSize.width.isFinite, faceSize.height.isFinite,
              faceSize.width > 0, faceSize.height > 0,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let pixels = points.map { CGPoint(x: $0.x * faceSize.width, y: $0.y * faceSize.height) }
        guard pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let count = CGFloat(pixels.count)
        let center = CGPoint(x: pixels.reduce(0) { $0 + $1.x / count },
                             y: pixels.reduce(0) { $0 + $1.y / count })
        let offsets = pixels.map { CGPoint(x: $0.x - center.x, y: $0.y - center.y) }
        let xx = offsets.reduce(0) { $0 + $1.x * $1.x / count }
        let yy = offsets.reduce(0) { $0 + $1.y * $1.y / count }
        let xy = offsets.reduce(0) { $0 + $1.x * $1.y / count }
        guard xx.isFinite, yy.isFinite, xy.isFinite, xx + yy > CGFloat.ulpOfOne else { return nil }
        let angle = atan2(2 * xy, xx - yy) / 2
        let horizontal = CGPoint(x: cos(angle), y: sin(angle))
        let vertical = CGPoint(x: -horizontal.y, y: horizontal.x)
        let xs = offsets.map { dot($0, horizontal) }
        let ys = offsets.map { dot($0, vertical) }
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max(),
              maxX - minX > CGFloat.ulpOfOne else { return nil }
        return RegionAxes(center: center, horizontal: horizontal, vertical: vertical,
                          horizontalRange: minX...maxX, verticalRange: minY...maxY)
    }

    /// Projects a pixel offset onto one unit-length landmark axis.
    ///
    /// Args:
    ///   point: Pixel offset from the region center.
    ///   axis: Unit vector for the desired region axis.
    /// Returns:
    ///   Signed scalar projection in pixels.
    private static func dot(_ point: CGPoint, _ axis: CGPoint) -> CGFloat {
        point.x * axis.x + point.y * axis.y
    }
}
