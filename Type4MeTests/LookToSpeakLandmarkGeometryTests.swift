import CoreGraphics
import XCTest
@testable import Type4Me

/// Uses synthetic landmarks to check geometry without opening a camera or retaining face images.
final class LookToSpeakLandmarkGeometryTests: XCTestCase {
    /// A closed mouth remains equally closed when the entire face rotates, translates or changes scale.
    func testMouthOpennessIsInvariantToRigidMotionAndScale() throws {
        let reference = try XCTUnwrap(LookToSpeakLandmarkGeometry.mouthOpenness(
            innerLips: ellipse(width: 60, height: 2.4), faceSize: CGSize(width: 240, height: 180)
        ))
        XCTAssertEqual(reference, 0.04, accuracy: 0.000001)
        for angle in [-0.6, -0.3, 0.0, 0.07, 0.4, 0.7] {
            for scale in [0.5, 1.0, 1.5] {
                let points = ellipse(width: 60, height: 2.4, rotation: angle, scale: scale,
                                     center: CGPoint(x: 155, y: 90))
                let measured = try XCTUnwrap(LookToSpeakLandmarkGeometry.mouthOpenness(
                    innerLips: points, faceSize: CGSize(width: 240, height: 180)
                ))
                XCTAssertEqual(measured, reference, accuracy: 0.000001)
            }
        }
    }

    /// Opening the mouth changes the aligned measurement even with a tilted, nonsquare face rectangle.
    func testGenuineOpeningIsPreservedAfterHeadRotation() throws {
        for angle in [-0.4, 0, 0.4] {
            let closed = try XCTUnwrap(LookToSpeakLandmarkGeometry.mouthOpenness(
                innerLips: ellipse(width: 60, height: 2.4, rotation: angle),
                faceSize: CGSize(width: 240, height: 180)
            ))
            let open = try XCTUnwrap(LookToSpeakLandmarkGeometry.mouthOpenness(
                innerLips: ellipse(width: 60, height: 12, rotation: angle),
                faceSize: CGSize(width: 240, height: 180)
            ))
            XCTAssertEqual(open - closed, 0.16, accuracy: 0.000001)
        }
    }

    /// Blinks and insufficient pixel resolution become missing eye evidence, not a false look-away.
    func testBlinkAndLowResolutionEyeHaveNoPupilDirection() {
        let faceSize = CGSize(width: 240, height: 180)
        let pupil = CGPoint(x: 0.5, y: 0.5)
        XCTAssertNil(LookToSpeakLandmarkGeometry.pupilPosition(
            eye: ellipse(width: 40, height: 2), pupil: pupil, faceSize: faceSize
        ))
        XCTAssertNil(LookToSpeakLandmarkGeometry.pupilPosition(
            eye: ellipse(width: 7, height: 6), pupil: pupil, faceSize: faceSize
        ))
        XCTAssertNil(LookToSpeakLandmarkGeometry.pupilPosition(
            eye: ellipse(width: 50, height: 5), pupil: pupil, faceSize: faceSize
        ))
        XCTAssertNil(LookToSpeakLandmarkGeometry.pupilPosition(
            eye: ellipse(width: 40, height: 12), pupil: nil, faceSize: faceSize
        ))
    }

    /// A centered pupil has the same coordinates under head roll; an out-of-eye point is rejected.
    func testReliablePupilUsesAlignedEyeCoordinates() throws {
        let faceSize = CGSize(width: 240, height: 180)
        for angle in [-0.5, 0, 0.5] {
            let position = try XCTUnwrap(LookToSpeakLandmarkGeometry.pupilPosition(
                eye: ellipse(width: 40, height: 12, rotation: angle),
                pupil: CGPoint(x: 0.5, y: 0.5), faceSize: faceSize
            ))
            XCTAssertEqual(position.x, 0.5, accuracy: 0.000001)
            XCTAssertEqual(position.y, 0.5, accuracy: 0.000001)
        }
        XCTAssertNil(LookToSpeakLandmarkGeometry.pupilPosition(
            eye: ellipse(width: 40, height: 12), pupil: CGPoint(x: 0.5, y: 0.9), faceSize: faceSize
        ))
    }

    /// Invalid dimensions or degenerate landmarks cannot create motion from a numerical fallback.
    func testInvalidAndDegenerateGeometryIsRejected() {
        let faceSize = CGSize(width: 240, height: 180)
        for points in [[], [CGPoint.zero], Array(repeating: CGPoint(x: 0.5, y: 0.5), count: 8),
                       [CGPoint(x: CGFloat.nan, y: 0), .zero, .zero, .zero]] {
            XCTAssertNil(LookToSpeakLandmarkGeometry.mouthOpenness(innerLips: points, faceSize: faceSize))
        }
        XCTAssertNil(LookToSpeakLandmarkGeometry.mouthOpenness(
            innerLips: ellipse(width: 60, height: 3), faceSize: .zero
        ))
        XCTAssertNil(LookToSpeakLandmarkGeometry.mouthOpenness(
            innerLips: ellipse(width: 4, height: 1), faceSize: faceSize
        ))
    }

    /// Generates contour points with exact pixel-space geometry and Vision-style local normalization.
    ///
    /// Args:
    ///   width: Ellipse width before rotation, in pixels.
    ///   height: Ellipse height before rotation, in pixels.
    ///   rotation: In-plane rotation in radians.
    ///   scale: Uniform scale multiplier.
    ///   center: Pixel-space center within the fixed 240-by-180 face rectangle.
    /// Returns:
    ///   Sixteen normalized points, with no image or camera dependency.
    private func ellipse(width: CGFloat, height: CGFloat, rotation: CGFloat = 0, scale: CGFloat = 1,
                         center: CGPoint = CGPoint(x: 120, y: 90)) -> [CGPoint] {
        (0..<16).map { index in
            let angle = CGFloat(index) * .pi / 8
            let x = cos(angle) * width * scale / 2
            let y = sin(angle) * height * scale / 2
            return CGPoint(x: (center.x + x * cos(rotation) - y * sin(rotation)) / 240,
                           y: (center.y + x * sin(rotation) + y * cos(rotation)) / 180)
        }
    }
}
