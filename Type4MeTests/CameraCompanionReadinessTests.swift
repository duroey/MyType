import XCTest
@testable import Type4Me

private extension CameraCompanionPresentationStability {
    mutating func observe(_ state: LookToSpeakState, at now: TimeInterval) -> LookToSpeakIndicatorPresentation {
        let requested = LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false)
        return resolve(requested, visualState: state, now: now)
    }
}

/// Replays readiness flicker and real-frame limitations without opening capture devices.
final class CameraCompanionReadinessTests: XCTestCase {
    /// Unusable model input changes feedback without emitting a false attention-loss control event.
    @MainActor
    func testVisualReadinessDoesNotResetTheAttentionControlState() {
        let monitor = LookToSpeakMonitor(isEnabled: { false })
        var controlEvents: [LookToSpeakState] = []
        var displayEvents: [LookToSpeakState] = []
        monitor.onStateChange = { controlEvents.append($0) }
        monitor.onPresentationChange = { displayEvents.append($0) }
        monitor.publishUnbufferedStateForTesting(.attentive)
        monitor.publishUnbufferedStateForTesting(.attentive)
        XCTAssertEqual(monitor.state, .attentive)
        XCTAssertEqual(monitor.presentationState, .analysisUnavailable)
        XCTAssertEqual(controlEvents, [.attentive])
        XCTAssertEqual(displayEvents, [.analysisUnavailable])
    }

    /// Losing the owner's face reports waiting; an attentive pose still needs usable video.
    @MainActor
    func testUnbufferedOwnerWaitingDoesNotPublishAnalysisFailure() {
        let monitor = LookToSpeakMonitor(isEnabled: { false })
        var controlEvents: [LookToSpeakState] = []
        var displayEvents: [LookToSpeakState] = []
        monitor.onStateChange = { controlEvents.append($0) }
        monitor.onPresentationChange = { displayEvents.append($0) }
        monitor.publishUnbufferedStateForTesting(.waitingForOwner)
        monitor.publishUnbufferedStateForTesting(.attentive)
        XCTAssertEqual(controlEvents, [.waitingForOwner, .attentive])
        XCTAssertEqual(displayEvents, [.waitingForOwner, .analysisUnavailable])
    }

    /// Synchronous stop or permission updates cannot be overwritten by an older display notification.
    @MainActor
    func testReentrantControlChangeCannotRepublishStaleFeedback() {
        let monitor = LookToSpeakMonitor(isEnabled: { false })
        var displayEvents: [LookToSpeakState] = []
        monitor.onStateChange = { [weak monitor] state in
            if state == .attentive { monitor?.publishUnbufferedStateForTesting(.permissionDenied) }
        }
        monitor.onPresentationChange = { displayEvents.append($0) }
        monitor.publishUnbufferedStateForTesting(.attentive)
        XCTAssertEqual(monitor.state, .permissionDenied)
        XCTAssertEqual(monitor.presentationState, .permissionDenied)
        XCTAssertEqual(displayEvents, [.permissionDenied])
    }

    /// The observed subsecond ready/wait pattern must not replay a ready gesture every second.
    func testRepeatedShortReadyBurstsRemainWaiting() {
        var presentation = CameraCompanionPresentationStability()
        for second in 0..<20 {
            let start = 100 + Double(second)
            XCTAssertEqual(presentation.observe(.waitingForAttention, at: start), .waiting)
            XCTAssertEqual(presentation.observe(.attentive, at: start + 0.2), .waiting)
            XCTAssertEqual(presentation.observe(.attentive, at: start + 0.5), .waiting)
            XCTAssertEqual(presentation.observe(.waitingForAttention, at: start + 0.6), .waiting)
            XCTAssertNil(presentation.readinessDeadline)
        }
    }

    /// Repeated layout and heartbeat updates cannot postpone a stable readiness deadline.
    func testSustainedReadyCompletesAtTheOriginalDeadline() throws {
        var presentation = CameraCompanionPresentationStability()
        XCTAssertEqual(presentation.observe(.attentive, at: 100), .waiting)
        let deadline = try XCTUnwrap(presentation.readinessDeadline)
        for tick in 1..<6 {
            XCTAssertEqual(presentation.observe(.attentive, at: 100 + Double(tick) / 10), .waiting)
            XCTAssertEqual(presentation.readinessDeadline, deadline)
        }
        XCTAssertEqual(presentation.observe(.attentive, at: deadline), .ready)
        XCTAssertNil(presentation.readinessDeadline)
        XCTAssertEqual(presentation.observe(.attentive, at: deadline + 1), .ready)
    }

    /// Neither readiness deadline delays recording, opt-out, or an actionable problem.
    func testRecordingAndHardStateChangesNeverWaitForReadiness() throws {
        let immediate: [LookToSpeakIndicatorPresentation] = [
            .preparing, .listening, .thinking, .hidden, .minimal, .paused, .standby,
            .notice(.cameraPermission), .notice(.permissionDenied), .notice(.cameraUnavailable),
            .notice(.calibration), .notice(.speakerUnavailable), .notice(.identityUnavailable),
            .notice(.enrollmentRequired),
        ]
        for state in immediate {
            var presentation = CameraCompanionPresentationStability()
            _ = presentation.observe(.attentive, at: 100)
            let deadline = try XCTUnwrap(presentation.readinessDeadline)
            var confirmed = presentation
            XCTAssertEqual(confirmed.observe(.attentive, at: deadline), .ready)
            XCTAssertEqual(confirmed.observe(.analysisUnavailable, at: deadline + 0.1), .ready)
            XCTAssertEqual(confirmed.resolve(state, visualState: .analysisUnavailable, now: deadline + 0.2), state)
            XCTAssertNil(confirmed.readinessDeadline)
            XCTAssertEqual(presentation.resolve(state, visualState: .attentive, now: 100.1), state)
            XCTAssertNil(presentation.readinessDeadline)
        }
    }

    func testBriefMixedVisualGapsDoNotBlinkOrPostponeLoss() throws {
        var presentation = CameraCompanionPresentationStability()
        _ = presentation.observe(.attentive, at: 100)
        let readyAt = try XCTUnwrap(presentation.readinessDeadline)
        XCTAssertEqual(presentation.observe(.attentive, at: readyAt), .ready)
        for second in 1...5 {
            let start = readyAt + Double(second)
            XCTAssertEqual(presentation.observe(.analysisUnavailable, at: start), .ready)
            let expires = try XCTUnwrap(presentation.readinessDeadline)
            XCTAssertEqual(presentation.observe(.waitingForAttention, at: start + 0.3), .ready)
            XCTAssertEqual(presentation.readinessDeadline, expires)
            XCTAssertEqual(presentation.observe(.attentive, at: start + 0.5), .ready)
            XCTAssertNil(presentation.readinessDeadline)
        }
        XCTAssertEqual(presentation.observe(.waitingForAttention, at: readyAt + 6), .ready)
        let expires = try XCTUnwrap(presentation.readinessDeadline)
        var delayedRecovery = presentation
        XCTAssertEqual(presentation.observe(.analysisUnavailable, at: expires), .notice(.analysisUnavailable))
        XCTAssertNil(presentation.readinessDeadline)
        XCTAssertEqual(delayedRecovery.observe(.attentive, at: expires + 0.1), .waiting)
        XCTAssertGreaterThan(try XCTUnwrap(delayedRecovery.readinessDeadline), expires + 0.1)
    }

    /// A missing or unmatched owner cancels any visual hold and requires fresh confirmation.
    func testLostOwnerRequiresANewFullHold() throws {
        for state in [LookToSpeakState.waitingForFace, .waitingForOwner] {
            var presentation = CameraCompanionPresentationStability()
            _ = presentation.observe(.attentive, at: 100)
            let readyAt = try XCTUnwrap(presentation.readinessDeadline)
            XCTAssertEqual(presentation.observe(.attentive, at: readyAt), .ready)
            XCTAssertEqual(presentation.observe(.waitingForAttention, at: readyAt + 0.1), .ready)
            XCTAssertEqual(presentation.observe(state, at: readyAt + 0.2), .waiting)
            XCTAssertNil(presentation.readinessDeadline)
            XCTAssertEqual(presentation.observe(.attentive, at: readyAt + 0.3), .waiting)
            let next = try XCTUnwrap(presentation.readinessDeadline)
            XCTAssertEqual(next - readyAt - 0.3,
                           CameraCompanionPresentationStability.Configuration.readinessConfirmationDuration,
                           accuracy: 0.000001)
        }
    }

    /// Clock resets and malformed time must never finish an old readiness hold.
    func testInvalidOrBackwardsTimeCannotPublishReady() {
        for time in [Double.nan, .infinity, -1, 99] {
            var presentation = CameraCompanionPresentationStability()
            _ = presentation.observe(.attentive, at: 100)
            XCTAssertEqual(presentation.observe(.attentive, at: time), .waiting)
            XCTAssertNil(presentation.readinessDeadline)
        }
    }

    /// A 5 fps source cannot advertise the fixed 25 fps model input merely because it sees a face.
    func testSlowCameraCannotClaimVisualSpeechReadiness() {
        let slow = (0..<10).map { 100 + Double($0) / 5 }
        let usable = hasVideoWindow(slow, now: slow.last! + 0.01)
        XCTAssertFalse(usable)
        for state in [LookToSpeakState.attentive, .waitingForAttention, .analysisUnavailable] {
            XCTAssertEqual(resolve(state, hasVideoWindow: usable), .analysisUnavailable)
        }
    }

    /// Missing owner crops are expected while waiting for a face, not an analysis failure.
    func testMissingFaceWindowKeepsWaitingGuidance() {
        for state in [LookToSpeakState.waitingForFace, .waitingForOwner] {
            let visible = resolve(state, hasVideoWindow: false)
            XCTAssertEqual(visible, state)
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: visible, preparing: false), .waiting)
            XCTAssertTrue(visible.title(english: false).contains("等待"))
            XCTAssertTrue(visible.title(english: true).contains("Waiting"))
        }
    }

    /// Waiting for the owner must not conceal a separately confirmed model failure.
    func testMissingFaceDoesNotHideActualModelFailures() {
        for state in [LookToSpeakState.waitingForFace, .waitingForOwner] {
            XCTAssertEqual(LookToSpeakReadinessPresentation.resolve(
                state: state, monitoring: true, calibrating: false,
                identityAvailable: false, speakerAvailable: true, hasVideoWindow: false), .identityUnavailable)
            XCTAssertEqual(LookToSpeakReadinessPresentation.resolve(
                state: state, monitoring: true, calibrating: false,
                identityAvailable: true, speakerAvailable: false, hasVideoWindow: false), .speakerUnavailable)
        }
    }

    /// Real 25 fps frames and an attentive face can recover without requiring speech energy first.
    func testUsableVideoPreservesDirectionAndOwnerStates() {
        let frames = (0..<10).map { 100 + Double($0) / 25 }
        let usable = hasVideoWindow(frames, now: frames.last! + 0.01)
        XCTAssertTrue(usable)
        for state in [LookToSpeakState.attentive, .waitingForAttention, .waitingForOwner] {
            XCTAssertEqual(resolve(state, hasVideoWindow: usable), state)
        }
    }

    /// Startup, duplicate frames, and a stopped camera cannot masquerade as a complete recent window.
    func testIncompleteRepeatedAndStaleVideoStayUnavailable() {
        let frames = (0..<10).map { 100 + Double($0) / 25 }
        XCTAssertFalse(hasVideoWindow(Array(frames.prefix(9)), now: 100.4))
        XCTAssertFalse(hasVideoWindow(Array(repeating: 100.36, count: 10), now: 100.4))
        XCTAssertFalse(hasVideoWindow(frames, now: 101))
        XCTAssertFalse(hasVideoWindow(frames, now: 100.3))
        XCTAssertFalse(hasVideoWindow(frames, now: .nan))
    }

    /// Opposite endpoint jitter remains usable at the actual audio grid rather than a shifted latest-frame grid.
    func testVideoReadinessUsesTheActualAudioWindowPhase() {
        let frames = [99.975, 100.04, 100.08, 100.12, 100.16,
                      100.20, 100.24, 100.28, 100.32, 100.385]
        XCTAssertNotNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: frames, windowStartedAt: 100, configuration: ActiveSpeakerTiming.videoSelection))
        XCTAssertTrue(hasVideoWindow(frames, now: 100.4))
    }

    /// Display readiness uses the same per-window clock rate as the inference input selection.
    func testVideoReadinessPreservesTheProjectedClockInterval() {
        let interval = ActiveSpeakerPrediction.frameInterval / 1.003
        let frames = (0..<10).map { 100 + Double($0) * interval }
        let configuration = ActiveSpeakerInputSelection.VideoConfiguration(
            frameCount: ActiveSpeakerTiming.modelWindow.rawValue, frameInterval: interval,
            maximumDeviation: ActiveSpeakerTiming.videoMatchTolerance,
            maximumBufferedFrames: ActiveSpeakerTiming.maximumVideoFrames)
        XCTAssertTrue(ActiveSpeakerInputSelection.hasRecentVideoWindow(
            timestamps: frames, windowStartedAt: 100, now: 100.4,
            maximumAge: ActiveSpeakerTiming.maximumCaptureAge, configuration: configuration))
    }

    /// A usable window survives callback-phase jitter but repeated UI polls cannot extend its capture age.
    func testInputReadinessExpiresFromCaptureTimeAndResetsWithTheSource() {
        let maximumAge = ActiveSpeakerTiming.maximumCaptureAge
        var readiness = ActiveSpeakerInputSelection.VideoReadiness()
        XCTAssertFalse(readiness.isReady(now: 100, maximumAge: maximumAge))
        readiness.observeWindow(endedAt: 100, now: 100.05, maximumAge: maximumAge)
        XCTAssertTrue(readiness.isReady(now: 100.2, maximumAge: maximumAge))
        XCTAssertTrue(readiness.isReady(now: 100.4, maximumAge: maximumAge))
        readiness.observeWindow(endedAt: 100, now: 100.44, maximumAge: maximumAge)
        XCTAssertFalse(readiness.isReady(now: 100.46, maximumAge: maximumAge))
        readiness.observeWindow(endedAt: 100.5, now: 100.55, maximumAge: maximumAge)
        XCTAssertTrue(readiness.isReady(now: 100.6, maximumAge: maximumAge))
        readiness = ActiveSpeakerInputSelection.VideoReadiness()
        XCTAssertFalse(readiness.isReady(now: 100.6, maximumAge: maximumAge))
    }

    /// Connection, permission, enrollment and model errors remain specific when video is absent.
    func testSpecificErrorsAndCalibrationKeepTheirMeaning() {
        for state in [LookToSpeakState.disabled, .requestingPermission, .permissionDenied,
                      .cameraUnavailable, .calibrating, .enrollmentRequired,
                      .identityUnavailable, .speakerUnavailable] {
            XCTAssertEqual(resolve(state, hasVideoWindow: false), state)
        }
        XCTAssertEqual(LookToSpeakReadinessPresentation.resolve(
            state: .attentive, monitoring: true, calibrating: true,
            identityAvailable: nil, speakerAvailable: nil, hasVideoWindow: false), .attentive)
        XCTAssertEqual(LookToSpeakReadinessPresentation.resolve(
            state: .attentive, monitoring: true, calibrating: false,
            identityAvailable: false, speakerAvailable: true, hasVideoWindow: true), .identityUnavailable)
        XCTAssertEqual(LookToSpeakReadinessPresentation.resolve(
            state: .attentive, monitoring: true, calibrating: false,
            identityAvailable: true, speakerAvailable: false, hasVideoWindow: true), .speakerUnavailable)
    }

    /// Both display languages explain unusable visual input and preserve the manual recording route.
    func testUnavailableGuidanceChangesLanguageWithoutRestart() {
        let notice = LookToSpeakIndicatorNotice.analysisUnavailable
        XCTAssertTrue(notice.message(language: .zh).contains("录音快捷键"))
        XCTAssertTrue(notice.message(language: .en).contains("recording shortcut"))
        XCTAssertEqual(notice.message(language: .zh), notice.message(language: .zh))
        XCTAssertNotEqual(LookToSpeakState.analysisUnavailable.title(english: false),
                          LookToSpeakState.analysisUnavailable.title(english: true))
    }

    /// Supplies the actual production tensor shape and age limit, without model inference.
    private func hasVideoWindow(_ timestamps: [TimeInterval], now: TimeInterval) -> Bool {
        ActiveSpeakerInputSelection.hasRecentVideoWindow(
            timestamps: timestamps, windowStartedAt: 100,
            now: now, maximumAge: ActiveSpeakerTiming.maximumCaptureAge,
            configuration: ActiveSpeakerTiming.videoSelection
        )
    }

    /// Resolves normal monitoring with both models available and explicit input readiness.
    private func resolve(_ state: LookToSpeakState, hasVideoWindow: Bool) -> LookToSpeakState {
        LookToSpeakReadinessPresentation.resolve(
            state: state, monitoring: true, calibrating: false,
            identityAvailable: true, speakerAvailable: true, hasVideoWindow: hasVideoWindow
        )
    }
}
