import XCTest
@testable import Type4Me

final class EscapeAbortActionTests: XCTestCase {
    func testFocusWaitingEscapePausesFocusWakeup() {
        XCTAssertEqual(
            EscapeAbortAction.action(for: .focusWaiting),
            .pauseFocusWakeupWaiting
        )
    }

    func testRecordingEscapeCancelsActiveSession() {
        XCTAssertEqual(
            EscapeAbortAction.action(for: .recording),
            .cancelActiveSession
        )
    }

    func testHiddenEscapePassesThrough() {
        XCTAssertEqual(
            EscapeAbortAction.action(for: .hidden),
            .passThrough
        )
    }

    /// Ordinary shortcut dictation inherits automatic ending when Auto Focus is enabled.
    func testEnabledFocusWakeupAutoStopsHotkeyRecording() {
        XCTAssertTrue(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: true))
    }

    func testDisabledFocusWakeupKeepsManualHotkeyPipelineWithoutEndRMS() {
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: false))
    }

    /// Caller overrides cannot bypass the Auto Focus setting for ordinary shortcut starts.
    func testOrdinaryShortcutUsesAutoFocusSettingForEveryOverride() {
        let overrides: [Bool?] = [nil, false, true]
        for enabled in [false, true] {
            for configuredOverride in overrides {
                XCTAssertEqual(RMSGatePolicy.usesEndGateForPipelineStart(
                    source: .hotkey, focusWakeupEnabled: enabled, autoStopOnSilenceOverride: configuredOverride
                ), enabled)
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
