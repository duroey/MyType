/// Keeps microphone authorization recovery separate from ordinary hardware failures.
struct FocusMicrophonePermissionGate {
    private(set) var isWaitingForPermission = false
    private(set) var hasPendingPermissionFailure = false

    /// Records whether an actual capture failure can be recovered after authorization.
    ///
    /// Args:
    ///   error: Failure reported by the monitor's current capture attempt.
    mutating func recordCaptureFailure(_ error: Error) {
        if let captureError = error as? AudioCaptureError, case .microphonePermissionDenied = captureError {
            hasPendingPermissionFailure = true
            isWaitingForPermission = true
        } else {
            hasPendingPermissionFailure = false
            isWaitingForPermission = false
        }
    }

    /// Prepares only the permission prerequisite, leaving monitor state checks to the caller.
    ///
    /// Args:
    ///   hasPermission: Read-only authorization result for the current process.
    ///   resetFailure: Re-arms a permission-failed monitor only after its cleanup has completed.
    ///
    /// Returns:
    ///   Whether authorization is ready and any permission-failure cleanup has completed.
    mutating func prepareForCapture(hasPermission: Bool, resetFailure: () -> Bool) -> Bool {
        guard hasPermission else {
            isWaitingForPermission = true
            return false
        }
        if hasPendingPermissionFailure {
            guard resetFailure() else { return false }
            hasPendingPermissionFailure = false
        }
        isWaitingForPermission = false
        return true
    }
}
