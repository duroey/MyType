/// Coalesces explicit recovery without turning ordinary polling into automatic retries.
struct FocusMonitoringRecoveryPolicy {
    private enum Phase: Equatable { case idle, requested, waitingForRelease }
    private var phase = Phase.idle
    var isPending: Bool { phase != .idle }

    /// Requests one recovery cycle; repeated requests share any in-flight teardown.
    mutating func request() {
        if phase == .idle { phase = .requested }
    }

    /// Starts teardown once after the current recording releases ownership.
    ///
    /// Args:
    ///   recordingOwnsAudio: Whether a current automatic or manual sentence owns capture.
    /// Returns:
    ///   True exactly once per request, when teardown can safely begin.
    mutating func beginIfPossible(recordingOwnsAudio: Bool) -> Bool {
        guard phase == .requested, !recordingOwnsAudio else { return false }
        phase = .waitingForRelease
        return true
    }

    /// Retains the request while cleanup is busy, then grants one restart attempt.
    ///
    /// Args:
    ///   resetFailure: Reports whether hardware has released and the monitor is idle.
    /// Returns:
    ///   True once when the pending request can complete; false for ordinary polls.
    mutating func completeIfReleased(resetFailure: () -> Bool) -> Bool {
        guard phase == .waitingForRelease, resetFailure() else { return false }
        phase = .idle
        return true
    }

    /// Cancels deferred recovery when the feature is explicitly stopped.
    mutating func cancel() { phase = .idle }
}

/// Content-free diagnostic categories, rendered in the current UI language by the caller.
enum FocusWakeupDiagnosticStatus: String, Sendable {
    case disabled, waitingForAccessibility, waitingForMicrophone, noEditableFocus
    case manualPaused, escapePaused, releasingAudio, audioFailed, startingAudio
    case calibratingAmbient, cameraUnavailable, waitingForAttention, waitingForSpeaker, ready, recording
}
