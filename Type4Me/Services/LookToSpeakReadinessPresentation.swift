import Foundation

/// Reports usable visual input separately from recording authorization.
enum LookToSpeakReadinessPresentation {
    /// Prevents a face-direction result from advertising a currently unusable speech input.
    ///
    /// Args:
    ///   state: Raw direction or sensor state; the admission gate retains this unchanged.
    ///   monitoring: Whether ordinary visual monitoring is requested.
    ///   calibrating: Whether an explicit face-enrollment attempt owns the camera.
    ///   identityAvailable: Last face-model load result, if known.
    ///   speakerAvailable: Last audiovisual-model load result, if known.
    ///   hasVideoWindow: Whether recent distinct face frames can fill the actual model window.
    /// Returns:
    ///   A display state that cannot claim readiness from face direction alone.
    static func resolve(
        state: LookToSpeakState, monitoring: Bool, calibrating: Bool,
        identityAvailable: Bool?, speakerAvailable: Bool?, hasVideoWindow: Bool
    ) -> LookToSpeakState {
        guard monitoring, !calibrating else { return state }
        switch state {
        case .disabled, .requestingPermission, .permissionDenied, .cameraUnavailable,
             .calibrating, .enrollmentRequired, .identityUnavailable, .speakerUnavailable:
            return state
        default:
            break
        }
        if identityAvailable == false { return .identityUnavailable }
        if speakerAvailable == false { return .speakerUnavailable }
        // An absent or unmatched face cannot supply owner crops. Keep that
        // actionable waiting reason instead of reporting an analysis failure.
        if state == .waitingForFace || state == .waitingForOwner { return state }
        guard hasVideoWindow else { return .analysisUnavailable }
        return state
    }
}
