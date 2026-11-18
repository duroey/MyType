import Foundation

/// Shared identity and timing for the optional USB companion's vendor HID interface.
enum HardwareCompanionConfiguration {
    static let preferenceKey = "tf_hardwareCompanionEnabled"
    static let productName = "MyType Companion"
    static let vendorID = 0x303A
    static let productID = 0x8000
    static let usagePage = 0xFF31
    static let usage = 0x0074
    static let reportID: UInt8 = 1
    static let reportByteCount = 64
    static let protocolVersion: UInt8 = 1
    static let heartbeatSeconds: TimeInterval = 0.5
    static let heartbeatLeewaySeconds: TimeInterval = 0.05
    static let maximumConsecutiveWriteFailures = 3
    static let maximumPendingEvents = 256
    static let maximumEventsPerDrain = 16
    static let eventLifetimeSeconds: TimeInterval = 5
    static let maximumRetrySeconds: TimeInterval = 4
    static let reactionHoldSeconds: TimeInterval = 1.4

    /// Optional P1 extension; offsets zero through eighteen remain the original v1 contract.
    enum ActivityOffset {
        static let marker = 19
        static let version = 20
        static let lifecycle = 21
        static let agent = 22
        static let event = 23
        static let eventSequence = 24
        static let hostEpoch = 28
    }
    static let activityMarker: UInt8 = 0x50
    static let activityVersion: UInt8 = 1

    /// Fixed offsets include the nonzero HID report identifier at byte zero.
    enum ReportOffset {
        static let identifier = 0
        static let magicStart = 1
        static let version = 3
        static let pose = 4
        static let notice = 5
        static let badge = 6
        static let flags = 7
        static let stateRevision = 8
        static let heartbeatSequence = 12
        static let badgeValue = 16
        static let language = 18
    }

    static let magic: [UInt8] = [0x4D, 0x54]
    static let enabledFlag: UInt8 = 1 << 0
    static let reduceMotionFlag: UInt8 = 1 << 1
}
