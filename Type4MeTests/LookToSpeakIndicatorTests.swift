import XCTest
@testable import Type4Me

final class LookToSpeakIndicatorTests: XCTestCase {
    private let states: [LookToSpeakState] = [
        .disabled, .requestingPermission, .permissionDenied, .cameraUnavailable,
        .calibrating, .waitingForFace, .waitingForAttention, .attentive, .analysisUnavailable,
    ]

    /// Keeps the enabled feature discoverable before attention is acquired.
    func testStandbyAndWaitingRetainAVisibleStatusSurface() {
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: .disabled, preparing: false), .standby)
        for state in [LookToSpeakState.waitingForFace, .waitingForAttention] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false), .waiting)
        }
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: .attentive, preparing: false), .ready)
    }

    /// Keeps a quiet full-size resting pose while Look is off and no audio work is active.
    func testLookOffRestsWithoutHidingActualRecordingOrProcessing() {
        for state in states {
            for preparing in [false, true] {
                let presentation = LookToSpeakIndicatorPresentation.resolve(
                    state: state, preparing: preparing, paused: true, lookEnabled: false,
                    recording: false, processing: false
                )
                XCTAssertEqual(presentation, .minimal)
                XCTAssertFalse(presentation.permitsIdleMotion(compact: false, reduceMotion: false))
                XCTAssertFalse(presentation.permitsIdleMotion(compact: true, reduceMotion: false))
                XCTAssertFalse(presentation.permitsIdleMotion(compact: false, reduceMotion: true))
            }
        }
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .disabled, preparing: false, lookEnabled: false, recording: true), .listening)
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .disabled, preparing: false, lookEnabled: false, processing: true), .thinking)
    }

    /// Gives actual recording and processing precedence over camera readiness.
    func testSharedSessionPhasesUseListeningAndThinkingExpressions() {
        for state in states {
            XCTAssertEqual(
                LookToSpeakIndicatorPresentation.resolve(
                    state: state, preparing: true, paused: true, recording: true, processing: true
                ),
                .listening
            )
            XCTAssertEqual(
                LookToSpeakIndicatorPresentation.resolve(
                    state: state, preparing: true, paused: true, processing: true
                ),
                .thinking
            )
        }
    }

    /// Prevents stale camera readiness from claiming an unfinished audio start.
    func testPendingPreparationOverridesEveryVisualGateState() {
        for state in states {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: true), .preparing)
        }
    }

    /// Keeps the relaxed paused face visible without claiming recording readiness.
    func testPausedFocusNeverReportsCameraReadiness() {
        for state in states {
            XCTAssertEqual(
                LookToSpeakIndicatorPresentation.resolve(state: state, preparing: true, paused: true),
                .paused
            )
        }
        XCTAssertTrue(LookToSpeakIndicatorPresentation.paused.permitsIdleMotion(compact: false, reduceMotion: false))
    }

    /// Retains each visual gate's guidance without requiring a visible text bubble.
    func testNoticeExpressionsRetainTheirCameraGuidance() {
        let expectations: [(LookToSpeakState, LookToSpeakIndicatorNotice)] = [
            (.requestingPermission, .cameraPermission), (.permissionDenied, .permissionDenied),
            (.cameraUnavailable, .cameraUnavailable), (.calibrating, .calibration),
            (.analysisUnavailable, .analysisUnavailable),
        ]
        for (state, notice) in expectations {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false), .notice(notice))
        }
    }

    func testOnlyReadinessRecordingAndActionableNoticesShowMarks() {
        XCTAssertEqual(LookToSpeakIndicatorPresentation.ready.visualCue(), .ready)
        XCTAssertEqual(LookToSpeakIndicatorPresentation.listening.visualCue(), .listening)
        for presentation in [LookToSpeakIndicatorPresentation.hidden, .minimal, .standby, .paused, .waiting,
                             .preparing, .thinking, .notice(.calibration), .notice(.analysisUnavailable)] {
            XCTAssertEqual(presentation.visualCue(), .face)
        }
        for notice in [LookToSpeakIndicatorNotice.cameraPermission, .permissionDenied, .cameraUnavailable,
                       .speakerUnavailable, .enrollmentRequired, .identityUnavailable] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.notice(notice).visualCue(), .attention)
        }
    }

    func testConfirmedGazeRemainsVisibleThroughRecordingHandoff() {
        for (phase, verified, expected) in [
            (LookToSpeakIndicatorPresentation.ready, true, LookToSpeakIndicatorCue.ready),
            (.preparing, true, .ready), (.listening, true, .listening),
            (.preparing, false, .face), (.waiting, false, .face), (.hidden, true, .face),
        ] {
            XCTAssertEqual(phase.visualCue(gazeVerified: verified), expected)
        }
    }

    func testRoutineActivityKeepsTheFaceOrReadyCheckAndRequestsShareOneMark() {
        for signal in [CompanionSignal.recovering, .running, .waiting, .success, .completed, .interrupted, .idle, .unknown] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.standby.visualCue(signal: signal), .face)
            XCTAssertEqual(LookToSpeakIndicatorPresentation.ready.visualCue(signal: signal), .ready)
        }
        for signal in [CompanionSignal.input, .approval, .failure, .agentFailure, .warning] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.standby.visualCue(signal: signal), .attention)
        }
        for agent in [CompanionActivity.Agent.input, .approval, .failed] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.ready.visualCue(signal: .completed, agent: agent), .attention)
            XCTAssertEqual(LookToSpeakIndicatorPresentation.listening.visualCue(signal: .warning, agent: agent), .listening)
            XCTAssertEqual(LookToSpeakIndicatorPresentation.hidden.visualCue(signal: .warning, agent: agent), .face)
        }
    }

    /// Prevents motion in compact menu space and immediately respects reduced motion.
    func testIdleMotionRequiresAnExpandedFaceAndMotionPermission() {
        let faces: [LookToSpeakIndicatorPresentation] = [
            .standby, .paused, .waiting, .preparing, .ready, .thinking, .notice(.calibration),
        ]
        for presentation in faces {
            XCTAssertTrue(presentation.permitsIdleMotion(compact: false, reduceMotion: false))
            XCTAssertFalse(presentation.permitsIdleMotion(compact: true, reduceMotion: false))
            XCTAssertFalse(presentation.permitsIdleMotion(compact: false, reduceMotion: true))
            XCTAssertFalse(presentation.permitsIdleMotion(compact: true, reduceMotion: true))
        }
        XCTAssertFalse(LookToSpeakIndicatorPresentation.hidden.permitsIdleMotion(compact: false, reduceMotion: false))
        XCTAssertFalse(LookToSpeakIndicatorPresentation.listening.permitsIdleMotion(compact: false, reduceMotion: false))
        XCTAssertFalse(LookToSpeakIndicatorPresentation.notice(.cameraUnavailable).permitsIdleMotion(compact: false, reduceMotion: false))
    }

    /// Requires both languages for all expressions and corner-mark notices.
    func testAccessibleCopyChangesWithTheSuppliedLanguage() {
        let notices: [LookToSpeakIndicatorNotice] = [
            .cameraPermission, .permissionDenied, .cameraUnavailable, .calibration, .analysisUnavailable,
            .speakerUnavailable, .enrollmentRequired, .identityUnavailable,
        ]
        for notice in notices {
            XCTAssertFalse(notice.message(language: .zh).isEmpty)
            XCTAssertFalse(notice.message(language: .en).isEmpty)
            XCTAssertNotEqual(notice.message(language: .zh), notice.message(language: .en))
        }
        let presentations: [LookToSpeakIndicatorPresentation] = [
            .minimal, .standby, .paused, .waiting, .preparing, .ready, .listening, .thinking,
        ] + notices.map { .notice($0) }
        for presentation in presentations {
            let chinese = presentation.accessibilityLabel(language: .zh)
            let english = presentation.accessibilityLabel(language: .en)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
            XCTAssertEqual(chinese, presentation.accessibilityLabel(language: .zh))
        }
        XCTAssertEqual(LookToSpeakIndicatorPresentation.hidden.accessibilityLabel(language: .zh), "")
        XCTAssertEqual(LookToSpeakIndicatorPresentation.hidden.accessibilityLabel(language: .en), "")
    }
}
