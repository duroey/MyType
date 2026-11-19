import CoreGraphics
import Foundation
import XCTest
@testable import Type4Me

final class PetWirelessInspectionTests: XCTestCase {
    /// Missing or stale audio must not blank a fresh camera frame, and vice versa.
    func testMediaRemainIndependentAndExpireSeparately() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        fixture.cameras[0].receive(Data([1]), nil)
        XCTAssertNotNil(buffer.sample().image)
        XCTAssertNil(buffer.sample().peak)
        XCTAssertEqual(buffer.sample().audioState, .waiting)

        fixture.now += 0.6
        fixture.microphones[0].receive(Data([0xff, 0x7f]), nil)
        fixture.now += 0.5
        XCTAssertNil(buffer.sample().image)
        XCTAssertNotNil(buffer.sample().peak)
        XCTAssertEqual(buffer.sample().videoState, .waiting)
        XCTAssertEqual(buffer.sample().audioState, .ready)
        buffer.stop()
    }

    /// True link loss releases both leases; the same open inspection can reconnect safely.
    func testReconnectRejectsEveryOldCallback() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        let oldCamera = fixture.cameras[0]
        let oldMicrophone = fixture.microphones[0]
        oldCamera.receive(Data([1]), nil)
        oldMicrophone.receive(Data([0xff, 0x7f]), nil)
        fixture.generation = nil
        oldMicrophone.disconnected()
        XCTAssertEqual(Set(fixture.released), Set([oldCamera.id, oldMicrophone.id]))
        XCTAssertEqual(buffer.sample().videoState, .reconnecting)
        XCTAssertEqual(buffer.sample().audioState, .reconnecting)

        fixture.generation = 2
        buffer.refreshConnection()
        XCTAssertEqual(fixture.cameras.count, 2)
        XCTAssertEqual(fixture.microphones.count, 2)
        oldCamera.receive(Data([1]), nil)
        oldMicrophone.receive(Data([0xff, 0x7f]), nil)
        oldCamera.disconnected()
        XCTAssertNil(buffer.sample().image)
        XCTAssertNil(buffer.sample().peak)
        fixture.cameras[1].receive(Data([1]), nil)
        fixture.microphones[1].receive(Data([0, 0]), nil)
        XCTAssertNotNil(buffer.sample().image)
        XCTAssertEqual(buffer.sample().peak, 0)
        XCTAssertEqual(buffer.sample().audioState, .ready)
        buffer.stop()
        XCTAssertEqual(fixture.released.count, 4)
    }

    /// Repeated notifications do not duplicate capture, and stop never permits resurrection.
    func testStopIsIdempotentAndLateConnectionCannotRestartCapture() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        buffer.start()
        buffer.refreshConnection()
        XCTAssertEqual(fixture.cameras.count, 1)
        XCTAssertEqual(fixture.microphones.count, 1)
        buffer.stop()
        buffer.stop()
        fixture.generation = 2
        buffer.refreshConnection()
        fixture.cameras[0].receive(Data([1]), nil)
        fixture.microphones[0].receive(Data([0xff, 0x7f]), nil)
        fixture.cameras[0].disconnected()
        XCTAssertEqual(fixture.released.count, 2)
        XCTAssertEqual(fixture.cameras.count, 1)
        XCTAssertEqual(buffer.sample().videoState, .ended)
        XCTAssertEqual(buffer.sample().audioState, .ended)
        XCTAssertNil(buffer.sample().image)
        XCTAssertNil(buffer.sample().peak)
    }

    /// Reconnecting does not extend the user's original fifteen-second permission window.
    func testDeadlineReleasesCaptureAndIgnoresLatePackets() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        fixture.now += 14
        fixture.generation = 2
        buffer.refreshConnection()
        XCTAssertEqual(fixture.cameras.count, 2)
        fixture.now += 1
        fixture.cameras[1].receive(Data([1]), nil)
        fixture.microphones[1].receive(Data([0xff, 0x7f]), nil)
        XCTAssertEqual(buffer.sample().videoState, .ended)
        XCTAssertNil(buffer.sample().image)
        XCTAssertNil(buffer.sample().peak)
        buffer.refreshConnection()
        XCTAssertEqual(fixture.released.count, 4)
        XCTAssertEqual(buffer.sample().videoState, .ended)
        XCTAssertNil(buffer.sample().peak)
    }

    /// A disconnect inside subscription creation cannot leak its not-yet-returned lease.
    func testSynchronousDisconnectReleasesReturnedLease() {
        let fixture = InspectionFixture()
        fixture.disconnectDuringCameraSubscription = true
        let buffer = fixture.makeBuffer()
        buffer.start()
        XCTAssertEqual(fixture.cameras.count, 1)
        XCTAssertEqual(fixture.microphones.count, 0)
        XCTAssertEqual(fixture.released, [fixture.cameras[0].id])
        XCTAssertEqual(buffer.sample().videoState, .reconnecting)
        buffer.stop()
        XCTAssertEqual(fixture.released.count, 1)
    }

    /// Empty/corrupt samples never look healthy; valid silence still proves audio is arriving.
    func testInvalidMediaAndSilentPCMHaveDistinctStates() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        fixture.cameras[0].receive(Data([2]), nil)
        fixture.microphones[0].receive(Data(), nil)
        fixture.microphones[0].receive(Data([1]), nil)
        XCTAssertEqual(buffer.sample().videoState, .waiting)
        XCTAssertEqual(buffer.sample().audioState, .waiting)
        fixture.microphones[0].receive(Data([0, 0]), nil)
        XCTAssertEqual(buffer.sample().audioState, .ready)
        XCTAssertEqual(buffer.sample().peak, 0)
        buffer.stop()
    }

    /// Status semantics render in the current language without replacing the live buffer.
    func testCaptionsReflectLanguageAndDoNotCallMissingAudioADisconnect() {
        let fixture = InspectionFixture()
        let buffer = fixture.makeBuffer()
        buffer.start()
        let waiting = buffer.sample()
        XCTAssertEqual(waiting.videoState.caption(for: .video, language: "en"), "Waiting for video…")
        XCTAssertEqual(waiting.audioState.caption(for: .audio, language: AppLanguage.zh.rawValue), "等待小狗的声音…")
        fixture.generation = nil
        buffer.refreshConnection()
        let disconnected = buffer.sample()
        XCTAssertEqual(disconnected.videoState.caption(for: .video, language: "en"), "Connection lost. Reconnecting…")
        XCTAssertEqual(disconnected.audioState.caption(for: .audio, language: AppLanguage.zh.rawValue), "连接已断开，正在重连…")
        buffer.stop()
    }
}

/// Supplies generated pixels and PCM only; no camera, microphone or network is opened.
private final class InspectionFixture {
    struct Lease {
        let id: UUID
        let receive: PetWirelessLink.Receiver
        let disconnected: () -> Void
    }

    var now: TimeInterval = 100
    var generation: UInt64? = 1
    var cameras: [Lease] = []
    var microphones: [Lease] = []
    var released: [UUID] = []
    var disconnectDuringCameraSubscription = false

    /// Builds the production buffer with a deterministic source and a synthetic one-pixel image.
    func makeBuffer() -> PetInspectionBuffer {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        return PetInspectionBuffer(source: .init(connectionGeneration: { self.generation },
            subscribeCamera: { receive, disconnected in
                let lease = Lease(id: UUID(), receive: receive, disconnected: disconnected)
                self.cameras.append(lease)
                if self.disconnectDuringCameraSubscription {
                    self.generation = nil
                    disconnected()
                }
                return lease.id
            }, subscribeMicrophoneLevels: { receive, disconnected in
                let lease = Lease(id: UUID(), receive: receive, disconnected: disconnected)
                self.microphones.append(lease)
                return lease.id
            }, unsubscribe: { self.released.append($0) }), now: { self.now },
            decodeImage: { $0 == Data([1]) ? image : nil })
    }
}
