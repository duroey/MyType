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

    /// Keeps a shortcut recording under explicit user control even when automatic wakeup is enabled.
    func testEnabledFocusWakeupDoesNotAutoStopHotkeyRecording() {
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: true))
    }

    func testDisabledFocusWakeupKeepsManualHotkeyPipelineWithoutEndRMS() {
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: false))
    }

    /// Prevents global settings and caller overrides from changing shortcut stop ownership.
    func testShortcutOverridesNeverEnableAutomaticStopping() {
        let overrides: [Bool?] = [nil, false, true]
        for source in [RecordingStartSource.hotkey, .reviseHotkey] {
            for enabled in [false, true] {
                for configuredOverride in overrides {
                    XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(
                        source: source, focusWakeupEnabled: enabled, autoStopOnSilenceOverride: configuredOverride
                    ))
                }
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
