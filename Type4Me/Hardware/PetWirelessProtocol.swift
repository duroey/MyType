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
    /// Older boards echo this ordinary ping; capable boards also enable bounded JPEG fragments.
    static let featureProbe = Data("PETFEAT1".utf8)

    /// Session bounds shared by the serial writer and its outstanding probe ledger.
    enum Transport {
        static let peerTimeout: TimeInterval = 5
        static let writeTimeout: TimeInterval = 5
        static let probeInterval: TimeInterval = 1
        static let minimumProbeSpacing: TimeInterval = 0.1
        // At most 51 probes can be sent during the five-second lifetime, including both ends.
        static let maximumProbes = 64
    }

    enum Kind: UInt8 {
        case state = 1, subscriptions, jpeg, pcm, ping, pong, diagnostics, jpegChunk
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
             .pong where size == 16,
             .diagnostics where size == PetWirelessSessionReport.byteCount,
             .jpegChunk where (PetWirelessJPEGAssembler.headerSize + 1...PetWirelessJPEGAssembler.headerSize
                + PetWirelessJPEGAssembler.maximumChunkBytes).contains(size): return (kind, size)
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

/// Tracks missing 10 ms DMA blocks in one recording using the Pet's sample clock.
struct PetWirelessPCMContinuity {
    enum Delivery: Equatable {
        case deliver(missingSamples: Int)
        case awaitSuccessor
        case duplicate
        case interrupted
    }

    private static let samplesPerBlock = 160
    private static let blockUS: Int64 = 10_000
    /// Permit up to 60 ms of missing input in any rolling second.
    private static let lossBudget = 6
    private static let windowUS: UInt64 = 1_000_000
    private var lastCaptureUS: UInt64?
    private var expectedUS: Int64 = 0
    private var losses: [(time: UInt64, blocks: Int)] = []
    private(set) var receivedPackets = 0
    private(set) var missingSamples = 0
    private(set) var lastOffsetUS: Int64 = 0

    /// Confirms a possible gap against one successor before changing the recording timeline.
    /// Args:
    ///   captured: First sample on the device clock, already checked by the session clock.
    ///   sampleCount: Real samples in this packet.
    ///   successorUS: Next packet's first-sample time; an equal timestamp is only a duplicate.
    ///   finalize: Flush without a successor at a bounded deadline or stop. In that case the
    ///     single timestamp is the best available estimate and cannot disambiguate ISR delay.
    /// Returns: Silence preceding real samples, a state-preserving request for one successor,
    ///   or rejection. Awaiting never advances the cadence, counters, or rolling loss budget.
    mutating func accept(captured: UInt64, sampleCount: Int, successorUS: UInt64? = nil,
                         finalize: Bool = false) -> Delivery {
        guard sampleCount > 0, sampleCount <= PetWirelessProtocol.maxPCM / MemoryLayout<Int16>.size else {
            return .interrupted
        }
        let duration = Int64(sampleCount) * 1_000_000 / 16_000
        guard captured > 0, captured <= UInt64(Int64.max - duration) else {
            return .interrupted
        }
        if let successorUS {
            guard successorUS >= captured, successorUS <= UInt64(Int64.max) else { return .interrupted }
        }
        let start = Int64(captured)
        var missing = 0
        if let lastCaptureUS {
            if captured == lastCaptureUS { return .duplicate }
            guard captured > lastCaptureUS else { return .interrupted }
            let observedOffset = start - expectedUS
            var confirmedOffset = observedOffset
            if observedOffset >= Self.blockUS / 2 {
                if let successorUS, successorUS > captured {
                    // Only the delay shared by both packets is evidence of missing samples.
                    // For t, t+16 ms, t+20 ms the offsets are +6 ms and zero, not a lost block.
                    let successorOffset = Int64(successorUS) - expectedUS - duration
                    confirmedOffset = min(observedOffset, successorOffset)
                } else if !finalize {
                    // A monotonic successor cannot recover more than this packet's duration.
                    // Reject only when even that best case necessarily exceeds the total budget.
                    if Self.missingBlocks(for: observedOffset - duration + 1) > Int64(Self.lossBudget) {
                        lastOffsetUS = observedOffset
                        return .interrupted
                    }
                    return .awaitSuccessor
                }
            }
            lastOffsetUS = observedOffset
            let blocks = Self.missingBlocks(for: confirmedOffset)
            if blocks > 0 {
                guard blocks <= Int64(Self.lossBudget) else { return .interrupted }
                let recentLosses = losses.filter { captured - $0.time < Self.windowUS }
                guard recentLosses.reduce(0, { $0 + $1.blocks }) + Int(blocks) <= Self.lossBudget else {
                    return .interrupted
                }
                losses = recentLosses
                losses.append((captured, Int(blocks)))
                missing = Int(blocks) * Self.samplesPerBlock
                missingSamples += missing
            }
        }
        lastCaptureUS = captured
        expectedUS = start + duration
        receivedPackets += 1
        return .deliver(missingSamples: missing)
    }

    /// Rounds a confirmed positive offset without overflowing when an input is extreme.
    /// Args: offset: Shared source-clock delay in microseconds.
    /// Returns: Whole missing DMA blocks; sub-half-block jitter contributes no loss.
    private static func missingBlocks(for offset: Int64) -> Int64 {
        guard offset >= blockUS / 2 else { return 0 }
        return offset / blockUS + (offset % blockUS >= blockUS / 2 ? 1 : 0)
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
    private struct Probe {
        let token: UInt64
        let sentAt: TimeInterval
        let barrier: UInt64
    }
    private var probes: [Probe] = []
    private var nextToken: UInt64 = 0
    private var anchor: (device: Double, host: Double, roundTrip: Double, observed: Double)?
    private(set) var lastReply: TimeInterval?
    private(set) var lastReplyBarrier: UInt64 = 0
    var outstandingProbeCount: Int { probes.count }

    /// Registers a probe only when its bytes are actually submitted to the serial transport.
    /// Args:
    ///   now: Actual send time, kept separately from the opaque identifier for RTT estimation.
    ///   barrier: Latest subscription generation already sent before this probe.
    /// Returns: A unique echo token, including when several requests share a clock tick.
    mutating func ping(at now: TimeInterval, barrier: UInt64 = 0) -> Data {
        probes.removeAll { now - $0.sentAt >= PetWirelessProtocol.Transport.peerTimeout }
        if probes.count >= PetWirelessProtocol.Transport.maximumProbes { probes.removeFirst() }
        nextToken &+= 1
        probes.append(Probe(token: nextToken, sentAt: now, barrier: barrier))
        return PetWirelessProtocol.timeBytes(nextToken)
    }

    /// Records liveness separately from whether the exchange was precise enough for media.
    /// Args: data: Echo and device timestamp. now: Monotonic receive time.
    /// Returns: True for one unexpired, actually sent probe; replayed or unknown echoes are ignored.
    mutating func pong(_ data: Data, now: TimeInterval) -> Bool {
        probes.removeAll { now - $0.sentAt >= PetWirelessProtocol.Transport.peerTimeout }
        guard data.count == 16,
              let index = probes.firstIndex(where: { $0.token == PetWirelessProtocol.readTime(data) }) else { return false }
        let probe = probes[index]
        let rtt = now - probe.sentAt
        guard rtt >= 0, rtt.isFinite else { return false }
        probes.remove(at: index)
        lastReply = now
        lastReplyBarrier = probe.barrier
        let deviceUS = PetWirelessProtocol.readTime(data.suffix(8))
        guard deviceUS > 0, deviceUS <= UInt64(Int64.max), rtt <= Self.maximumRoundTrip else { return true }
        let device = Double(deviceUS) / 1_000_000
        if let anchor, now - anchor.observed < Self.anchorLifetime / 2, anchor.roundTrip < rtt { return true }
        anchor = (device, probe.sentAt + rtt / 2, rtt, now)
        return true
    }

    /// Keeps an uncalibrated clock distinct from demonstrably stale or impossible media.
    /// Args: microseconds: Original capture time. now: Current host uptime.
    ///   maximumAge: Bounded recording catch-up window; visual and metering consumers keep one second.
    func deliveryTime(_ microseconds: UInt64, now: TimeInterval, maximumAge: TimeInterval = 1) -> DeliveryTime {
        guard microseconds > 0, microseconds <= UInt64(Int64.max) else { return .invalid }
        guard let anchor, now - anchor.observed <= Self.anchorLifetime else { return .uncorrelated }
        let snapshot = AudioCaptureClockSnapshot(id: id, sourceAnchor: anchor.device,
            uptimeAnchor: anchor.host, relativeRate: 1)
        let timing = CapturedAudioFrameTiming(sourceStartedAt: Double(microseconds) / 1_000_000, clock: snapshot)
        guard maximumAge.isFinite, maximumAge >= 0,
              let uptime = timing.capturedAt, now - uptime <= maximumAge else { return .invalid }
        // An asymmetric round trip can put a current sample slightly ahead of its midpoint estimate.
        // It is usable for sound or preview, but has no trustworthy time for lip/voice matching.
        if uptime > now { return uptime - now <= anchor.roundTrip / 2 ? .uncorrelated : .invalid }
        return .captured(timing)
    }
}
