import Foundation

/// Presentation timing only; it never changes attention, speech evidence, or recording admission.
struct CameraCompanionPresentationStability {
    enum Configuration {
        static let readinessConfirmationDuration: TimeInterval = 1.0
        static let readinessLossDuration: TimeInterval = 1.0
    }

    private(set) var presentation: LookToSpeakIndicatorPresentation = .minimal
    private(set) var readinessDeadline: TimeInterval?
    private var lastObservedAt: TimeInterval?

    /// Filters brief direction and analysis gaps only after readiness has been confirmed.
    /// The underlying visual state distinguishes looking away from losing the verified owner.
    mutating func resolve(
        _ requested: LookToSpeakIndicatorPresentation, visualState: LookToSpeakState, now: TimeInterval
    ) -> LookToSpeakIndicatorPresentation {
        guard now.isFinite, now >= 0, lastObservedAt.map({ now >= $0 }) ?? true else {
            lastObservedAt = nil
            readinessDeadline = nil
            presentation = requested == .ready ? .waiting : requested
            return presentation
        }
        lastObservedAt = now
        if presentation == .ready {
            if let readinessDeadline, now >= readinessDeadline {
                // The timer can run late. A recovery after expiry starts a fresh confirmation.
                self.readinessDeadline = nil
                presentation = .waiting
            } else if requested == .ready {
                readinessDeadline = nil
                return .ready
            } else if (requested == .waiting && visualState == .waitingForAttention)
                        || requested == .notice(.analysisUnavailable) {
                if readinessDeadline == nil { readinessDeadline = now + Configuration.readinessLossDuration }
                return .ready
            }
        }
        guard requested == .ready else {
            readinessDeadline = nil
            presentation = requested
            return presentation
        }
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
