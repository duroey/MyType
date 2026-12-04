import Foundation

/// Reports usable visual input separately from recording authorization.
enum LookToSpeakReadinessPresentation {
    /// Publishes the verified owner's current gaze as soon as a field has focus.
    ///
    /// Args:
    ///   state: Raw direction or sensor state; the admission gate retains this unchanged.
    ///   monitoring: Whether ordinary visual monitoring is requested.
    ///   calibrating: Whether an explicit face-enrollment attempt owns the camera.
    ///   identityAvailable: Last face-model load result, if known.
    ///   hasVerifiedGaze: Whether fresh owner observations and the attention vote confirm screen-facing gaze.
    /// Returns:
    ///   The visual status for the focused field.
    static func resolve(
        state: LookToSpeakState, monitoring: Bool, calibrating: Bool,
        identityAvailable: Bool?, hasVerifiedGaze: Bool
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
        // An absent or unmatched face cannot supply a verified owner track. Keep that
        // actionable waiting reason instead of reporting an analysis failure.
        if state != .attentive { return state }
        guard hasVerifiedGaze else { return .analysisUnavailable }
        return state
    }
}
