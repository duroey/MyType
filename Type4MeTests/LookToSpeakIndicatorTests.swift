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

    /// Readiness and capture each get one finite enlargement even as the owner republishes state.
    func testAttentionExpansionIsNotRenewedByRepeatedUpdates() throws {
        let ready = LookToSpeakIndicatorPresentation.ready
        let listening = LookToSpeakIndicatorPresentation.listening
        let first = try XCTUnwrap(ready.expansionDeadline(after: .waiting, existing: nil, now: 10))
        XCTAssertEqual(first, 11.6, accuracy: 0.001)
        XCTAssertEqual(ready.expansionDeadline(after: ready, existing: first, now: 11), first)
        XCTAssertNil(ready.expansionDeadline(after: ready, existing: first, now: first))
        XCTAssertNil(ready.expansionDeadline(after: ready, existing: nil, now: 12))
        let second = try XCTUnwrap(listening.expansionDeadline(after: ready, existing: first, now: 11))
        XCTAssertEqual(second, 12.6, accuracy: 0.001)
        XCTAssertNil(LookToSpeakIndicatorPresentation.thinking.expansionDeadline(after: listening, existing: second, now: 11.1))
        XCTAssertNil(LookToSpeakIndicatorPresentation.hidden.expansionDeadline(after: ready, existing: first, now: 11))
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

    /// Separates capture from camera notices by shape, including reduced menu space.
    func testOnlyActualCaptureUsesTheWaveformAndTransientNoticesKeepTheFace() {
        XCTAssertEqual(LookToSpeakIndicatorPresentation.listening.visualCue, .listening)
        for presentation in [LookToSpeakIndicatorPresentation.ready, .waiting, .preparing, .thinking,
                             .minimal, .notice(.calibration), .notice(.analysisUnavailable)] {
            XCTAssertEqual(presentation.visualCue, .face)
        }
        for notice in [LookToSpeakIndicatorNotice.cameraPermission, .permissionDenied, .cameraUnavailable] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.notice(notice).visualCue, .attention)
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
