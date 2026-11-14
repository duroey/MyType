import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class LookToSpeakCalibrationTests: XCTestCase {
    /// An ineffective parent or child preference never starts camera-only calibration.
    func testDisabledRuntimeRejectsMonitorAndManualCalibrationWithoutCapture() {
        let monitor = LookToSpeakMonitor(isEnabled: { false })
        monitor.start()
        XCTAssertEqual(monitor.state, .disabled)
        XCTAssertFalse(monitor.isCalibrating)

        monitor.recalibrate()
        XCTAssertEqual(monitor.state, .disabled)
        XCTAssertFalse(monitor.isCalibrating)
    }

    /// Missing camera frames cannot leave an accepted attempt running indefinitely.
    func testNoFramesReachTheFixedDeadline() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        XCTAssertEqual(session.state, .calibrating(progress: 0, guidance: .startingCamera))
        session.update(progress: 0, guidance: .startingCamera, hasReference: false, now: 111.9)
        XCTAssertTrue(session.isRunning)
        session.update(progress: 0, guidance: .startingCamera, hasReference: false, now: 112)
        XCTAssertEqual(session.state, .failed(.timedOut(.startingCamera)))
        XCTAssertFalse(session.isRunning)
        XCTAssertNil(session.startedAt)
    }

    /// Blocked capture and identity enrollment share the same bounded attempt.
    func testBlockedCaptureStagesStillReachTheDeadline() {
        for guidance in [LookToSpeakCalibrationGuidance.oneFace, .holdStill, .betterLighting, .rememberingFace] {
            var session = LookToSpeakCalibrationSession()
            session.begin(now: 100, timeout: 12)
            session.update(progress: 0, guidance: guidance, hasReference: false, now: 105)
            XCTAssertEqual(session.state, .calibrating(progress: 0, guidance: guidance))
            session.update(progress: 0, guidance: guidance, hasReference: false, now: 112)
            XCTAssertEqual(session.state, .failed(.timedOut(guidance)))
            XCTAssertNil(session.startedAt)
        }
    }

    /// Repeated requests preserve progress, the accepted start time and the first deadline.
    func testRepeatedBeginDoesNotRestartOrExtendAnAttempt() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        session.update(progress: 0.4, guidance: .holdStill, hasReference: false, now: 103)
        let inProgress = session.state
        session.begin(now: 110, timeout: 120)
        XCTAssertEqual(session.state, inProgress)
        XCTAssertEqual(session.startedAt, 100)
        session.update(progress: 0.8, guidance: .holdStill, hasReference: false, now: 112)
        XCTAssertEqual(session.state, .failed(.timedOut(.holdStill)))
    }

    /// The deadline wins over a reference delivered at or after the time limit.
    func testTimeoutCannotBeReplacedByALateSuccess() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        session.update(progress: 1, guidance: .holdStill, hasReference: true, now: 112)
        let expired = session.state
        XCTAssertEqual(expired, .failed(.timedOut(.holdStill)))
        session.update(progress: 1, guidance: .holdStill, hasReference: true, now: 113)
        XCTAssertEqual(session.state, expired)
        XCTAssertNil(session.startedAt)
    }

    /// Cancellation affects only a running request and ignores its later observations.
    func testCancellationCannotBeReplacedByALateSuccess() {
        var session = LookToSpeakCalibrationSession()
        session.cancel()
        XCTAssertEqual(session.state, .notCalibrated)
        session.begin(now: 100, timeout: 12)
        session.cancel()
        XCTAssertEqual(session.state, .cancelled)
        XCTAssertNil(session.startedAt)
        session.update(progress: 1, guidance: .holdStill, hasReference: true, now: 101)
        XCTAssertEqual(session.state, .cancelled)
        session.cancel()
        XCTAssertEqual(session.state, .cancelled)
    }

    /// Completed calibration survives ordinary monitor stops and nonrunning updates.
    func testOrdinaryStandbyDoesNotClearTheCalibrationResult() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        session.update(progress: 0.8, guidance: .holdStill, hasReference: true, now: 101)
        XCTAssertEqual(session.state, .calibrated)
        XCTAssertFalse(session.isRunning)
        XCTAssertNil(session.startedAt)
        XCTAssertNil(session.state.progress)
        session.cancel()
        session.update(progress: 0, guidance: .startingCamera, hasReference: false, now: 120)
        XCTAssertEqual(session.state, .calibrated)
        session.reset()
        XCTAssertEqual(session.state, .notCalibrated)
    }

    /// Display progress remains bounded and cannot substitute for an actual pose reference.
    func testProgressDoesNotDeclareSuccess() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        session.update(progress: -1, guidance: .holdStill, hasReference: false, now: 101)
        XCTAssertEqual(session.state.progress, 0)
        session.update(progress: 2, guidance: .holdStill, hasReference: false, now: 102)
        XCTAssertEqual(session.state.progress, 1)
        XCTAssertTrue(session.isRunning)
        session.update(progress: 0.2, guidance: .oneFace, hasReference: false, now: 103)
        XCTAssertEqual(session.state.progress, 0.2)
        session.update(progress: 0.2, guidance: .holdStill, hasReference: true, now: 104)
        XCTAssertEqual(session.state, .calibrated)
    }

    /// Invalid monotonic boundaries fail explicitly instead of creating immortal requests.
    func testInvalidTimingAndNonfiniteProgressFailClosed() {
        let invalidStarts: [(now: TimeInterval, timeout: TimeInterval)] = [
            (.nan, 12), (.infinity, 12), (-1, 12), (100, .nan),
            (100, .infinity), (100, 0), (100, -1),
            (.greatestFiniteMagnitude, .greatestFiniteMagnitude),
        ]
        for input in invalidStarts {
            var session = LookToSpeakCalibrationSession()
            session.begin(now: input.now, timeout: input.timeout)
            XCTAssertEqual(session.state, .failed(.analysisUnavailable))
            XCTAssertNil(session.startedAt)
            XCTAssertFalse(session.isRunning)
        }
        for now in [TimeInterval.nan, .infinity, 99] {
            var session = LookToSpeakCalibrationSession()
            session.begin(now: 100, timeout: 12)
            session.update(progress: 0, guidance: .holdStill, hasReference: false, now: now)
            XCTAssertEqual(session.state, .failed(.analysisUnavailable))
            XCTAssertNil(session.startedAt)
        }
        for progress in [Double.nan, .infinity, -Double.infinity] {
            var session = LookToSpeakCalibrationSession()
            session.begin(now: 100, timeout: 12)
            session.update(progress: progress, guidance: .holdStill, hasReference: false, now: 101)
            XCTAssertEqual(session.state, .failed(.analysisUnavailable))
            XCTAssertNil(session.startedAt)
        }
    }

    /// Refusals clear request timing, and an explicit retry receives a new deadline.
    func testFailureAndResetReleaseThePreviousAttempt() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        session.fail(.cameraUnavailable)
        XCTAssertEqual(session.state, .failed(.cameraUnavailable))
        XCTAssertNil(session.startedAt)
        session.begin(now: 200, timeout: 12)
        XCTAssertEqual(session.startedAt, 200)
        session.update(progress: 1, guidance: .holdStill, hasReference: true, now: 201)
        XCTAssertEqual(session.state, .calibrated)
        session.reset()
        XCTAssertEqual(session.state, .notCalibrated)
        XCTAssertNil(session.startedAt)
    }

    /// Automatic calibration can record a result while leaving an explicit attempt in control.
    func testAutomaticCalibrationDoesNotOverrideARunningAttempt() {
        var session = LookToSpeakCalibrationSession()
        session.recordAutomaticCalibration()
        XCTAssertEqual(session.state, .calibrated)
        session.begin(now: 100, timeout: 12)
        session.update(progress: 0.4, guidance: .holdStill, hasReference: false, now: 101)
        let manual = session.state
        session.recordAutomaticCalibration()
        XCTAssertEqual(session.state, manual)
        XCTAssertEqual(session.startedAt, 100)
    }

    /// Closing a settings presentation does not itself cancel a request or reset its clock.
    func testAcceptedCalibrationCanFinishAfterSettingsPresentationIsRecreated() {
        var session = LookToSpeakCalibrationSession()
        session.begin(now: 100, timeout: 12)
        let firstPresentation = session.state
        session.update(progress: 0.5, guidance: .holdStill, hasReference: false, now: 105)
        let reopenedPresentation = session.state
        XCTAssertTrue(firstPresentation.isRunning)
        XCTAssertTrue(reopenedPresentation.isRunning)
        XCTAssertEqual(session.startedAt, 100)
        session.update(progress: 1, guidance: .holdStill, hasReference: true, now: 106)
        XCTAssertEqual(session.state, .calibrated)
        XCTAssertNil(session.startedAt)
    }

    /// Every stage and terminal result renders fresh Chinese and English copy from semantic state.
    func testEveryStateRendersBothLanguagesWithoutMutatingItsMeaning() {
        let guidances: [LookToSpeakCalibrationGuidance] = [
            .startingCamera, .holdStill, .oneFace, .betterLighting, .rememberingFace,
        ]
        let failures: [LookToSpeakCalibrationFailure] = [
            .permissionRequired, .cameraUnavailable, .recordingInProgress, .analysisUnavailable,
        ] + guidances.map { .timedOut($0) }
        var states: [LookToSpeakCalibrationState] = [.notCalibrated, .calibrated, .cancelled]
        states += guidances.map { .calibrating(progress: 0.5, guidance: $0) }
        states += failures.map { .failed($0) }
        for state in states {
            let chinese = [state.title(english: false), state.help(english: false), state.buttonTitle(english: false)]
            let english = [state.title(english: true), state.help(english: true), state.buttonTitle(english: true)]
            XCTAssertFalse(state.symbolName.isEmpty)
            for index in chinese.indices {
                XCTAssertFalse(chinese[index].isEmpty)
                XCTAssertFalse(english[index].isEmpty)
                XCTAssertNotEqual(chinese[index], english[index])
            }
            XCTAssertEqual(chinese, [state.title(english: false), state.help(english: false), state.buttonTitle(english: false)])
        }
    }

    /// Settings reconstruction retains the app-owned result; a fresh app owner starts uncalibrated.
    func testAppStateRetainsResultAcrossStandbyAndChineseEnglishChineseRendering() {
        let makeState = makeAppStateFactory()
        let appState = makeState()
        appState.lookToSpeakCalibration = .calibrated
        appState.lookToSpeakState = .attentive
        let original = appState.lookToSpeakCalibration
        let chinese = original.title(english: false)
        for english in [false, true, false] {
            let visibleState = appState.lookToSpeakCalibration
            XCTAssertEqual(visibleState.title(english: english), english ? "Calibration complete" : chinese)
            XCTAssertFalse(visibleState.help(english: english).isEmpty)
            XCTAssertEqual(appState.lookToSpeakCalibration, original)
        }
        appState.lookToSpeakState = .disabled
        XCTAssertEqual(appState.lookToSpeakCalibration, .calibrated)
        XCTAssertEqual(appState.lookToSpeakCalibration.title(english: false), chinese)
        let freshAppState = makeState()
        XCTAssertEqual(freshAppState.lookToSpeakCalibration, .notCalibrated)
        XCTAssertEqual(appState.lookToSpeakCalibration, .calibrated)
    }

    /// Creates app owners sharing isolated persistent preferences without opening hardware.
    ///
    /// Returns:
    ///   A factory whose fresh owners do not restore in-memory calibration outcomes.
    private func makeAppStateFactory() -> @MainActor () -> AppState {
        let suiteName = "Type4MeTests.LookToSpeakCalibration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let modesURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("look-to-speak-calibration-\(UUID().uuidString).json")
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: modesURL)
        }
        return {
            AppState(modeStorage: ModeStorage(fileURL: modesURL, userDefaults: defaults), userDefaults: defaults)
        }
    }
}
