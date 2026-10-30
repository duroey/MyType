import XCTest
@testable import Type4Me

@MainActor
final class PermissionGuideModelTests: XCTestCase {
    /// Uses fixed grants so a real machine's Accessibility state cannot skip the assertion.
    func testNeedsRestartDetectionWhenHotkeyProbeFails() {
        let state = PermissionProbeState()
        let model = makeModel(state)
        model.hotkeyProbe = { false }
        model.refresh()
        XCTAssertTrue(model.needsRestart)
    }

    /// Treats a ready event tap and keyboard-event sender as usable without a restart.
    func testNeedsRestartFalseWhenHotkeyProbeSucceeds() {
        let state = PermissionProbeState()
        let model = makeModel(state)
        model.hotkeyProbe = { true }
        model.refresh()
        XCTAssertFalse(model.needsRestart)
    }

    /// Requires a restart when keyboard events remain blocked even though hotkeys work.
    func testNeedsRestartWhenEventPostingIsNotReady() {
        let state = PermissionProbeState()
        state.status.canPostEvents = false
        let model = makeModel(state)
        model.hotkeyProbe = { true }
        model.refresh()
        XCTAssertTrue(model.accessibilityGranted)
        XCTAssertTrue(model.needsRestart)
    }

    /// Checks event posting even before AppDelegate supplies its optional hotkey probe.
    func testEventPostingReadinessDoesNotRequireAHotkeyProbe() {
        let state = PermissionProbeState()
        state.status.canPostEvents = false
        XCTAssertTrue(makeModel(state).needsRestart)
    }

    /// Missing Accessibility requires authorization instead of a misleading restart request.
    func testMissingAccessibilityDoesNotProbeHotkeysOrSuggestRestart() {
        let state = PermissionProbeState()
        state.status.accessibilityGranted = false
        state.status.canPostEvents = false
        let model = makeModel(state)
        var probeCalls = 0
        model.hotkeyProbe = {
            probeCalls += 1
            return false
        }
        model.refresh()
        XCTAssertEqual(probeCalls, 0)
        XCTAssertFalse(model.needsRestart)
        XCTAssertFalse(model.requiredPermissionsGranted)
    }

    /// Refreshing readiness clears a stale restart warning after event posting becomes available.
    func testRefreshClearsRestartWarningAfterInputBecomesReady() {
        let state = PermissionProbeState()
        state.status.canPostEvents = false
        let model = makeModel(state)
        model.hotkeyProbe = { true }
        XCTAssertTrue(model.needsRestart)
        state.status.canPostEvents = true
        model.refresh()
        XCTAssertFalse(model.needsRestart)
    }

    /// Refreshes all status fields from injected read-only probes without consulting real grants.
    func testRefreshUpdatesGrantsAndSelectedProvider() {
        let state = PermissionProbeState()
        let model = makeModel(state)
        state.status.microphoneGranted = false
        state.status.accessibilityGranted = false
        state.status.speechGranted = true
        state.appleASRSelected = true
        model.refresh()
        XCTAssertFalse(model.micGranted)
        XCTAssertFalse(model.accessibilityGranted)
        XCTAssertTrue(model.speechGranted)
        XCTAssertTrue(model.isAppleASRSelected)
    }

    /// Computes setup requirements from microphone and Accessibility grants together.
    func testRequiredPermissionsCalculation() {
        let state = PermissionProbeState()
        let model = makeModel(state)
        XCTAssertTrue(model.requiredPermissionsGranted)
        state.status.microphoneGranted = false
        model.refresh()
        XCTAssertFalse(model.requiredPermissionsGranted)
    }

    /// Creates a guide without real permissions, provider settings, or activation observers.
    ///
    /// Args:
    ///   state: Mutable in-memory probe results used by this test.
    ///
    /// Returns:
    ///   A guide whose refresh operation uses only the supplied state.
    private func makeModel(_ state: PermissionProbeState) -> PermissionGuideModel {
        PermissionGuideModel(
            permissionProbes: .init(
                readStatus: { state.status },
                isAppleASRSelected: { state.appleASRSelected }
            ),
            observesAppActivation: false
        )
    }
}

@MainActor
private final class PermissionProbeState {
    var status = PermissionManager.StatusSnapshot(
        microphoneGranted: true, accessibilityGranted: true,
        speechGranted: false, canPostEvents: true
    )
    var appleASRSelected = false
}
