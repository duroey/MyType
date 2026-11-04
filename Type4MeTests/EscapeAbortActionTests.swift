import XCTest
@testable import Type4Me

final class EscapeAbortActionTests: XCTestCase {
    /// Escape in automatic-listening standby belongs to the current application.
    func testFocusWaitingEscapePassesThrough() {
        XCTAssertEqual(EscapeAbortAction.action(for: .focusWaiting), .passThrough)
    }

    /// Already-triggered capture and processing retain their existing cancellation policy.
    func testRecordingEscapeCancelsActiveSession() {
        for phase in [FloatingBarPhase.preparing, .recording, .processing] {
            XCTAssertEqual(EscapeAbortAction.action(for: phase), .cancelActiveSession)
        }
    }

    /// Idle, result and recovery phases retain the application's existing pass-through behavior.
    func testHiddenEscapePassesThrough() {
        for phase in [FloatingBarPhase.hidden, .done, .error, .recovering] {
            XCTAssertEqual(EscapeAbortAction.action(for: phase), .passThrough)
        }
    }

    /// Ordinary shortcut dictation keeps manual ending even when Auto Focus is enabled.
    func testEnabledFocusWakeupKeepsHotkeyRecordingManual() {
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: true))
    }

    func testDisabledFocusWakeupKeepsManualHotkeyPipelineWithoutEndRMS() {
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: false))
    }

    /// Neither Auto Focus nor a caller override can enable silence ending for a shortcut.
    func testOrdinaryShortcutRemainsManualForEverySettingAndOverride() {
        let overrides: [Bool?] = [nil, false, true]
        for enabled in [false, true] {
            for configuredOverride in overrides {
                XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(
                    source: .hotkey, focusWakeupEnabled: enabled, autoStopOnSilenceOverride: configuredOverride
                ))
            }
        }
    }

    /// Voice Revise retains its separate manual-stop workflow.
    func testReviseShortcutRemainsManualForEverySettingAndOverride() {
        for enabled in [false, true] {
            for configuredOverride: Bool? in [nil, false, true] {
                XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(
                    source: .reviseHotkey, focusWakeupEnabled: enabled,
                    autoStopOnSilenceOverride: configuredOverride
                ))
            }
        }
    }

    /// Preserves the configured behavior of automatic, menu, and URL starts.
    func testNonShortcutSourcesKeepConfiguredEndGateBehavior() {
        for source in [RecordingStartSource.focusWakeup, .menuBar, .reviseMenuBar, .urlScheme] {
            for enabled in [false, true] {
                XCTAssertEqual(RMSGatePolicy.usesEndGateForPipelineStart(
                    source: source, focusWakeupEnabled: enabled
                ), enabled)
                for configuredOverride in [false, true] {
                    XCTAssertEqual(RMSGatePolicy.usesEndGateForPipelineStart(
                        source: source, focusWakeupEnabled: enabled, autoStopOnSilenceOverride: configuredOverride
                    ), configuredOverride)
                }
            }
        }
    }
}
