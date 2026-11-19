import Foundation
import Network
import XCTest
@testable import Type4Me

final class PetWirelessProtocolTests: XCTestCase {
    func testWirelessStatusUsesTheCurrentlySelectedLanguage() {
        XCTAssertEqual(PetWirelessLink.Status.connected.caption(in: "zh"), "小狗已通过 Wi-Fi 连接")
        XCTAssertEqual(PetWirelessLink.Status.connected.caption(in: "en"), "Pet connected over Wi-Fi")
        XCTAssertNotEqual(PetWirelessLink.Status.waiting.caption(in: "zh"), PetWirelessLink.Status.waiting.caption(in: "en"))
    }

    func testLongestPairingRoundTripUsesOrderedID10Chunks() throws {
        let key = Data(0..<32)
        let host = String(repeating: "p", count: 63) + "." + String(repeating: "a", count: 57) + ".local"
        let blob = try PetWirelessProtocol.pairingBlob(ssid: String(repeating: "s", count: 32),
            password: String(repeating: "f", count: 64), host: host, key: key)
        let reports = PetWirelessProtocol.pairingReports(blob: blob, transaction: 79)
        XCTAssertEqual(reports.first?.prefix(6), [10, 80, 87, 1, 1, 79])
        XCTAssertEqual(reports.last?.prefix(9), [10, 80, 87, 1, 3, 79, 0, 0, 0])
        var assembled = Data()
        for report in reports.dropFirst().dropLast() {
            XCTAssertEqual(report.count, 64)
            XCTAssertEqual(Int(report[6]) | Int(report[7]) << 8, assembled.count)
            XCTAssertEqual(report[5], 79)
            assembled.append(contentsOf: report[9..<9 + Int(report[8])])
        }
        XCTAssertEqual(assembled, blob)
        XCTAssertEqual(assembled.suffix(32), key)
        for bad in ["desk.example.com", "-bad.local", "10.1.1.256", "mac.local:123", "01.2.3.4"] {
            XCTAssertThrowsError(try PetWirelessProtocol.pairingBlob(ssid: "wifi", password: "", host: bad, key: key))
        }
        XCTAssertThrowsError(try PetWirelessProtocol.pairingBlob(ssid: "wifi", password: "short", host: host, key: key))
    }

    func testRejectsUnboundedLengthsWrongDirectionsAndUntrustedClocks() {
        let wire = PetWirelessProtocol.self
        for bad in [[80,87,1,3,255,255,255,255], [80,87,1,4,0,0,0,11], [80,87,1,1,0,0,0,64], [80,87,2,6,0,0,0,16]] {
            XCTAssertNil(wire.incomingHeader(Data(bad.map(UInt8.init))))
        }
        var clock = PetWirelessClock()
        guard case .uncorrelated = clock.deliveryTime(2_000_000, now: 3) else { return XCTFail() }
        var echo = clock.ping(at: 3)
        echo.append(wire.timeBytes(2_000_000))
        XCTAssertTrue(clock.pong(echo, now: 3.02))
        guard case .captured(let value) = clock.deliveryTime(2_000_000, now: 3.02) else { return XCTFail() }
        XCTAssertEqual(value.capturedAt ?? 0, 3.01, accuracy: 0.00001)
        guard case .uncorrelated = clock.deliveryTime(2_015_000, now: 3.02),
              case .invalid = clock.deliveryTime(2_050_000, now: 3.02) else {
            return XCTFail("Only a future estimate inside round-trip uncertainty can supply untimed media")
        }
        guard case .invalid = clock.deliveryTime(0, now: 3.02),
              case .invalid = clock.deliveryTime(20_000_000, now: 3.02),
              case .invalid = clock.deliveryTime(2_000_000, now: 5),
              case .uncorrelated = clock.deliveryTime(2_000_000, now: 12) else { return XCTFail() }
        var slow = PetWirelessClock()
        var late = slow.ping(at: 5)
        late.append(wire.timeBytes(4_000_000))
        XCTAssertTrue(slow.pong(late, now: 5.2))
        guard case .uncorrelated = slow.deliveryTime(4_000_000, now: 5.2) else { return XCTFail() }
    }

    /// A live peer may take longer than the probe interval without losing its session.
    func testDelayedPongSurvivesTheNextProbeAndTokensNeverCollide() {
        let wire = PetWirelessProtocol.self
        var clock = PetWirelessClock()
        let first = clock.ping(at: 10)
        let sameInstant = clock.ping(at: 10)
        XCTAssertNotEqual(first, sameInstant, "Two leases in one clock tick need distinct probes")
        _ = clock.ping(at: 11)
        XCTAssertTrue(clock.pong(first + wire.timeBytes(8_000_000), now: 11.1))
        XCTAssertEqual(clock.lastReply, 11.1)
        XCTAssertFalse(clock.pong(first + wire.timeBytes(8_000_000), now: 11.2), "No replay refresh")
        XCTAssertTrue(clock.pong(sameInstant + wire.timeBytes(8_100_000), now: 11.3))
        guard case .uncorrelated = clock.deliveryTime(8_100_000, now: 11.3) else {
            return XCTFail("Slow liveness replies are not precise capture-clock anchors")
        }
    }

    /// Pending probes expire and have finite storage even during pathological lease churn.
    func testProbeStorageAndLateRepliesRemainBounded() {
        var clock = PetWirelessClock()
        let expired = clock.ping(at: 1)
        XCTAssertFalse(clock.pong(expired + PetWirelessProtocol.timeBytes(1), now: 7))
        let evicted = clock.ping(at: 8)
        var last = Data()
        for _ in 0..<128 { last = clock.ping(at: 8) }
        XCTAssertFalse(clock.pong(evicted + PetWirelessProtocol.timeBytes(1), now: 8.01))
        XCTAssertTrue(clock.pong(last + PetWirelessProtocol.timeBytes(1), now: 8.01))
    }

    /// Real TLS replies delayed beyond one probe period still keep the return path alive.
    func testLoopbackDelayedPongsDoNotLookLikeADeadPeer() async throws {
        let key = Data(repeating: 21, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        var first = true
        peer.start { kind, body in
            guard kind == PetWirelessProtocol.Kind.ping.rawValue else { return }
            let delay = first ? 0.0 : 1.65
            first = false
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
                peer.send(.pong, body + PetWirelessProtocol.timeBytes(sampled))
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let lease = try XCTUnwrap(link.subscribeCamera({ _, _ in }, disconnected: {
            XCTFail("A valid 1.65-second PONG must refresh liveness")
        }))
        try await Task.sleep(for: .milliseconds(6_300))
        XCTAssertTrue(link.isConnected)
        link.unsubscribe(lease)
    }

    /// A callback can create many independent consumers before any write completion runs.
    func testReentrantSubscriptionBurstDoesNotCloseHealthyTransport() async throws {
        let key = Data(repeating: 22, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        var cameraRequested = false
        peer.start { kind, body in
            if kind == PetWirelessProtocol.Kind.subscriptions.rawValue { cameraRequested = body == Data([1]) }
            guard kind == PetWirelessProtocol.Kind.ping.rawValue else { return }
            let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
            peer.send(.pong, body + PetWirelessProtocol.timeBytes(sampled))
            if cameraRequested, body != PetWirelessProtocol.featureProbe {
                cameraRequested = false
                peer.send(.jpeg, PetWirelessProtocol.timeBytes(sampled) + Data([0xff, 0xd8, 0xff, 0xd9]))
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let created = expectation(description: "eight subscribers survive one serial-queue turn")
        let lock = NSLock()
        var leases: [UUID] = []
        var didCreate = false
        let camera = try XCTUnwrap(link.subscribeCamera({ _, _ in
            guard !didCreate else { return }
            didCreate = true
            let new = (0..<8).compactMap { _ in
                link.subscribeMicrophoneLevels({ _, _ in }, disconnected: {
                    XCTFail("Local control bursts cannot count as remote connection failures")
                })
            }
            lock.withLock { leases = new }
            XCTAssertEqual(new.count, 8)
            XCTAssertTrue(link.isConnected)
            created.fulfill()
        }, disconnected: { XCTFail("The original lease must also survive") }))
        await fulfillment(of: [created], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(link.isConnected)
        for id in lock.withLock({ leases }) { link.unsubscribe(id) }
        link.unsubscribe(camera)
    }

    /// An old outstanding echo is liveness evidence, never permission for a newer consumer.
    func testOldPongCannotOpenANewSubscriptionBarrier() async throws {
        let wire = PetWirelessProtocol.self, key = Data(repeating: 23, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        let lock = NSLock()
        var probes: [Data] = [], first = true
        peer.start { kind, body in
            guard kind == wire.Kind.ping.rawValue, body != Data("PETFEAT1".utf8) else { return }
            if first {
                first = false
                peer.send(.pong, body + wire.timeBytes(UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)))
            } else { lock.withLock { probes.append(body) } }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let olderProbe = await eventually { lock.withLock { !probes.isEmpty } }
        XCTAssertTrue(olderProbe)
        let received = expectation(description: "only post-subscription media delivered")
        let fresh = Data([0xff, 0xd8, 0xff, 0xd9])
        let lease = try XCTUnwrap(link.subscribeCamera({ data, _ in
            XCTAssertEqual(data, fresh)
            received.fulfill()
        }, disconnected: { XCTFail("Valid old echoes must not disconnect the session") }))
        let newProbe = await eventually { lock.withLock { probes.count >= 2 } }
        XCTAssertTrue(newProbe)
        let echoes = lock.withLock { probes }
        guard echoes.count >= 2 else { return }
        let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        peer.send(.pong, wire.featureProbe + wire.timeBytes(sampled))
        peer.send(.jpeg, wire.timeBytes(sampled) + Data([0xff, 0xd8, 0x00, 0xd9]))
        peer.send(.pong, echoes[0] + wire.timeBytes(sampled))
        peer.send(.jpeg, wire.timeBytes(sampled) + Data([0xff, 0xd8, 0x00, 0xd9]))
        try await Task.sleep(for: .milliseconds(40))
        let later = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        peer.send(.pong, echoes[1] + wire.timeBytes(later))
        peer.send(.jpeg, wire.timeBytes(later) + fresh)
        await fulfillment(of: [received], timeout: 2)
        link.unsubscribe(lease)
    }

    /// A writable TCP socket with no further valid echo must still release consumers promptly.
    func testActualMissingPongsStillEndTheSession() async throws {
        let key = Data(repeating: 24, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        var first = true
        peer.start { kind, body in
            guard kind == PetWirelessProtocol.Kind.ping.rawValue, first else { return }
            first = false
            peer.send(.pong, body + PetWirelessProtocol.timeBytes(UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)))
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let ended = expectation(description: "dead return path revoked camera")
        _ = try XCTUnwrap(link.subscribeCamera({ _, _ in }, disconnected: { ended.fulfill() }))
        await fulfillment(of: [ended], timeout: 6)
        XCTAssertFalse(link.isConnected)
        XCTAssertEqual(link.lastSessionEnd?.reason, .pongTimeout)
        XCTAssertGreaterThanOrEqual(link.lastSessionEnd?.sincePongMS ?? 0, 5_000)
        XCTAssertGreaterThanOrEqual(link.lastSessionEnd?.durationMS ?? 0, 5_000)
    }

    /// Capability records use shared strict lengths, and cannot request arbitrary allocations.
    func testCapabilityRecordBoundsAndLegacyEchoShape() {
        let wire = PetWirelessProtocol.self
        XCTAssertEqual(wire.featureProbe, Data("PETFEAT1".utf8))
        for (kind, sizes) in [(wire.Kind.diagnostics, [31, 32, 33]),
                               (wire.Kind.jpegChunk, [16, 17, 2064, 2065])] {
            for size in sizes {
                let parsed = wire.incomingHeader(Data(wire.frame(kind, Data(repeating: 0, count: size)).prefix(8)))
                let valid = kind == .diagnostics ? size == 32 : (17...2064).contains(size)
                XCTAssertEqual(parsed != nil, valid)
            }
        }
        var clock = PetWirelessClock()
        let ordinary = clock.ping(at: 2, barrier: 4)
        XCTAssertFalse(clock.pong(wire.featureProbe + wire.timeBytes(1_000_000), now: 2.01))
        XCTAssertNil(clock.lastReply)
        XCTAssertTrue(clock.pong(ordinary + wire.timeBytes(1_000_000), now: 2.02))
        XCTAssertEqual(clock.lastReplyBarrier, 4)
    }

    /// Audio catch-up retains original timing without broadening freshness for images or meters.
    func testRecordingRecoveryAgeDoesNotRelaxTheDefaultClockGate() {
        var clock = PetWirelessClock()
        let echo = clock.ping(at: 3) + PetWirelessProtocol.timeBytes(2_000_000)
        XCTAssertTrue(clock.pong(echo, now: 3.02))
        guard case .invalid = clock.deliveryTime(2_000_000, now: 4.62),
              case .captured(let timing) = clock.deliveryTime(2_000_000, now: 4.62,
                maximumAge: PetWirelessPCMQueue.recoveryWindow),
              case .invalid = clock.deliveryTime(2_000_000, now: 5.6,
                maximumAge: PetWirelessPCMQueue.recoveryWindow),
              case .invalid = clock.deliveryTime(20_000_000, now: 4.62,
                maximumAge: PetWirelessPCMQueue.recoveryWindow) else { return XCTFail() }
        XCTAssertEqual(timing.capturedAt ?? 0, 3.01, accuracy: 0.00001)
    }

    /// A brief network stall delivers every original sample to dictation, but not to the live meter.
    func testRecordingRecoversOriginalPCMWithA1650MillisecondArrivalPause() async throws {
        let wire = PetWirelessProtocol.self, key = Data(repeating: 27, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        let expected = (0...160).map { Data(repeating: UInt8($0 + 1), count: 320) }
        var armed = false, sent = false
        peer.start { kind, body in
            if kind == wire.Kind.subscriptions.rawValue, body == Data([2]) { armed = true }
            guard kind == wire.Kind.ping.rawValue else { return }
            let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
            peer.send(.pong, body + wire.timeBytes(sampled))
            guard body != wire.featureProbe, armed, !sent else { return }
            sent = true
            peer.send(.pcm, wire.timeBytes(sampled) + expected[0])
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.65) {
                for index in 1...160 {
                    peer.send(.pcm, wire.timeBytes(sampled + UInt64(index) * 10_000) + expected[index])
                }
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let complete = expectation(description: "all 161 real DMA blocks retain their positions")
        let lock = NSLock()
        var recording: [Data] = [], metered: [Data] = [], oldestRecoveredAge: TimeInterval = 0
        let owner = try XCTUnwrap(link.subscribeMicrophone({ data, timing in
            let count = lock.withLock {
                recording.append(data)
                if recording.count == 2, let captured = timing?.capturedAt {
                    oldestRecoveredAge = ProcessInfo.processInfo.systemUptime - captured
                }
                return recording.count
            }
            if count == expected.count { complete.fulfill() }
        }, disconnected: { XCTFail("A 1.65s transport stall with complete source samples is recoverable") }))
        let meter = try XCTUnwrap(link.subscribeMicrophoneLevels({ data, _ in
            lock.withLock { metered.append(data) }
        }, disconnected: { XCTFail("Meter ownership remains independent of catch-up") }))
        await fulfillment(of: [complete], timeout: 4)
        link.unsubscribe(owner)
        link.unsubscribe(meter)
        lock.withLock {
            XCTAssertEqual(recording, expected)
            XCTAssertGreaterThan(oldestRecoveredAge, 1.5)
            XCTAssertLessThan(metered.count, expected.count - 40)
            XCTAssertTrue(metered.contains(expected.last!))
        }
        XCTAssertTrue(link.isConnected)
    }

    /// Semantic events survive a local update burst in their original order and bounded log.
    func testStateBurstPreservesDistinctEventsWithoutClosing() async throws {
        let wire = PetWirelessProtocol.self, key = Data(repeating: 25, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        let lock = NSLock()
        var events: [UInt32] = [], features = 0
        let delivered = expectation(description: "all forty independent events")
        peer.start { kind, body in
            if kind == wire.Kind.ping.rawValue {
                if body == wire.featureProbe { lock.withLock { features += 1 } }
                peer.send(.pong, body + wire.timeBytes(UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)))
            } else if kind == wire.Kind.state.rawValue, body.count == 64, body[23] != 0 {
                let sequence = body[24..<28].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let count = lock.withLock { events.append(sequence); return events.count }
                if count == 40 { delivered.fulfill() }
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        for sequence: UInt32 in 1...40 {
            let activity = CompanionActivity(lifecycle: .success, agent: .none, event: .success,
                                             eventSequence: sequence, hostEpoch: 17)
            link.update(snapshot: HardwareCompanionSnapshot.resting.withActivity(activity),
                        enabled: true, pairedID: "test-pet")
        }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(lock.withLock { events }, Array(UInt32(1)...40))
        XCTAssertEqual(lock.withLock { features }, 1)
        XCTAssertTrue(link.isConnected)
    }

    /// The first bad record cause survives the later cancellation callback and contains no address.
    func testSessionEndRetainsTheFirstProtocolFailure() async throws {
        let wire = PetWirelessProtocol.self, key = Data(repeating: 26, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        peer.start { kind, body in
            if kind == wire.Kind.ping.rawValue {
                peer.send(.pong, body + wire.timeBytes(UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)))
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        peer.send(.state, Data(repeating: 0, count: 64))
        let ended = await eventually { !link.isConnected }
        XCTAssertTrue(ended)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(link.lastSessionEnd?.reason, .invalidHeader)
        XCTAssertEqual(link.lastSessionEnd?.errorDomain, "none")
        XCTAssertEqual(link.lastSessionEnd?.errorCode, 0)
    }

    /// Fragment storage belongs to the current camera ownership; PCM can pass between fragments.
    func testChunkedJPEGDoesNotSurviveTheLastCameraLease() async throws {
        let wire = PetWirelessProtocol.self, key = Data(repeating: 28, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        let lock = NSLock()
        let captured: UInt64 = 7_000_000
        let jpeg = Data([0xff, 0xd8, 11, 22, 33, 44, 0xff, 0xd9])
        var probes = 0, features = 0, markers: [UInt8] = [], frames: [Data] = []
        peer.start { kind, body in
            guard kind == wire.Kind.ping.rawValue else { return }
            if body == wire.featureProbe {
                lock.withLock { features += 1 }
                peer.send(.pong, body + wire.timeBytes(captured))
                return
            }
            // A deliberately slow echo has no precise clock anchor. The constant fixture clock
            // leaves the lease reset itself, not a newer timestamp, responsible for isolation.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                peer.send(.pong, body + wire.timeBytes(captured))
                lock.withLock { probes += 1 }
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let meter = try XCTUnwrap(link.subscribeMicrophoneLevels({ data, _ in
            if let marker = data.first { lock.withLock { markers.append(marker) } }
        }, disconnected: { XCTFail("Camera framing must not revoke the independent meter") }))
        let metering = await eventually { lock.withLock { probes >= 2 && features == 1 } }
        XCTAssertTrue(metering)

        /// Encodes one bounded synthetic fragment using the real wire framing.
        func chunk(_ offset: Int) -> Data {
            wire.timeBytes(captured)
                + withUnsafeBytes(of: UInt32(jpeg.count).bigEndian) { Data($0) }
                + withUnsafeBytes(of: UInt32(offset).bigEndian) { Data($0) }
                + jpeg.subdata(in: offset..<offset + 4)
        }
        /// A following PCM marker proves that the earlier fragment was consumed on the same stream.
        func marker(_ value: UInt8) { peer.send(.pcm, wire.timeBytes(captured) + Data([value, 0])) }
        let receive: PetWirelessLink.Receiver = { data, _ in lock.withLock { frames.append(data) } }
        peer.send(.jpegChunk, chunk(0))
        marker(1)
        let noOwner = await eventually { lock.withLock { markers.contains(1) } }
        XCTAssertTrue(noOwner)
        let first = try XCTUnwrap(link.subscribeCamera(receive, disconnected: { XCTFail() }))
        let firstGate = await eventually { lock.withLock { probes >= 3 } }
        XCTAssertTrue(firstGate)
        peer.send(.jpegChunk, chunk(4))
        marker(2)
        let noCachedFrame = await eventually { lock.withLock { markers.contains(2) } }
        XCTAssertTrue(noCachedFrame)
        XCTAssertTrue(lock.withLock { frames.isEmpty }, "No image bytes may be cached without camera ownership")

        peer.send(.jpegChunk, chunk(0))
        marker(3)
        let halfReceived = await eventually { lock.withLock { markers.contains(3) } }
        XCTAssertTrue(halfReceived)
        link.unsubscribe(first)
        let second = try XCTUnwrap(link.subscribeCamera(receive, disconnected: { XCTFail() }))
        let secondGate = await eventually { lock.withLock { probes >= 4 } }
        XCTAssertTrue(secondGate)
        peer.send(.jpegChunk, chunk(4))
        marker(4)
        let oldTailConsumed = await eventually { lock.withLock { markers.contains(4) } }
        XCTAssertTrue(oldTailConsumed)
        XCTAssertTrue(lock.withLock { frames.isEmpty }, "A new camera lease must not complete an abandoned frame")
        peer.send(.jpegChunk, chunk(0))
        peer.send(.jpegChunk, chunk(4))
        marker(5)
        let complete = await eventually { lock.withLock { markers.contains(5) } }
        XCTAssertTrue(complete)
        XCTAssertEqual(lock.withLock { frames }, [jpeg])
        link.unsubscribe(second)
        link.unsubscribe(meter)
        XCTAssertTrue(link.isConnected)
    }

    /// Missing samples have a finite budget; repeated prompts or reconnects do not share that budget.
    func testRecordingContinuityRejectsRepeatedExcessiveLossAndBackwardsTime() {
        var recording = PetWirelessPCMContinuity()
        var captured: UInt64 = 1_000_000
        XCTAssertEqual(recording.accept(captured: captured, sampleCount: 160, finalize: true), .deliver(missingSamples: 0))
        XCTAssertEqual(recording.accept(captured: captured, sampleCount: 160, finalize: true), .duplicate)
        for _ in 0..<6 {
            captured += 20_000
            XCTAssertEqual(recording.accept(captured: captured, sampleCount: 160, finalize: true), .deliver(missingSamples: 160))
        }
        XCTAssertEqual(recording.accept(captured: captured + 20_000, sampleCount: 160, finalize: true), .interrupted)
        for _ in 0..<101 {
            captured += 10_000
            XCTAssertEqual(recording.accept(captured: captured, sampleCount: 160, finalize: true), .deliver(missingSamples: 0))
        }
        captured += 20_000
        XCTAssertEqual(recording.accept(captured: captured, sampleCount: 160, finalize: true), .deliver(missingSamples: 160))
        XCTAssertEqual(recording.accept(captured: captured - 1, sampleCount: 160, finalize: true), .interrupted)
        XCTAssertEqual(recording.accept(captured: captured + 90_000, sampleCount: 160, finalize: true), .interrupted)
        XCTAssertEqual(recording.accept(captured: UInt64.max, sampleCount: Int.max, finalize: true), .interrupted)
    }

    /// Uses an encrypted loopback peer with synthetic media. Never opens a camera or microphone.
    func testAuthenticatedStateAndIndependentMediaSubscriptions() async throws {
        let wire = PetWirelessProtocol.self
        let key = Data(repeating: 0x65, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let didListen = await eventually { link.listeningPort != nil }
        XCTAssertTrue(didListen)
        let port = try XCTUnwrap(link.listeningPort)
        let state = expectation(description: "same ID1 state as USB")
        let mask = expectation(description: "both inputs requested")
        let justMic = expectation(description: "unsubscribing camera keeps mic")
        let validFrame = Data([0xff, 0xd8, 0xff, 0xd9])
        let pcm = Data([0x2a, 0, 0xd6, 0xff])
        let peer = WirelessTestPeer(port: port, key: key)
        var sawState = false
        var subscribedBoth = false
        var sendMediaAfterEcho = false
        let meterProbe = expectation(description: "new meter's probe actually sent")
        let probeLock = NSLock()
        var awaitMeterProbe = false
        peer.start { kind, body in
            switch kind {
            case 1:
                if !sawState {
                    sawState = true
                    XCTAssertEqual(body.count, 64)
                    XCTAssertEqual(Array(body.prefix(8)), Array(HardwareCompanionSnapshot.resting.featureReport(
                        enabled: true, stateRevision: 1, heartbeatSequence: 1).prefix(8)))
                    state.fulfill()
                }
            case 5:
                let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
                peer.send(.pong, body + wire.timeBytes(sampled))
                guard body != wire.featureProbe else { break }
                if probeLock.withLock({
                    guard awaitMeterProbe else { return false }
                    awaitMeterProbe = false
                    return true
                }) { meterProbe.fulfill() }
                if sendMediaAfterEcho {
                    sendMediaAfterEcho = false
                    // An existing subscriber may have queued older PCM/JPEG on the Pet before the echo.
                    peer.send(.pcm, wire.timeBytes(sampled - 1) + Data([0, 0]))
                    peer.send(.pcm, wire.timeBytes(sampled + 60_000_000) + Data([0, 0]))
                    peer.send(.jpeg, wire.timeBytes(sampled) + validFrame)
                    peer.send(.pcm, wire.timeBytes(sampled) + pcm)
                }
            case 2 where body == Data([3]) && !subscribedBoth:
                subscribedBoth = true
                sendMediaAfterEcho = true
                mask.fulfill()
                // Media already in flight when a new microphone owner subscribed.
                peer.send(.pcm, wire.timeBytes(0) + Data([0, 0]))
            case 2 where body == Data([2]) && subscribedBoth:
                subscribedBoth = false
                justMic.fulfill()
            default: break
            }
        }
        defer { peer.cancel() }
        let authenticated = await eventually { link.isConnected }
        XCTAssertTrue(authenticated)
        guard authenticated else { return }
        XCTAssertEqual(link.sourceIdentity, "test-pet")
        let video = expectation(description: "JPEG received")
        let audio = expectation(description: "PCM received")
        let interrupted = expectation(description: "a long missing run invalidates only its recording")
        let cam = try XCTUnwrap(link.subscribeCamera({ data, _ in
            XCTAssertEqual(data, validFrame); video.fulfill()
        }, disconnected: { XCTFail("released camera disconnected twice") }))
        _ = try XCTUnwrap(link.subscribeMicrophone({ data, _ in
            XCTAssertEqual(data, pcm); audio.fulfill()
        }, disconnected: { interrupted.fulfill() }))
        await fulfillment(of: [state, mask, video, audio], timeout: 2)
        link.unsubscribe(cam)
        await fulfillment(of: [justMic], timeout: 2)
        let levelContinued = expectation(description: "level monitoring still measures real PCM after a recording gap")
        probeLock.withLock { awaitMeterProbe = true }
        let meter = try XCTUnwrap(link.subscribeMicrophoneLevels({ data, _ in
            XCTAssertEqual(data, pcm); levelContinued.fulfill()
        }, disconnected: { XCTFail("A recording gap ended the independent meter") }))
        await fulfillment(of: [meterProbe], timeout: 2)
        try await Task.sleep(for: .milliseconds(90))
        let later = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000) - 1_000
        peer.send(.pcm, wire.timeBytes(later) + pcm)
        await fulfillment(of: [interrupted, levelContinued], timeout: 2)
        link.unsubscribe(meter)
        XCTAssertTrue(link.isConnected)
        let lost = expectation(description: "new mic invalidated on physical disconnect")
        _ = try XCTUnwrap(link.subscribeMicrophone({ _, _ in }, disconnected: { lost.fulfill() }))
        peer.cancel()
        await fulfillment(of: [lost], timeout: 3)
        XCTAssertFalse(link.isConnected)
        XCTAssertNil(link.sourceIdentity)
    }

    /// One missing 10 ms DMA block must keep the real recording on its original timeline.
    func testSingleMissingMicrophoneBlockLeavesRecordingAlive() async throws {
        let wire = PetWirelessProtocol.self
        let key = Data(repeating: 7, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        var arm = false
        let first = Data(repeating: 1, count: 320), second = Data(repeating: 2, count: 320)
        peer.start { kind, body in
            if kind == wire.Kind.subscriptions.rawValue { arm = body == Data([2]); return }
            guard kind == wire.Kind.ping.rawValue else { return }
            let sampled = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
            peer.send(.pong, body + wire.timeBytes(sampled))
            guard arm, body != wire.featureProbe else { return }
            arm = false
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(45)) {
                peer.send(.pcm, wire.timeBytes(sampled + 1_000) + first)
                peer.send(.pcm, wire.timeBytes(sampled + 21_000) + second)
            }
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let complete = expectation(description: "two real blocks and one explicitly untimed silence block")
        var blocks: [Data] = []
        let owner = try XCTUnwrap(link.subscribeMicrophone({ data, timing in
            blocks.append(data)
            if blocks.count == 2 { XCTAssertNil(timing) }
            if blocks.count == 3 { complete.fulfill() }
        }, disconnected: { XCTFail("An isolated missing block ended dictation") }))
        await fulfillment(of: [complete], timeout: 1)
        link.unsubscribe(owner)
        XCTAssertEqual(blocks, [first, Data(repeating: 0, count: 320), second])
        XCTAssertTrue(link.isConnected)
    }

    /// Missing microphone input times out an active recording while control replies remain live.
    func testSilentMicrophoneDoesNotLeavePetStuckInDictation() async throws {
        let key = Data(repeating: 12, count: 32)
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in key }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let peer = WirelessTestPeer(port: try XCTUnwrap(link.listeningPort), key: key)
        defer { peer.cancel() }
        peer.start { kind, body in
            guard kind == PetWirelessProtocol.Kind.ping.rawValue else { return }
            let captured = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
            peer.send(.pong, body + PetWirelessProtocol.timeBytes(captured))
        }
        let ready = await eventually { link.isConnected }
        XCTAssertTrue(ready)
        let interrupted = expectation(description: "recording failed instead of accepting an empty stream")
        _ = try XCTUnwrap(link.subscribeMicrophone({ _, _ in XCTFail("There was no microphone input") },
                                                  disconnected: { interrupted.fulfill() }))
        await fulfillment(of: [interrupted], timeout: 3.5)
        XCTAssertTrue(link.isConnected)
    }

    func testWrongPairingKeyCannotStartMedia() async throws {
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in Data(repeating: 2, count: 32) }
        link.update(snapshot: .resting, enabled: true, pairedID: "test-pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let listening = await eventually { link.listeningPort != nil }
        XCTAssertTrue(listening)
        let port = try XCTUnwrap(link.listeningPort)
        let peer = WirelessTestPeer(port: port, key: Data(repeating: 3, count: 32))
        let failure = expectation(description: "wrong key fails the TLS handshake")
        peer.start(onFailure: { failure.fulfill() }) { _, _ in XCTFail("An unauthenticated peer received data") }
        defer { peer.cancel() }
        await fulfillment(of: [failure], timeout: 3)
        XCTAssertFalse(link.isConnected)
        XCTAssertNil(link.subscribeMicrophone({ _, _ in }, disconnected: {}))
    }

    func testRePairRepairsMissingKeyForTheSamePhysicalDevice() async {
        let lock = NSLock()
        var saved: Data?
        let link = PetWirelessLink(port: .any, loopbackOnly: true) { _ in lock.withLock { saved } }
        link.update(snapshot: .resting, enabled: true, pairedID: "pet")
        defer { link.update(snapshot: .resting, enabled: false, pairedID: nil) }
        let missing = await eventually { link.connectionStatus == .unpaired }
        XCTAssertTrue(missing)
        lock.withLock { saved = Data(repeating: 5, count: 32) }
        link.pairingDidComplete(for: "pet")
        let restarted = await eventually { link.listeningPort != nil }
        XCTAssertTrue(restarted)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }
}

private final class WirelessTestPeer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pet.test.peer")
    private let connection: NWConnection
    private var inbox = Data()

    init(port: NWEndpoint.Port, key: Data) {
        connection = NWConnection(host: "127.0.0.1", port: port,
            using: PetWirelessLink.parameters(key: key, loopbackOnly: true))
    }

    func start(onFailure: @escaping () -> Void = {}, receive: @escaping (UInt8, Data) -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.read(receive) }
            switch state {
            case .failed, .waiting(.tls):
                self?.connection.cancel()
                onFailure()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    /// Parses a coalesced TCP segment independently of the production exact-read implementation.
    private func read(_ receive: @escaping (UInt8, Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, done, error in
            guard let self, error == nil, let data else { return }
            self.inbox.append(data)
            while self.inbox.count >= 8 {
                let start = self.inbox.startIndex
                let count = self.inbox[(start + 4)..<(start + 8)].reduce(0) { $0 * 256 + Int($1) }
                guard count <= 512 else { XCTFail("Mac sent an invalid control frame"); return }
                guard self.inbox.count >= 8 + count else { break }
                receive(self.inbox[start + 3], Data(self.inbox.dropFirst(8).prefix(count)))
                self.inbox.removeFirst(8 + count)
            }
            if !done { self.read(receive) }
        }
    }

    func send(_ kind: PetWirelessProtocol.Kind, _ data: Data) {
        connection.send(content: PetWirelessProtocol.frame(kind, data), completion: .contentProcessed { _ in })
    }

    func cancel() { connection.cancel() }
}
