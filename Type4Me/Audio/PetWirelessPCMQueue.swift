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
    /// A quarter second covers scheduling jitter without accumulating a delayed conversation.
    static let maximumPendingBytes = 16_000 * MemoryLayout<Int16>.size / 4
    private static let maximumPendingPackets = 32
    private let maximumBytes: Int
    private var packets: [PetWirelessPCMPacket] = []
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
              packets.count < Self.maximumPendingPackets,
              packet.data.count <= maximumBytes - byteCount else { return false }
        packets.append(packet)
        byteCount += packet.data.count
        return true
    }

    /// Removes the oldest packet after the consumer becomes ready.
    /// Returns: The next complete packet, or nil when empty.
    mutating func take() -> PetWirelessPCMPacket? {
        guard !packets.isEmpty else { return nil }
        let packet = packets.removeFirst()
        byteCount -= packet.data.count
        return packet
    }
}
