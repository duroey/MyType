import Foundation

/// Semantic state shared with the board without depending on desktop window placement.
struct HardwareCompanionSnapshot: Equatable, Sendable {
    enum Pose: UInt8, CaseIterable, Sendable {
        case hidden = 0, minimal = 1, standby = 2, paused = 3, waiting = 4
        case preparing = 5, ready = 6, listening = 7, thinking = 8, notice = 9
    }

    enum Notice: UInt8, CaseIterable, Sendable {
        case none = 0, cameraPermission = 1, permissionDenied = 2, cameraUnavailable = 3
        case calibration = 4, analysisUnavailable = 5, speakerUnavailable = 6
        case enrollmentRequired = 7, identityUnavailable = 8
    }

    enum Badge: UInt8, CaseIterable, Sendable {
        case none = 0, quietCalibration = 1, quietCalibrationPausedSpeech = 2
        case quietCalibrationPausedAudioUnavailable = 3, sessions = 4, agent = 5
    }

    enum Language: UInt8, Sendable {
        case english = 0, chinese = 1
    }

    let pose: Pose
    let notice: Notice
    let badge: Badge
    let badgeValue: UInt16
    let language: Language
    let reduceMotion: Bool
    let activity: CompanionActivity?

    static let resting = Self(
        pose: .minimal, notice: .none, badge: .none, badgeValue: 0,
        language: .english, reduceMotion: false
    )

    /// Creates a value that can cross from the UI actor to the USB worker queue.
    ///
    /// Args:
    ///   pose: Semantic expression independent of Mac menu geometry.
    ///   notice: Specific reason accompanying a notice expression.
    ///   badge: Current calibration, session-count, or Agent-mode indicator.
    ///   badgeValue: Nonnegative count or remaining calibration seconds.
    ///   language: Language used by the hardware's labels.
    ///   reduceMotion: Whether the display should keep static state feedback.
    ///   activity: Optional content-free P1 activity; nil retains the legacy zero padding.
    init(pose: Pose, notice: Notice, badge: Badge, badgeValue: UInt16,
         language: Language, reduceMotion: Bool, activity: CompanionActivity? = nil) {
        self.pose = pose
        self.notice = notice
        self.badge = badge
        self.badgeValue = badgeValue
        self.language = language
        self.reduceMotion = reduceMotion
        self.activity = activity
    }

    /// Preserves every existing desktop expression and count in the wire vocabulary.
    ///
    /// Args:
    ///   presentation: Expression resolved from the actual recognition and visual state.
    ///   badge: Full desired status, including badges that do not fit in the menu bar.
    ///   language: Current application language.
    ///   reduceMotion: Current accessibility motion preference.
    ///   activity: Optional shared activity and one uniquely identified occurrence.
    init(presentation: LookToSpeakIndicatorPresentation, badge: CameraCompanionBadge,
         language: AppLanguage, reduceMotion: Bool, activity: CompanionActivity? = nil) {
        var reason = Notice.none
        switch presentation {
        case .hidden: pose = .hidden
        case .minimal: pose = .minimal
        case .standby: pose = .standby
        case .paused: pose = .paused
        case .waiting: pose = .waiting
        case .preparing: pose = .preparing
        case .ready: pose = .ready
        case .listening: pose = .listening
        case .thinking: pose = .thinking
        case .notice(let value):
            pose = .notice
            switch value {
            case .cameraPermission: reason = .cameraPermission
            case .permissionDenied: reason = .permissionDenied
            case .cameraUnavailable: reason = .cameraUnavailable
            case .calibration: reason = .calibration
            case .analysisUnavailable: reason = .analysisUnavailable
            case .speakerUnavailable: reason = .speakerUnavailable
            case .enrollmentRequired: reason = .enrollmentRequired
            case .identityUnavailable: reason = .identityUnavailable
            }
        }
        notice = reason
        var value = 0
        switch badge {
        case .none: self.badge = .none
        case .quietCalibration(let seconds):
            self.badge = .quietCalibration
            // Protocol v1 displays whole seconds. Round up until the host clears
            // the badge; this does not lengthen the actual fractional calibration.
            value = seconds.isFinite ? Int(min(Double(UInt16.max), ceil(max(0, seconds)))) : 0
        case .quietCalibrationPaused(.speech): self.badge = .quietCalibrationPausedSpeech
        case .quietCalibrationPaused(.audioUnavailable): self.badge = .quietCalibrationPausedAudioUnavailable
        case .sessions(let count):
            self.badge = .sessions
            value = count
        case .agent(let count):
            self.badge = .agent
            value = count
        }
        badgeValue = UInt16(clamping: value)
        self.language = language == .zh ? .chinese : .english
        self.reduceMotion = reduceMotion
        self.activity = activity
    }

    /// Keeps current legacy fields while replacing only the optional activity extension.
    /// Args: activity: Current content-free state, optionally carrying one queued occurrence.
    /// Returns: A complete immutable snapshot for the serial USB worker.
    func withActivity(_ activity: CompanionActivity?) -> Self {
        Self(pose: pose, notice: notice, badge: badge, badgeValue: badgeValue,
             language: language, reduceMotion: reduceMotion, activity: activity)
    }

    /// Heartbeats and reconnects restore state without replaying an earlier occurrence.
    var withoutEvent: Self { withActivity(activity?.withoutEvent) }

    /// Encodes a complete versioned Feature Report, including its HID identifier.
    ///
    /// Args:
    ///   enabled: Whether this application currently owns live companion feedback.
    ///   stateRevision: Counter changed only when the semantic snapshot changes.
    ///   heartbeatSequence: Counter changed for every transmission, including heartbeats.
    /// Returns:
    ///   Exactly 64 bytes; absent extensions and bytes 32 through 63 stay zero.
    func featureReport(enabled: Bool, stateRevision: UInt32, heartbeatSequence: UInt32) -> [UInt8] {
        typealias C = HardwareCompanionConfiguration
        typealias O = C.ReportOffset
        var report = [UInt8](repeating: 0, count: C.reportByteCount)
        report[O.identifier] = C.reportID
        report.replaceSubrange(O.magicStart..<(O.magicStart + C.magic.count), with: C.magic)
        report[O.version] = C.protocolVersion
        report[O.pose] = enabled ? pose.rawValue : Pose.hidden.rawValue
        report[O.notice] = enabled ? notice.rawValue : Notice.none.rawValue
        report[O.badge] = enabled ? badge.rawValue : Badge.none.rawValue
        report[O.flags] = (enabled ? C.enabledFlag : 0) | (reduceMotion ? C.reduceMotionFlag : 0)
        Self.writeLittleEndian(stateRevision, into: &report, at: O.stateRevision)
        Self.writeLittleEndian(heartbeatSequence, into: &report, at: O.heartbeatSequence)
        Self.writeLittleEndian(enabled ? badgeValue : 0, into: &report, at: O.badgeValue)
        report[O.language] = language.rawValue
        if enabled, let activity, activity.hostEpoch != 0 {
            typealias A = C.ActivityOffset
            report[A.marker] = C.activityMarker
            report[A.version] = C.activityVersion
            report[A.lifecycle] = activity.lifecycle.rawValue
            report[A.agent] = activity.agent.rawValue
            let hasEvent = activity.event != .none && activity.eventSequence != 0
            report[A.event] = hasEvent ? activity.event.rawValue : 0
            Self.writeLittleEndian(hasEvent ? activity.eventSequence : 0, into: &report, at: A.eventSequence)
            Self.writeLittleEndian(activity.hostEpoch, into: &report, at: A.hostEpoch)
        }
        return report
    }

    /// Writes a fixed-width integer without architecture-dependent memory alignment.
    ///
    /// Args:
    ///   value: Unsigned integer being serialized.
    ///   report: Complete preallocated Feature Report.
    ///   offset: Start of the field within the report.
    private static func writeLittleEndian<T: FixedWidthInteger & UnsignedInteger>(
        _ value: T, into report: inout [UInt8], at offset: Int
    ) {
        for index in 0..<MemoryLayout<T>.size {
            report[offset + index] = UInt8(truncatingIfNeeded: value >> (index * UInt8.bitWidth))
        }
    }
}
