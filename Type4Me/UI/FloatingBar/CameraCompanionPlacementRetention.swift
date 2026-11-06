import AppKit

/// Holds an already validated drawing location briefly while a new menu owner is being probed.
struct CameraCompanionPlacementRetention {
    struct Configuration {
        var unknownMenuGrace: TimeInterval = 0.45
    }

    struct Context: Equatable {
        let displayID: UInt32?
        let screenFrame: NSRect
        let visibleFrame: NSRect
        let safeAreaTop: CGFloat
        let menuBarHeight: CGFloat
        let auxiliaryLeftArea: NSRect?
        let auxiliaryRightArea: NSRect?
        let backingScale: CGFloat
    }

    struct Placement: Equatable {
        let layout: CameraCompanionLayout
        let badge: CameraCompanionBadge
    }

    private let configuration: Configuration
    private var lastPlacement: Placement?
    private var lastContext: Context?
    private(set) var expiry: TimeInterval?

    /// Configures a finite visual grace period without acquiring any menu or capture resources.
    ///
    /// Args:
    ///   configuration: Bounded duration for retaining an existing safe location.
    init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    /// Selects fresh safe geometry or temporarily preserves its complete previous occupancy.
    ///
    /// Args:
    ///   candidate: Newly validated placement, or nil when none can currently be resolved.
    ///   context: Exact display geometry and scale in which the candidate was evaluated.
    ///   menuGeometryUnknown: Whether menu metadata is pending, rather than a known collision.
    ///   mayRetainVisiblePlacement: Whether the previous panel is still visibly presented.
    ///   now: Monotonic timestamp used for the fixed grace deadline.
    /// Returns:
    ///   A validated or briefly retained placement, or nil when it must be hidden.
    mutating func resolve(candidate: Placement?, context: Context, menuGeometryUnknown: Bool,
                          mayRetainVisiblePlacement: Bool, now: TimeInterval) -> Placement? {
        guard now.isFinite else { reset(); return nil }
        if let candidate {
            lastPlacement = candidate
            lastContext = context
            expiry = nil
            return candidate
        }
        guard menuGeometryUnknown, mayRetainVisiblePlacement,
              lastContext == context, let lastPlacement,
              configuration.unknownMenuGrace.isFinite, configuration.unknownMenuGrace > 0 else {
            reset()
            return nil
        }
        let deadline = expiry ?? now + configuration.unknownMenuGrace
        guard now < deadline else { reset(); return nil }
        expiry = deadline
        return lastPlacement
    }

    /// Retires only the grace period that installed the completed timeout callback.
    ///
    /// Args:
    ///   expectedDeadline: Fixed deadline captured before the caller slept until its expiry.
    /// Returns:
    ///   True when that timeout still owns the retained placement and it should be hidden.
    mutating func expire(expectedDeadline: TimeInterval) -> Bool {
        guard expiry == expectedDeadline else { return false }
        reset()
        return true
    }

    /// Clears old placement authority after a real collision, display change or explicit hide.
    mutating func reset() {
        lastPlacement = nil
        lastContext = nil
        expiry = nil
    }
}
