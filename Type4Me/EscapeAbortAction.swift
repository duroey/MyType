enum EscapeAbortAction: Equatable {
    case passThrough
    case pauseFocusWakeupWaiting
    case cancelActiveSession

    /// Returns how Escape should be handled for the current floating bar phase.
    ///
    /// Args:
    ///   phase: Current floating bar phase.
    ///
    /// Returns:
    ///   Escape handling action for the phase.
    static func action(for phase: FloatingBarPhase) -> EscapeAbortAction {
        switch phase {
        case .focusWaiting:
            return .pauseFocusWakeupWaiting
        case .recording, .processing, .preparing, .recovering:
            return .cancelActiveSession
        case .hidden, .done, .error:
            return .passThrough
        }
    }
}

enum RMSGatePolicy {
    /// Returns whether a pipeline start should use RMS-based auto stop.
    ///
    /// Args:
    ///   source: Recording trigger; the Voice Revise shortcut retains explicit stopping.
    ///   focusWakeupEnabled: Whether the automatic wakeup workflow is enabled.
    ///   autoStopOnSilenceOverride: Optional policy supplied by a non-shortcut trigger.
    ///
    /// Returns:
    ///   True only when this trigger permits the end RMS gate to submit the pipeline.
    static func usesEndGateForPipelineStart(
        source: RecordingStartSource,
        focusWakeupEnabled: Bool,
        autoStopOnSilenceOverride: Bool? = nil
    ) -> Bool {
        if source == .reviseHotkey { return false }
        if source == .hotkey { return focusWakeupEnabled }
        return autoStopOnSilenceOverride ?? focusWakeupEnabled
    }
}
