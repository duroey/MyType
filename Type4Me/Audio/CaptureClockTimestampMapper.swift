import Foundation

/// Maps real host-clock capture PTS onto one stable uptime anchor per capture generation.
struct CaptureClockTimestampMapper: Sendable {
    /// Bounds the permanent initial offset well below audiovisual crop-match tolerance.
    static let maximumAnchorReadDuration: TimeInterval = 0.003

    private struct Anchor: Sendable {
        let hostNow: TimeInterval
        let uptime: TimeInterval
    }

    private var anchor: Anchor?

    /// Creates an unbound mapping without reading either clock or acquiring a device.
    init() {}

    /// Clears the previous capture generation's clock relationship.
    mutating func reset() {
        anchor = nil
    }

    /// Preserves capture time without mixing later callback read-clock delays into it.
    ///
    /// Args:
    ///   hostPresentation: Actual capture PTS converted to host-clock seconds.
    ///   uptime: Current uptime, read before hostNow so the initial anchor is conservative.
    ///   hostNow: Current host-clock seconds, read immediately after uptime.
    ///   uptimeAfterHostRead: Uptime read immediately after hostNow. When supplied, a new
    ///     anchor requires a short ordered read interval; established anchors ignore it.
    /// Returns:
    ///   Actual capture uptime, or nil for invalid, negative or future clock values.
    ///   Capture-age and source-continuity checks remain the consumer's responsibility.
    mutating func map(hostPresentation: TimeInterval, uptime: TimeInterval,
                      hostNow: TimeInterval, uptimeAfterHostRead: TimeInterval? = nil) -> TimeInterval? {
        guard hostPresentation.isFinite, uptime.isFinite, hostNow.isFinite,
              hostPresentation >= 0, uptime >= 0, hostNow >= 0,
              hostPresentation <= hostNow else { return nil }
        if anchor == nil, let uptimeAfterHostRead {
            guard uptimeAfterHostRead.isFinite, uptimeAfterHostRead >= uptime,
                  uptimeAfterHostRead - uptime <= Self.maximumAnchorReadDuration else { return nil }
        }
        let reference = anchor ?? Anchor(hostNow: hostNow, uptime: uptime)
        let timestamp = reference.uptime + (hostPresentation - reference.hostNow)
        guard timestamp.isFinite, timestamp >= 0, timestamp <= uptime else { return nil }
        if anchor == nil { anchor = reference }
        return timestamp
    }
}
