import Foundation

/// Value-only subscription boundary, injectable without opening a microphone or network connection.
struct PetWirelessMicrophoneSource {
    let isSelected: () -> Bool
    let identity: () -> String?
    let subscribe: (@escaping (Data, CapturedAudioFrameTiming?) -> Void, @escaping () -> Void) -> UUID?
    let unsubscribe: (UUID) -> Void

    static var live: Self {
        Self(isSelected: { PetWirelessLink.isSelected },
             identity: { HardwareCompanionInputConfiguration.wirelessMicrophoneUID },
             subscribe: { PetWirelessLink.shared.subscribeMicrophone($0, disconnected: $1) },
             unsubscribe: { PetWirelessLink.shared.unsubscribe($0) })
    }
}

/// One validated mono PCM16 packet with optional device-clock evidence.
struct PetWirelessPCMPacket: Sendable {
    let data: Data
    let timing: CapturedAudioFrameTiming?
}

/// Bounded handoff to the existing audio queue; an overrun fails the source instead of dropping speech.
struct PetWirelessPCMQueue {
    /// Holds the same brief retransmission window as the Pet's capture ring, scoped to one lease.
    static let recoveryWindow: TimeInterval = 2.5
    static let maximumPendingBytes = Int(AudioCaptureEngine.sampleRate * recoveryWindow) * MemoryLayout<Int16>.size
    private static let maximumPendingPackets = Int(recoveryWindow * 100) // 10 ms hardware blocks.
    private let maximumBytes: Int
    private var incoming: [PetWirelessPCMPacket] = []
    private var draining: [PetWirelessPCMPacket] = []
    private(set) var byteCount = 0

    /// Creates a queue with an explicit finite byte budget.
    /// Args: maximumBytes: Maximum total pending PCM bytes, including the next packet.
    init(maximumBytes: Int = Self.maximumPendingBytes) {
        self.maximumBytes = max(0, maximumBytes)
    }

    /// Appends valid PCM only when every pending sample fits in the budget.
    /// Args: packet: Unmodified PCM16 little-endian data and its first-sample timing.
    /// Returns: False for malformed input or overload; no old packet is evicted.
    mutating func append(_ packet: PetWirelessPCMPacket) -> Bool {
        guard !packet.data.isEmpty, packet.data.count.isMultiple(of: MemoryLayout<Int16>.size),
              packet.data.count <= PetWirelessProtocol.maxPCM,
              incoming.count + draining.count < Self.maximumPendingPackets,
              packet.data.count <= maximumBytes - byteCount else { return false }
        incoming.append(packet)
        byteCount += packet.data.count
        return true
    }

    /// Removes the oldest packet after the consumer becomes ready.
    /// Returns: The next complete packet, or nil when empty.
    mutating func take() -> PetWirelessPCMPacket? {
        if draining.isEmpty {
            swap(&incoming, &draining)
            draining.reverse()
        }
        guard let packet = draining.popLast() else { return nil }
        byteCount -= packet.data.count
        return packet
    }
}
