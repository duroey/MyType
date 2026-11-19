import Foundation

/// Reassembles one camera frame while the same wireless connection carries audio and control.
struct PetWirelessJPEGAssembler {
    static let headerSize = 16
    static let maximumChunkBytes = 2_048

    private var timestamp: UInt64 = 0
    private var expectedSize = 0
    private var body = Data()

    /// Releases unfinished bytes when the connection or its camera owner changes.
    mutating func reset() {
        self = Self()
    }

    /// Accepts a contiguous fragment and emits the same timestamped body as the original JPEG format.
    ///
    /// Args:
    ///   fragment: A capture timestamp, total JPEG length, byte offset and up to 2 KiB of image data.
    /// Returns:
    ///   A complete timestamped JPEG. Missing or superseded fragments discard the unfinished image.
    mutating func consume(_ fragment: Data) -> Data? {
        let chunkSize = fragment.count - Self.headerSize
        guard (1...Self.maximumChunkBytes).contains(chunkSize) else { reset(); return nil }
        let capture = PetWirelessProtocol.readTime(fragment)
        let total = Int(wirelessUInt32(fragment, at: 8))
        let offset = Int(wirelessUInt32(fragment, at: 12))
        guard capture > 0, capture <= UInt64(Int64.max),
              (4...PetWirelessProtocol.maxJPEG).contains(total),
              offset <= total, chunkSize <= total - offset else { reset(); return nil }
        if offset == 0 {
            timestamp = capture
            expectedSize = total
            body = Data(fragment.prefix(8))
            body.reserveCapacity(total + 8)
        }
        guard capture == timestamp, expectedSize == total, offset + 8 == body.count else {
            reset()
            return nil
        }
        body.append(contentsOf: fragment.dropFirst(Self.headerSize))
        guard body.count == expectedSize + 8 else { return nil }
        let complete = body
        reset()
        return complete
    }
}

/// The previous authenticated session's close metadata, supplied once by a capable Pet.
struct PetWirelessSessionReport {
    static let byteCount = 32
    private static let reasons = ["none", "wifiLost", "pairingChanged", "peerEOF", "tlsRead",
                                  "invalidControl", "controlTimeout", "partialControlTimeout",
                                  "sendStalled", "tlsWrite", "outOfMemory"]

    let reason: String
    let sendingKind: UInt8
    let sessionCount: UInt32
    let durationMS: UInt32
    let sinceProgressMS: UInt32
    let sentBytes: UInt32
    let frameBytes: UInt32
    let tlsError: Int32
    let wifiReason: UInt32

    /// Decodes the versioned fixed-size report. It contains no addresses or sensor data.
    init?(_ data: Data) {
        guard data.count == Self.byteCount, data.first == 1 else { return nil }
        let code = Int(data[data.startIndex + 1])
        reason = Self.reasons.indices.contains(code) ? Self.reasons[code] : "unknown\(code)"
        sendingKind = data[data.startIndex + 2]
        sessionCount = wirelessUInt32(data, at: 4)
        durationMS = wirelessUInt32(data, at: 8)
        sinceProgressMS = wirelessUInt32(data, at: 12)
        sentBytes = wirelessUInt32(data, at: 16)
        frameBytes = wirelessUInt32(data, at: 20)
        tlsError = Int32(bitPattern: wirelessUInt32(data, at: 24))
        wifiReason = wirelessUInt32(data, at: 28)
    }

    /// Records only numeric transport counters and the previous close decision.
    static func log(_ body: Data) {
        guard let report = Self(body) else { return }
        DebugFileLogger.log("pet wireless board previous reason=\(report.reason) closedSessions=\(report.sessionCount) " +
            "durationMS=\(report.durationMS) sinceProgressMS=\(report.sinceProgressMS) sendingKind=\(report.sendingKind) " +
            "sentBytes=\(report.sentBytes) frameBytes=\(report.frameBytes) tlsError=\(report.tlsError) wifiReason=\(report.wifiReason)")
    }
}

/// Reads a big-endian word from an already length-checked wireless record, including sliced Data.
private func wirelessUInt32(_ data: Data, at offset: Int) -> UInt32 {
    data.dropFirst(offset).prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
}
