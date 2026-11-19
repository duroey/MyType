import Foundation

/// Version one is shared by Pet's TLS socket and its physical pairing report.
enum PetWirelessProtocol {
    static let port: UInt16 = 43871
    static let identity = Data("MyType-Pet-v1".utf8)
    static let secretBytes = 32
    static let headerSize = 8
    static let reportID: UInt8 = 10
    static let reportSize = 64
    static let chunkOffset = 9
    static let maxJPEG = 256 * 1024
    static let maxPCM = 4096

    enum Kind: UInt8 {
        case state = 1, subscriptions, jpeg, pcm, ping, pong
    }

    /// Encodes the exact length of a single record before its payload.
    static func frame(_ kind: Kind, _ body: Data) -> Data {
        let size = UInt32(body.count)
        var data = Data([0x50, 0x57, 1, kind.rawValue])
        withUnsafeBytes(of: size.bigEndian) { data.append(contentsOf: $0) }
        data.append(body)
        return data
    }

    /// Allows only incoming Pet records within their per-type bounds before allocation.
    static func incomingHeader(_ header: Data) -> (Kind, Int)? {
        guard header.count == headerSize, header.prefix(3).elementsEqual([0x50, 0x57, 1]),
              let kind = Kind(rawValue: header[header.startIndex + 3]) else { return nil }
        let size = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        switch kind {
        case .jpeg where (12...maxJPEG + 8).contains(size),
             .pcm where (10...maxPCM + 8).contains(size) && size.isMultiple(of: 2),
             .pong where size == 16: return (kind, size)
        default: return nil
        }
    }

    /// Reads an eight-byte device or host monotonic timestamp without alignment assumptions.
    static func readTime(_ bytes: Data.SubSequence) -> UInt64 {
        bytes.prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// Encodes opaque ping identifiers using the board's network byte order.
    static func timeBytes(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    /// DMA completion jitter may vary by half a 10 ms block. A lost block must break recording.
    static func continuousPCM(_ captured: UInt64, expected: UInt64) -> Bool {
        let delta = captured > expected ? captured - expected : expected - captured
        return delta < 5_000
    }

    /// Validates user-entered values before sending any configuration to a device.
    static func pairingBlob(ssid: String, password: String, host: String, key: Data) throws -> Data {
        let name = Data(ssid.utf8), pass = Data(password.utf8), address = Data(host.utf8)
        guard (1...32).contains(name.count), !name.contains(0) else { throw PetPairingError.networkName }
        let isHex = pass.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        guard (pass.isEmpty || (8...63).contains(pass.count) || (pass.count == 64 && isHex)),
              !pass.contains(0) else { throw PetPairingError.password }
        guard (1...127).contains(address.count), validHost(host) else { throw PetPairingError.address }
        guard key.count == secretBytes else { throw PetPairingError.credential }
        var blob = Data([UInt8(name.count), UInt8(pass.count), UInt8(address.count)])
        blob.append(name); blob.append(pass); blob.append(address); blob.append(key)
        return blob
    }

    /// Accepts a Mac's local hostname or a literal unicast IPv4 address.
    private static func validHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4, labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            guard labels.allSatisfy({ $0.count == 1 || $0.first != "0" }) else { return false }
            let octets = labels.compactMap { UInt8($0) }
            guard octets.count == 4 else { return false }
            return octets[0] > 0 && octets[0] < 224 && octets[0] != 127
        }
        guard labels.count >= 2, labels.last?.lowercased() == "local" else { return false }
        return labels.allSatisfy { label in
            let bytes = label.utf8
            return (1...63).contains(bytes.count) && bytes.first != 45 && bytes.last != 45
                && bytes.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
                    || (48...57).contains($0) || $0 == 45 }
        }
    }

    /// Builds begin, ordered chunks, and an atomic commit using whole 64-byte HID reports.
    static func pairingReports(blob: Data, transaction: UInt8) -> [[UInt8]] {
        func report(_ operation: UInt8, _ offset: Int, _ chunk: Data) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: reportSize)
            bytes.replaceSubrange(0..<chunkOffset, with: [
                reportID, 0x50, 0x57, 1, operation, transaction,
                UInt8(truncatingIfNeeded: offset), UInt8(offset >> 8), UInt8(chunk.count)])
            bytes.replaceSubrange(chunkOffset..<chunkOffset + chunk.count, with: chunk)
            return bytes
        }
        let capacity = reportSize - chunkOffset
        var reports = [report(1, blob.count, Data())]
        for offset in stride(from: 0, to: blob.count, by: capacity) {
            reports.append(report(2, offset, blob.subdata(in: offset..<min(blob.count, offset + capacity))))
        }
        reports.append(report(3, 0, Data()))
        return reports
    }
}

/// Maps a Pet boot clock only after a fresh, low-latency round trip on the same TLS session.
struct PetWirelessClock {
    enum DeliveryTime {
        case uncorrelated
        case captured(CapturedAudioFrameTiming)
        case invalid
    }
    private let id = AudioCaptureClockID(capture: UUID(), epoch: 0)
    private static let maximumRoundTrip = 0.08
    private static let anchorLifetime: TimeInterval = 8
    private var sent: UInt64?
    private var anchor: (device: Double, host: Double, roundTrip: Double, observed: Double)?
    private(set) var lastReply: TimeInterval?

    /// Starts one exchange. A delayed echo from a superseded ping is ignored.
    mutating func ping(at now: TimeInterval) -> Data {
        let value = UInt64(now * 1_000_000)
        sent = value
        return PetWirelessProtocol.timeBytes(value)
    }

    /// Records liveness separately from whether the exchange was precise enough for media.
    mutating func pong(_ data: Data, now: TimeInterval) -> Bool {
        guard data.count == 16, let sent, PetWirelessProtocol.readTime(data) == sent else { return false }
        self.sent = nil
        let start = Double(sent) / 1_000_000
        let rtt = now - start
        guard rtt >= 0 else { return false }
        lastReply = now
        let device = Double(PetWirelessProtocol.readTime(data.suffix(8))) / 1_000_000
        guard device > 0, rtt <= Self.maximumRoundTrip else { return true }
        if let anchor, now - anchor.observed < Self.anchorLifetime / 2, anchor.roundTrip < rtt { return true }
        anchor = (device, start + rtt / 2, rtt, now)
        return true
    }

    /// Keeps an uncalibrated clock distinct from demonstrably stale or impossible media.
    func deliveryTime(_ microseconds: UInt64, now: TimeInterval) -> DeliveryTime {
        guard microseconds > 0, microseconds <= UInt64(Int64.max) else { return .invalid }
        guard let anchor, now - anchor.observed <= Self.anchorLifetime else { return .uncorrelated }
        let snapshot = AudioCaptureClockSnapshot(id: id, sourceAnchor: anchor.device,
            uptimeAnchor: anchor.host, relativeRate: 1)
        let timing = CapturedAudioFrameTiming(sourceStartedAt: Double(microseconds) / 1_000_000, clock: snapshot)
        guard let uptime = timing.capturedAt, uptime <= now, now - uptime <= 1 else { return .invalid }
        return .captured(timing)
    }
}
