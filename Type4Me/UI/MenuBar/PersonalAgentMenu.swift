import SwiftUI

/// Checks existing opt-ins without silently enabling microphones or camera attention.
enum PersonalAgentSetupPolicy {
    /// Explains the first prerequisite preventing an explicit calibration request.
    ///
    /// Args:
    ///   phase: Current recording lifecycle phase.
    ///   automaticDictationEnabled: Existing automatic audio preference.
    ///   lookEnabled: Existing camera-attention preference.
    ///   cameraState: Last known camera availability, without requesting permission.
    /// Returns:
    ///   An actionable issue, or nil when the gaze opt-in can be enabled and calibrated.
    static func issue(phase: FloatingBarPhase, automaticDictationEnabled: Bool,
                      lookEnabled: Bool, cameraState: LookToSpeakState) -> GazeAgentCalibrationLaunchIssue? {
        if MenuBarPresentation.locksRuntimeSettings(in: phase) { return .recordingBusy }
        if !automaticDictationEnabled { return .automaticDictationDisabled }
        if !lookEnabled { return .lookToSpeakDisabled }
        switch cameraState {
        case .requestingPermission, .permissionDenied, .cameraUnavailable: return .companionUnavailable
        default: return nil
        }
    }
}

/// Makes gaze setup discoverable from the Personal Agent itself and the fallback menu.
struct PersonalAgentMenu: View {
    @Environment(AppState.self) private var state
    @Environment(MenuBarActionCoordinator.self) private var actions
    @AppStorage(GazeAgentSettings.enabledKey) private var enabled = GazeAgentSettings.enabledDefault
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    var body: some View {
        let currentLanguage = AppLanguage(rawValue: language) ?? .en
        let feedback = PersonalAgentFeedback.resolve(gazeStatus: state.gazeAgentStatus, phase: state.barPhase,
            modeName: state.currentMode.localizedDisplayName, language: currentLanguage)
        let engaged = PersonalAgentEngagement.resolve(gazeStatus: state.gazeAgentStatus, phase: state.barPhase,
            modeID: state.currentMode.id, lookEnabled: LookToSpeakSettings.isEnabled(), gazeEnabled: enabled)
        Menu("Personal Agent") {
            Label(feedback.title, systemImage: engaged ? "eye.fill" : "eye")
                .help(feedback.help)
            Button(enabled
                   ? L("重新校准注视位置…", "Recalibrate Gaze Position…")
                   : L("开启注视接话并校准…", "Enable Gaze Interaction and Calibrate…")) {
                actions.preparePersonalAgentGaze()
            }
            .disabled(MenuBarPresentation.locksRuntimeSettings(in: state.barPhase))
            if enabled {
                Button(L("关闭注视接话", "Turn Off Gaze Interaction")) {
                    actions.disablePersonalAgentGaze()
                }
                .disabled(MenuBarPresentation.locksRuntimeSettings(in: state.barPhase))
            }
        }
    }
}
