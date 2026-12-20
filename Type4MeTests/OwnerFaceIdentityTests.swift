import CoreGraphics
import XCTest
@testable import Type4Me

final class OwnerFaceIdentityTests: XCTestCase {
    private let ownerBox = CGRect(x: 0.15, y: 0.25, width: 0.25, height: 0.4)
    private let otherBox = CGRect(x: 0.65, y: 0.25, width: 0.25, height: 0.4)

    /// Constructs distinct unit embeddings without loading a model or using a face image.
    private func vector(_ index: Int) -> [Float] {
        var result = [Float](repeating: 0, count: OwnerFaceSettings.dimension)
        result[index] = 1
        return result
    }

    /// Matches the enrolled person independently of detection order and scene population.
    func testMatcherSelectsOwnerInEitherPositionAndRejectsOtherPeople() throws {
        let profile = try OwnerFaceProfile(embeddings: [vector(0), vector(0), vector(0)])
        XCTAssertEqual(OwnerFaceMatcher.match([vector(1), vector(0)], profile: profile), 1)
        XCTAssertEqual(OwnerFaceMatcher.match([vector(0), vector(1)], profile: profile), 0)
        XCTAssertNil(OwnerFaceMatcher.match([vector(1)], profile: profile))
        XCTAssertNil(OwnerFaceMatcher.match([], profile: profile))
        XCTAssertNil(OwnerFaceMatcher.match([vector(0), vector(0)], profile: profile))
    }

    /// Invalid or incompatible templates never authorize a face.
    func testProfileRejectsInvalidVectorsAndUnknownModel() throws {
        XCTAssertThrowsError(try OwnerFaceProfile(embeddings: [[1, 0]]))
        XCTAssertThrowsError(try OwnerFaceProfile(embeddings: [[Float](repeating: 0, count: 128)]))
        XCTAssertThrowsError(try OwnerFaceProfile(embeddings: [vector(0)], modelVersion: "other-model"))
        var invalid = vector(0)
        invalid[4] = .nan
        XCTAssertThrowsError(try OwnerFaceProfile(embeddings: [invalid]))
        let profile = try OwnerFaceProfile(embeddings: [vector(0)])
        let restored = try JSONDecoder().decode(OwnerFaceProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertTrue(restored.isValid)
        XCTAssertEqual(profile, restored)
    }

    /// Enrollment requires separate recent frames of one consistent person.
    func testEnrollmentRejectsMultiplePeopleDuplicatesAndIdentityReplacement() throws {
        var enrollment = OwnerFaceEnrollment()
        for index in 0..<OwnerFaceSettings.enrollmentSampleCount {
            enrollment.consume(vector(0), timestamp: 10 + Double(index) * 0.21, faceCount: 2)
        }
        XCTAssertNil(enrollment.profile)
        enrollment.consume(vector(0), timestamp: 20, faceCount: 1)
        for _ in 0..<20 { enrollment.consume(vector(0), timestamp: 20, faceCount: 1) }
        XCTAssertNil(enrollment.profile)
        for index in 1...12 {
            enrollment.consume(vector(1), timestamp: 20 + Double(index) * 0.21, faceCount: 1)
        }
        XCTAssertNil(enrollment.profile)
        for index in 0..<OwnerFaceSettings.enrollmentSampleCount {
            enrollment.consume(vector(0), timestamp: 25 + Double(index) * 0.21, faceCount: 1)
        }
        XCTAssertNotNil(enrollment.profile)
    }

    func testUnconfirmedStartupSampleCanRecoverOnTheSameContinuousTrack() throws {
        var enrollment = OwnerFaceEnrollment()
        let warmup = vector(0), clear = vector(1)
        XCTAssertEqual(enrollment.consume(warmup, timestamp: 10, faceCount: 1, sourceEpoch: 4), .accepted)
        XCTAssertEqual(enrollment.consume(clear, timestamp: 10.01, faceCount: 1, sourceEpoch: 4), .ignored)
        XCTAssertEqual(enrollment.consume(clear, timestamp: 10.25, faceCount: 1, sourceEpoch: 4),
                       .replacedFirstSample)
        XCTAssertEqual(enrollment.progress, 0)
        for index in 2...7 {
            XCTAssertEqual(enrollment.consume(clear, timestamp: 10 + Double(index) * 0.25,
                                              faceCount: 1, sourceEpoch: 4), .accepted)
        }
        XCTAssertNil(enrollment.profile)
        XCTAssertEqual(enrollment.consume(clear, timestamp: 12, faceCount: 1, sourceEpoch: 4), .accepted)
        let profile = try XCTUnwrap(enrollment.profile)
        XCTAssertEqual(profile.embeddings, Array(repeating: clear, count: OwnerFaceSettings.enrollmentSampleCount))
    }

    func testNewTrackInterruptionOrConfirmedIdentityPreventsReplacingTheFirstSubject() {
        for transition in ["newTrack", "gap", "interruption", "confirmed"] {
            var enrollment = OwnerFaceEnrollment()
            _ = enrollment.consume(vector(0), timestamp: 10, faceCount: 1, sourceEpoch: 4)
            if transition == "interruption" { enrollment.interrupt() }
            if transition == "confirmed" {
                _ = enrollment.consume(vector(0), timestamp: 10.25, faceCount: 1, sourceEpoch: 4)
            }
            let next = transition == "gap" ? 12.0 : 10.5
            let epoch = transition == "newTrack" ? 5 : 4
            for index in 0..<10 {
                XCTAssertEqual(enrollment.consume(vector(1), timestamp: next + Double(index) * 0.25,
                                                  faceCount: 1, sourceEpoch: epoch), .rejectedIdentity, transition)
            }
            XCTAssertNil(enrollment.profile, transition)
        }
    }

    /// A bystander entering or changing order does not invalidate the owner's live track.
    func testTrackKeepsOwnerWhenBystanderEntersAndOrderingChanges() {
        var tracker = OwnerFaceTracker()
        XCTAssertEqual(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10.05), 0)
        let epoch = tracker.epoch
        XCTAssertEqual(tracker.observe([otherBox, ownerBox], timestamp: 10.10), 1)
        XCTAssertEqual(tracker.observe([ownerBox, otherBox], timestamp: 10.18), 0)
        XCTAssertEqual(tracker.epoch, epoch)
    }

    /// Reading the crop box on intervening frames cannot extend tracking or biometric freshness.
    func testVideoFramesBetweenLandmarkChecksCannotRenewTheOwner() {
        var tracker = OwnerFaceTracker()
        XCTAssertFalse(tracker.isCurrent(at: 10))
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10)
        XCTAssertTrue(tracker.isCurrent(at: 10.123))
        XCTAssertFalse(tracker.isCurrent(at: 10.251))
        for i in 1...5 {
            XCTAssertEqual(tracker.observe([ownerBox], timestamp: 10 + Double(i) / 8), 0)
        }
        XCTAssertTrue(tracker.isCurrent(at: 10.68))
        XCTAssertFalse(tracker.isCurrent(at: 10.701))
        tracker.invalidate(now: 10.71)
        XCTAssertFalse(tracker.isCurrent(at: 10.72))
    }

    /// An old recognition result cannot revive evidence after the owner disappeared.
    func testTrackRevokesMissingAmbiguousAndExpiredOwners() {
        var tracker = OwnerFaceTracker()
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10.05)
        let original = tracker.epoch
        XCTAssertNil(tracker.observe([otherBox], timestamp: 10.1))
        XCTAssertGreaterThan(tracker.epoch, original)
        XCTAssertNil(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10.08, now: 10.2))
        XCTAssertNil(tracker.observe([ownerBox], timestamp: 10.25))
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10.3, now: 10.35)
        XCTAssertNil(tracker.observe([ownerBox, ownerBox.offsetBy(dx: 0.01, dy: 0)], timestamp: 10.4))
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 11, now: 11.05)
        XCTAssertNil(tracker.observe([ownerBox], timestamp: 12))
    }

    /// A new identity check is required after a face moves into the previous owner's position.
    func testNegativeIdentityResultRevokesAnOverlappingTrack() {
        var tracker = OwnerFaceTracker()
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10.05)
        tracker.reject(capturedAt: 10.2, now: 10.25)
        XCTAssertNil(tracker.observe([ownerBox], timestamp: 10.3))
        XCTAssertNil(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10.1, now: 10.35))
    }

    func testUnmeasuredSingleTrackedFaceDoesNotRenewOrRevokeItsLease() throws {
        let profile = try OwnerFaceProfile(embeddings: [vector(0)])
        var tracker = OwnerFaceTracker()
        tracker.applyRecognition([(ownerBox, vector(0))], profile: profile, capturedSingleTrackedOwner: false,
                                 currentFaces: [ownerBox], capturedAt: 10, observedAt: 10, now: 10.05)
        for index in 1...6 {
            let time = 10 + Double(index) / 10
            XCTAssertEqual(tracker.observe([ownerBox], timestamp: time), 0)
            tracker.applyRecognition([], profile: profile, capturedSingleTrackedOwner: true,
                                     currentFaces: [ownerBox], capturedAt: time, observedAt: time, now: time + 0.01)
            XCTAssertFalse(tracker.hasRecentMiss(at: time + 0.01))
        }
        let expired = 10 + OwnerFaceSettings.identityLease + 0.01
        XCTAssertNil(tracker.observe([ownerBox], timestamp: expired))
        XCTAssertFalse(tracker.hasRecentMiss(at: expired), "No new identity result has arrived yet")
        tracker.applyRecognition([], profile: profile, capturedSingleTrackedOwner: false,
                                 currentFaces: [ownerBox], capturedAt: expired, observedAt: expired, now: expired)
        XCTAssertNil(tracker.observe([ownerBox], timestamp: expired + 0.01))
        XCTAssertTrue(tracker.hasRecentMiss(at: expired + 0.01))
        XCTAssertFalse(tracker.hasRecentMiss(at: expired + OwnerFaceSettings.maximumResultAge + 0.01))
    }

    func testIdentityMissCannotSurviveReacquisitionOrSourceChange() {
        var tracker = OwnerFaceTracker()
        tracker.reject(capturedAt: 10, now: 10.01)
        XCTAssertFalse(tracker.hasRecentMiss(at: 9.99))
        XCTAssertTrue(tracker.hasRecentMiss(at: 10.02))
        XCTAssertEqual(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10.1, now: 10.11), 0)
        tracker.reject(capturedAt: 10.05, now: 10.12)
        XCTAssertFalse(tracker.hasRecentMiss(at: 10.12))
        tracker.reject(capturedAt: 10.2, now: 10.21)
        tracker.invalidate(now: 10.22)
        XCTAssertFalse(tracker.hasRecentMiss(at: 10.23))
    }

    func testContradictoryIdentityOrAnUnmeasuredMultiFaceSceneRevokesImmediately() throws {
        let profile = try OwnerFaceProfile(embeddings: [vector(0)])
        for faces in [[ownerBox], [ownerBox, otherBox]] {
            var tracker = OwnerFaceTracker()
            _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10)
            XCTAssertEqual(tracker.observe(faces, timestamp: 10.1), 0)
            let candidates = faces.count == 1 ? [(ownerBox, vector(1))] : []
            tracker.applyRecognition(candidates, profile: profile, capturedSingleTrackedOwner: true,
                                     currentFaces: faces, capturedAt: 10.1, observedAt: 10.1, now: 10.15)
            XCTAssertNil(tracker.observe(faces, timestamp: 10.2))
        }
    }

    /// Actor delivery time must not make a later captured camera frame appear out of order.
    func testTrackingUsesCaptureTimeInsteadOfIdentityDeliveryTime() {
        var tracker = OwnerFaceTracker()
        XCTAssertEqual(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10,
                                       observedAt: 10.08, now: 10.15), 0)
        XCTAssertEqual(tracker.observe([ownerBox], timestamp: 10.12), 0)
    }

    /// A freshly recognized owner moving elsewhere must revoke the old occupied rectangle.
    func testFreshPositiveThatCannotAssociateRevokesPreviousTrack() {
        var tracker = OwnerFaceTracker()
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10.05)
        XCTAssertEqual(tracker.observe([ownerBox, otherBox], timestamp: 10.1), 0)
        let before = tracker.epoch
        let movedOwner = CGRect(x: 0.65, y: 0.7, width: 0.25, height: 0.25)
        XCTAssertNil(tracker.confirm(otherBox, candidates: [ownerBox, movedOwner],
                                     capturedAt: 10.15, observedAt: 10.23, now: 10.25))
        XCTAssertGreaterThan(tracker.epoch, before)
        XCTAssertNil(tracker.observe([ownerBox, movedOwner], timestamp: 10.3))
    }

    /// Analysis loss must revoke both pending identity matches and partial enrollment samples.
    func testVisualInterruptionDoesNotReviveEarlierIdentityOrEnrollment() {
        var tracker = OwnerFaceTracker()
        _ = tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10, now: 10.05)
        var enrollment = OwnerFaceEnrollment()
        for index in 0..<4 { enrollment.consume(vector(0), timestamp: 10 + Double(index) * 0.21, faceCount: 1) }
        XCTAssertGreaterThan(enrollment.progress, 0)
        tracker.invalidate(now: 10.8)
        enrollment.interrupt()
        XCTAssertNil(tracker.confirm(ownerBox, candidates: [ownerBox], capturedAt: 10.7, now: 10.9))
        XCTAssertNil(tracker.observe([ownerBox], timestamp: 10.95))
        XCTAssertEqual(enrollment.progress, 0)
        XCTAssertNil(enrollment.profile)
    }

    /// Identity finishing before direction cannot survive face loss, crowds or a new camera source.
    func testCompletedEnrollmentWaitingForPoseIsRevokedOnSourceLoss() throws {
        let profile = try OwnerFaceProfile(embeddings: [vector(0)])
        for interruption in ["missingFace", "newSource", "progressReset"] {
            var handoff = OwnerFaceEnrollmentHandoff()
            handoff.observeSource(epoch: 1, hasSingleUsableFace: true)
            handoff.accept(profile, epoch: 1)
            XCTAssertNotNil(handoff.profile(for: 1))
            switch interruption {
            case "missingFace": handoff.observeSource(epoch: 1, hasSingleUsableFace: false)
            case "newSource": handoff.observeSource(epoch: 2, hasSingleUsableFace: true)
            default: handoff.updateProgress(0, epoch: 1)
            }
            XCTAssertNil(handoff.profile(for: 1))
            handoff.observeSource(epoch: 2, hasSingleUsableFace: true)
            handoff.accept(profile, epoch: 1)
            XCTAssertNil(handoff.profile(for: 2))
            XCTAssertNil(handoff.profile(for: 1))
        }
    }

    /// Camera collection and pending-profile handoff agree on pose and face-quality interruption.
    func testEnrollmentEligibilityRequiresOneFiniteMeasuredPose() {
        let configuration = LookToSpeakSettings.Configuration()
        let valid = LookToSpeakObservation(timestamp: 10, faceCount: 1, confidence: 0.9,
                                           faceHeight: 0.3, yaw: 0, pitch: 0)
        XCTAssertTrue(valid.isUsableForOwnerEnrollment(configuration: configuration))
        var missingPitch = valid
        missingPitch.pitch = nil
        XCTAssertFalse(missingPitch.isUsableForOwnerEnrollment(configuration: configuration))
        var invalidYaw = valid
        invalidYaw.yaw = .nan
        XCTAssertFalse(invalidYaw.isUsableForOwnerEnrollment(configuration: configuration))
        var invalidConfidence = valid
        invalidConfidence.confidence = .infinity
        XCTAssertFalse(invalidConfidence.isUsableForOwnerEnrollment(configuration: configuration))
        let crowd = LookToSpeakObservation(timestamp: 10, faceCount: 2, confidence: 0.9,
                                           faceHeight: 0.3, yaw: 0, pitch: 0)
        XCTAssertFalse(crowd.isUsableForOwnerEnrollment(configuration: configuration))
    }
}
