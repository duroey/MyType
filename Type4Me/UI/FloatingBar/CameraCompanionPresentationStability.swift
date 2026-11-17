import Foundation

/// Presentation timing only; it never changes attention, speech evidence, or recording admission.
struct CameraCompanionPresentationStability {
    enum Configuration {
        static let readinessConfirmationDuration: TimeInterval = 0.6
    }

    private(set) var presentation: LookToSpeakIndicatorPresentation = .minimal
    private(set) var readinessDeadline: TimeInterval?
    private var lastObservedAt: TimeInterval?

    /// Suppresses brief ready flashes while publishing actual capture and errors immediately.
    ///
    /// Args:
    ///   requested: Current semantic expression, before desktop and board presentation diverge.
    ///   now: Monotonic uptime; repeated observations cannot renew the readiness deadline.
    /// Returns:
    ///   One shared expression for both displays, without authorizing any capture.
    mutating func resolve(_ requested: LookToSpeakIndicatorPresentation, now: TimeInterval)
        -> LookToSpeakIndicatorPresentation {
        guard now.isFinite, now >= 0, lastObservedAt.map({ now >= $0 }) ?? true else {
            lastObservedAt = nil
            readinessDeadline = nil
            presentation = requested == .ready ? .waiting : requested
            return presentation
        }
        lastObservedAt = now
        guard requested == .ready else {
            readinessDeadline = nil
            presentation = requested
            return presentation
        }
        guard presentation != .ready else { return presentation }
        if readinessDeadline == nil {
            readinessDeadline = now + Configuration.readinessConfirmationDuration
        }
        if let readinessDeadline, now >= readinessDeadline {
            self.readinessDeadline = nil
            presentation = .ready
        } else {
            presentation = .waiting
        }
        return presentation
    }
}
