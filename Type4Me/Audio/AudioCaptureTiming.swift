import Foundation

/// Identifies one capture graph and a monotonic epoch of its source clock.
struct AudioCaptureClockID: Equatable, Sendable {
    let capture: UUID
    let epoch: UInt64

    /// Stable identity for synthetic, already-uptime PCM used by device-free conversion tests.
    static let uptime = Self(capture: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, epoch: 0)
}

/// Keeps an epoch watermark while timing failures revoke media windows independently.
struct AudioCaptureClockEpochTracker: Sendable {
    enum Transition: Equatable { case initial, unchanged, changed, obsolete }
    private var accepted: AudioCaptureClockID?

    /// Accepts clock evolution only within the currently owned Focus capture delivery.
    ///
    /// Args:
    ///   incoming: Capture graph and source-clock epoch frozen before actor delivery.
    /// Returns:
    ///   The ownership transition; an obsolete epoch never replaces the watermark.
    ///   FocusAudioMonitor separately rejects callbacks from an earlier capture owner.
    mutating func observe(_ incoming: AudioCaptureClockID) -> Transition {
        guard let previous = accepted else { accepted = incoming; return .initial }
        guard previous.capture != incoming.capture || incoming.epoch >= previous.epoch else { return .obsolete }
        accepted = incoming
        return previous == incoming ? .unchanged : .changed
    }
}

/// One immutable source-clock to uptime correlation, including measured relative drift.
/// Never combines separate per-packet clock calibrations within an inference window.
struct AudioCaptureClockSnapshot: Equatable, Sendable {
    let id: AudioCaptureClockID
    let sourceAnchor: TimeInterval
    let uptimeAnchor: TimeInterval
    /// Source-clock seconds per host/uptime second, as returned by Core Media.
    let relativeRate: Double

    static let uptime = Self(id: .uptime, sourceAnchor: 0, uptimeAnchor: 0, relativeRate: 1)

    var isValid: Bool {
        sourceAnchor.isFinite && sourceAnchor >= 0 && uptimeAnchor.isFinite && uptimeAnchor >= 0
            && relativeRate.isFinite && relativeRate > 0
    }

    /// Projects an original source PTS using this snapshot, never callback arrival time.
    ///
    /// Args:
    ///   sourceTime: Original source-clock time, including converter-preserved sample offsets.
    /// Returns:
    ///   Corresponding uptime, or nil for invalid clock metadata.
    func uptime(for sourceTime: TimeInterval) -> TimeInterval? {
        guard isValid, sourceTime.isFinite, sourceTime >= 0 else { return nil }
        let value = uptimeAnchor + (sourceTime - sourceAnchor) / relativeRate
        return value.isFinite && value >= 0 ? value : nil
    }

    /// Converts a source duration using the same correlation as the window's start.
    ///
    /// Args:
    ///   duration: Finite, nonnegative duration on the source clock.
    /// Returns:
    ///   Uptime duration, or nil when the correlation or duration is invalid.
    func uptimeDuration(_ duration: TimeInterval) -> TimeInterval? {
        guard isValid, duration.isFinite, duration >= 0 else { return nil }
        let value = duration / relativeRate
        return value.isFinite ? value : nil
    }
}

/// Original first-sample PTS plus the capture-time clock correlation and ownership token.
struct CapturedAudioFrameTiming: Equatable, Sendable {
    let sourceStartedAt: TimeInterval
    let clock: AudioCaptureClockSnapshot

    var capturedAt: TimeInterval? { clock.uptime(for: sourceStartedAt) }

    /// Reprojects retained PCM with the exact clock snapshot used by its audiovisual evidence.
    ///
    /// Args:
    ///   snapshot: One model window's frozen source-clock correlation.
    /// Returns:
    ///   Corresponding capture uptime only when both belong to the same capture clock epoch.
    func capturedAt(using snapshot: AudioCaptureClockSnapshot) -> TimeInterval? {
        guard clock.id == snapshot.id else { return nil }
        return snapshot.uptime(for: sourceStartedAt)
    }
}

/// A timestamp whose continuity was verified on the original source clock.
struct AudioSourceTimestamp: Equatable, Sendable {
    let time: TimeInterval
    let clockID: AudioCaptureClockID
}
