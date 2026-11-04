enum EscapeAbortAction: Equatable {
    case passThrough
    case cancelActiveSession

    /// Returns how Escape should be handled for the current floating bar phase.
    ///
    /// Args:
    ///   phase: Current floating bar phase.
    ///
    /// Returns:
    ///   Cancellation for active capture or processing; waiting leaves Escape to the current app.
    static func action(for phase: FloatingBarPhase) -> EscapeAbortAction {
        switch phase {
        case .recording, .processing, .preparing:
            return .cancelActiveSession
        case .hidden, .focusWaiting, .done, .error, .recovering:
            return .passThrough
        }
    }
}

enum RMSGatePolicy {
    /// Returns whether a pipeline start should use RMS-based auto stop.
    ///
    /// Args:
    ///   source: Recording trigger; keyboard shortcuts always retain explicit stopping.
    ///   focusWakeupEnabled: Default silence-ending setting for non-shortcut triggers.
    ///   autoStopOnSilenceOverride: Optional policy supplied by a non-shortcut trigger.
    ///
    /// Returns:
    ///   True only when this trigger permits the end RMS gate to submit the pipeline.
    static func usesEndGateForPipelineStart(
        source: RecordingStartSource,
        focusWakeupEnabled: Bool,
        autoStopOnSilenceOverride: Bool? = nil
    ) -> Bool {
        if source == .hotkey || source == .reviseHotkey { return false }
        return autoStopOnSilenceOverride ?? focusWakeupEnabled
    }
}
