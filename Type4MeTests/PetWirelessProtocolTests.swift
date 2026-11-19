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
        let interrupted = expectation(description: "a missing run of samples invalidates its recording")
        let cam = try XCTUnwrap(link.subscribeCamera({ data, _ in
            XCTAssertEqual(data, validFrame); video.fulfill()
        }, disconnected: { XCTFail("released camera disconnected twice") }))
        _ = try XCTUnwrap(link.subscribeMicrophone({ data, _ in
            XCTAssertEqual(data, pcm); audio.fulfill()
        }, disconnected: { interrupted.fulfill() }))
        await fulfillment(of: [state, mask, video, audio], timeout: 2)
        link.unsubscribe(cam)
        await fulfillment(of: [justMic], timeout: 2)
        try await Task.sleep(for: .milliseconds(90))
        let later = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000) - 1_000
        peer.send(.pcm, wire.timeBytes(later) + pcm)
        await fulfillment(of: [interrupted], timeout: 2)
        XCTAssertTrue(link.isConnected)
        let lost = expectation(description: "new mic invalidated on physical disconnect")
        _ = try XCTUnwrap(link.subscribeMicrophone({ _, _ in }, disconnected: { lost.fulfill() }))
        peer.cancel()
        await fulfillment(of: [lost], timeout: 3)
        XCTAssertFalse(link.isConnected)
        XCTAssertNil(link.sourceIdentity)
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
