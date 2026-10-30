import CoreGraphics

/// Selects a stable camera-side display without relying on the focused window.
enum CameraCompanionScreenSelection {
    struct Candidate {
        let displayID: CGDirectDisplayID
        let isBuiltIn: Bool
        let hasNotch: Bool
    }

    /// Prefers the built-in camera's display, keeping an external fallback stable.
    ///
    /// Args:
    ///   candidates: Displays currently available from AppKit, in system order.
    ///   previousDisplayID: Previously selected display, if it is still connected.
    ///   mainDisplayID: Display associated with the current main window.
    /// Returns:
    ///   A connected display identifier, or nil when no display is available.
    static func displayID(
        candidates: [Candidate], previousDisplayID: CGDirectDisplayID?, mainDisplayID: CGDirectDisplayID?
    ) -> CGDirectDisplayID? {
        if let builtIn = candidates.first(where: { $0.isBuiltIn }) { return builtIn.displayID }
        if let notched = candidates.first(where: { $0.hasNotch }) { return notched.displayID }
        if let previousDisplayID, candidates.contains(where: { $0.displayID == previousDisplayID }) {
            return previousDisplayID
        }
        if let mainDisplayID, candidates.contains(where: { $0.displayID == mainDisplayID }) {
            return mainDisplayID
        }
        return candidates.first?.displayID
    }
}
