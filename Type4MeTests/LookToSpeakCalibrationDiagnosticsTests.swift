import XCTest
@testable import Type4Me

final class LookToSpeakCalibrationDiagnosticsTests: XCTestCase {
    /// A completed identity batch contributes failures without replacing camera-owned totals.
    func testIdentityBatchMergesOnlyItsLocalFailureCounters() {
        var diagnostics = LookToSpeakCalibrationDiagnostics(generation: 4)
        diagnostics.analyzedFrames = 20
        diagnostics.singleUsableFaceFrames = 18
        diagnostics.identityRequests = 8
        diagnostics.merge(.init(alignment: 2, encoding: 3, model: 1), generation: 4)

        XCTAssertEqual(diagnostics.analyzedFrames, 20)
        XCTAssertEqual(diagnostics.singleUsableFaceFrames, 18)
        XCTAssertEqual(diagnostics.identityRequests, 8)
        XCTAssertEqual(diagnostics.alignmentFailures, 2)
        XCTAssertEqual(diagnostics.encodingFailures, 3)
        XCTAssertEqual(diagnostics.modelFailures, 1)
    }

    /// A late result from the previous camera lease cannot contaminate a newer calibration.
    func testOldGenerationCannotMutateOrDescribeCurrentAttempt() {
        var diagnostics = LookToSpeakCalibrationDiagnostics(generation: 5)
        let before = diagnostics
        diagnostics.merge(.init(alignment: 3, encoding: 2, model: 1), generation: 4)

        XCTAssertEqual(diagnostics, before)
        XCTAssertEqual(diagnostics.logFields(for: 4), "captureSummaryAvailable=false")
        XCTAssertEqual(
            LookToSpeakCalibrationDiagnostics(generation: nil).logFields(for: 5),
            "captureSummaryAvailable=false"
        )
    }

    /// A terminal value remains attached to its old attempt while the next attempt starts fresh.
    func testTerminalSnapshotDoesNotFollowLaterAttemptState() {
        var live = LookToSpeakCalibrationDiagnostics(generation: 6)
        live.analyzedFrames = 24
        live.associationFailures = 2
        live.identityInFlightAtStop = true
        let terminal = live
        live = LookToSpeakCalibrationDiagnostics(generation: 7)
        live.merge(.init(alignment: 1), generation: 7)

        XCTAssertEqual(terminal.analyzedFrames, 24)
        XCTAssertEqual(terminal.associationFailures, 2)
        XCTAssertTrue(terminal.identityInFlightAtStop)
        XCTAssertEqual(terminal.alignmentFailures, 0)
        XCTAssertEqual(live.analyzedFrames, 0)
        XCTAssertEqual(live.associationFailures, 0)
        XCTAssertEqual(live.alignmentFailures, 1)
        XCTAssertTrue(terminal.logFields(for: 6).contains("identityInFlight=true"))
        XCTAssertEqual(terminal.logFields(for: 7), "captureSummaryAvailable=false")
    }
}
