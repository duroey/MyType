import AVFoundation
import ImageIO
import os
import XCTest
@testable import Type4Me

final class PetWirelessMediaTests: XCTestCase {
    /// A denied microphone permission never opens a network audio subscription.
    func testPermissionIsCheckedBeforeWirelessSubscription() {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .denied })
        do { try engine.start(); XCTAssertTrue(false) }
        catch { XCTAssertTrue(error is AudioCaptureError) }
        XCTAssertEqual(source.receivers.count, 0)
    }

    /// Replaced leases cannot inject audio or disconnect their successor, even if a callback was queued.
    func testOldConnectionCannotDeliverOrStopReplacement() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        try engine.start()
        let oldReceive = source.receivers[0], oldDisconnect = source.disconnections[0]
        engine.stop()
        let delivered = DispatchSemaphore(value: 0)
        var received = Data()
        engine.onAudioFrame = { received = $0; delivered.signal() }
        try engine.start()
        oldReceive(Data(repeating: 1, count: 640), nil)
        oldDisconnect()
        source.receivers[1](Data(repeating: 2, count: 640), nil)
        XCTAssertEqual(delivered.wait(timeout: .now() + 1), .success)
        engine.stop()
        XCTAssertEqual(received, Data(repeating: 2, count: 640))
        XCTAssertEqual(source.unsubscribed.count, 2)
    }

    /// A real link-loss callback fails capture once and later packets cannot extend the utterance.
    func testDisconnectRevokesCurrentCaptureOnce() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        let failed = DispatchSemaphore(value: 0)
        let failureCount = OSAllocatedUnfairLock(initialState: 0)
        engine.onCaptureFailure = { _ in failureCount.withLock { $0 += 1 }; failed.signal() }
        try engine.start()
        source.onUnsubscribe = { [weak source] in source?.receivers[0](Data(repeating: 5, count: 320), nil) }
        source.disconnections[0]()
        source.receivers[0](Data(repeating: 4, count: 640), nil)
        XCTAssertEqual(failed.wait(timeout: .now() + 1), .success)
        source.disconnections[0]()
        source.receivers[0](Data(repeating: 3, count: 640), nil)
        engine.stop()
        XCTAssertEqual(failureCount.withLock { $0 }, 1)
        XCTAssertTrue(engine.getRecordedAudio().isEmpty)
    }

    /// A normal release may synchronously deliver its final captured packet before closing ingress.
    func testStopIncludesSynchronousReleaseTailAndRejectsLaterCallbacks() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        let tail = Data(repeating: 7, count: 320)
        var chunks: [Data] = []
        engine.onAudioChunk = { chunks.append($0) }
        try engine.start()
        source.onUnsubscribe = { [weak source] in source?.receivers[0](tail, nil) }
        engine.stop()
        XCTAssertEqual(engine.getRecordedAudio(), tail)
        XCTAssertEqual(chunks, [tail])
        source.receivers[0](Data(repeating: 9, count: 320), nil)
        source.disconnections[0]()
        engine.stop()
        XCTAssertEqual(engine.getRecordedAudio(), tail)
        XCTAssertEqual(source.unsubscribed.count, 1)
    }

    /// Packets already queued behind a busy audio callback survive stop in their original order.
    func testStopDrainsPendingPCMBeforeFlushingReleaseTail() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        let chunks = OSAllocatedUnfairLock(initialState: [Data]())
        let first = Data(repeating: 1, count: 640)
        let pending = Data(repeating: 2, count: 320)
        let tail = Data(repeating: 3, count: 320)
        engine.onAudioFrame = { frame in
            guard frame == first else { return }
            entered.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 3), .success)
        }
        engine.onAudioChunk = { data in chunks.withLock { $0.append(data) } }
        try engine.start()
        source.receivers[0](first, nil)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        source.receivers[0](pending, nil)
        source.onUnsubscribe = { [weak source] in source?.receivers[0](tail, nil); released.signal() }
        DispatchQueue.global().async { engine.stop(); stopped.signal() }
        XCTAssertEqual(released.wait(timeout: .now() + 2), .success)
        resume.signal()
        XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
        let expected = first + pending + tail
        XCTAssertEqual(engine.getRecordedAudio(), expected)
        XCTAssertEqual(chunks.withLock { $0 }, [expected])
    }

    /// A frame callback owns bufferLock; stopping there must finish after that callback unwinds.
    func testStopFromAudioOutputCallbackDoesNotDeadlockOrLoseTail() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        let returned = DispatchSemaphore(value: 0), flushed = DispatchSemaphore(value: 0)
        let first = Data(repeating: 4, count: 640), tail = Data(repeating: 5, count: 320)
        engine.onAudioFrame = { _ in engine.stop(); returned.signal() }
        engine.onAudioChunk = { _ in flushed.signal() }
        try engine.start()
        source.onUnsubscribe = { [weak source] in source?.receivers[0](tail, nil) }
        source.receivers[0](first, nil)
        XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(flushed.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(engine.getRecordedAudio(), first + tail)
        XCTAssertEqual(source.unsubscribed.count, 1)
    }

    /// Selecting another source revokes permission to append the old source's release packet.
    func testSourceChangeDoesNotFlushOldReleaseTail() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        try engine.start()
        source.onUnsubscribe = { [weak source] in source?.receivers[0](Data(repeating: 6, count: 320), nil) }
        source.selected = false
        engine.stop()
        XCTAssertTrue(engine.getRecordedAudio().isEmpty)
        XCTAssertEqual(source.unsubscribed.count, 1)
    }

    /// Queue overflow is a capture failure, not a normal release that can append a held packet.
    func testOverrunRejectsSynchronousReleaseTail() throws {
        let source = MicrophoneFixture()
        let engine = AudioCaptureEngine(wirelessSource: source.source, microphonePermission: { .authorized })
        let failed = DispatchSemaphore(value: 0)
        engine.onCaptureFailure = { _ in failed.signal() }
        try engine.start()
        source.onUnsubscribe = { [weak source] in source?.receivers[0](Data(repeating: 7, count: 320), nil) }
        source.receivers[0](Data(repeating: 8, count: PetWirelessPCMQueue.maximumPendingBytes + 2), nil)
        XCTAssertEqual(failed.wait(timeout: .now() + 2), .success)
        engine.stop()
        XCTAssertTrue(engine.getRecordedAudio().isEmpty)
        XCTAssertEqual(source.unsubscribed.count, 1)
    }

    /// Wireless packets retain every PCM byte and the original capture clock across frame boundaries.
    func testWirelessPCMUsesExistingFramesChunksAndCaptureTimes() {
        let engine = AudioCaptureEngine()
        var frames: [Data] = [], chunks: [Data] = [], times: [TimeInterval?] = []
        engine.onAudioFrame = { frames.append($0) }
        engine.onAudioChunk = { chunks.append($0) }
        engine.onTimestampedAudioFrame = { _, timing in times.append(timing?.capturedAt) }
        var expected = Data()
        for index in 0..<25 {
            let samples = [Int16](repeating: Int16(index * 100), count: 160)
            let bytes = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            expected.append(bytes)
            XCTAssertTrue(engine.appendWirelessPCM(bytes, timing: .init(
                sourceStartedAt: 100 + Double(index) / 100, clock: .uptime)))
        }
        XCTAssertEqual(engine.getRecordedAudio(), expected)
        XCTAssertEqual(frames.count, 12)
        XCTAssertEqual(chunks, [Data(expected.prefix(AudioCaptureEngine.chunkByteSize))])
        XCTAssertEqual(frames.reduce(Data(), +), Data(expected.prefix(12 * AudioCaptureEngine.frameByteSize)))
        for (index, time) in times.enumerated() {
            XCTAssertEqual(time ?? -1, 100 + Double(index) / 50, accuracy: 0.000_001)
        }
    }

    /// Unknown wireless timing must not become a fabricated arrival timestamp.
    func testUnknownTimingAndMalformedPCMAreNotAcceptedAsEvidence() {
        let engine = AudioCaptureEngine()
        var times: [CapturedAudioFrameTiming?] = []
        engine.onTimestampedAudioFrame = { _, time in times.append(time) }
        XCTAssertFalse(engine.appendWirelessPCM(Data([1]), timing: nil))
        XCTAssertTrue(engine.appendWirelessPCM(Data(repeating: 0, count: 640), timing: nil))
        XCTAssertEqual(times.count, 1)
        XCTAssertNil(times[0])
        XCTAssertEqual(engine.getRecordedAudio().count, 640)
    }

    /// A brief retransmission pause can deliver the entire dictation backlog before the audio queue runs.
    func testHandoffPreservesTwoSecondsOfRealAudioInCaptureOrder() {
        var queue = PetWirelessPCMQueue()
        for index in 0..<200 {
            let data = Data(repeating: UInt8(index), count: 320)
            let timing = CapturedAudioFrameTiming(sourceStartedAt: 10 + Double(index) / 100, clock: .uptime)
            guard queue.append(.init(data: data, timing: timing)) else { return XCTFail("Dropped real audio at packet " + String(index)) }
        }
        XCTAssertEqual(queue.byteCount, 64_000)
        for index in 0..<200 {
            let packet = queue.take()
            XCTAssertEqual(packet?.data, Data(repeating: UInt8(index), count: 320))
            XCTAssertEqual(packet?.timing?.sourceStartedAt, 10 + Double(index) / 100)
        }
        XCTAssertNil(queue.take())
        XCTAssertEqual(queue.byteCount, 0)
    }

    /// A slow consumer has a finite backlog and cannot silently drop part of an utterance.
    func testAudioQueueRejectsOverflowAndPreservesOrder() {
        var queue = PetWirelessPCMQueue(maximumBytes: 640)
        XCTAssertTrue(queue.append(.init(data: Data(repeating: 1, count: 320), timing: nil)))
        XCTAssertTrue(queue.append(.init(data: Data(repeating: 2, count: 320), timing: nil)))
        XCTAssertFalse(queue.append(.init(data: Data(repeating: 3, count: 2), timing: nil)))
        XCTAssertEqual(queue.take()?.data, Data(repeating: 1, count: 320))
        XCTAssertEqual(queue.take()?.data, Data(repeating: 2, count: 320))
        XCTAssertNil(queue.take())
        XCTAssertEqual(queue.byteCount, 0)
    }

    /// Arrival can support an untimed preview but cannot rescue stale or corrupt supplied capture timing.
    func testCameraClockAndQueueAgeStayDistinct() {
        XCTAssertEqual(PetWirelessVideoTimestamp.resolve(timing: nil, receivedAt: 10, now: 10.1,
                                                          maximumAge: 0.5), 10)
        let valid = CapturedAudioFrameTiming(sourceStartedAt: 9.9, clock: .uptime)
        XCTAssertEqual(PetWirelessVideoTimestamp.resolve(timing: valid, receivedAt: 10, now: 10.1,
                                                          maximumAge: 0.5), 9.9)
        XCTAssertNil(PetWirelessVideoTimestamp.resolve(timing: valid, receivedAt: 10, now: 11,
                                                       maximumAge: 0.5))
        XCTAssertNil(PetWirelessVideoTimestamp.resolve(timing: .init(sourceStartedAt: 8, clock: .uptime),
            receivedAt: 10, now: 10.1, maximumAge: 0.5))
        XCTAssertNil(PetWirelessVideoTimestamp.resolve(timing: .init(sourceStartedAt: 11, clock: .uptime),
            receivedAt: 10, now: 10.1, maximumAge: 0.5))
    }

    /// Complete JPEGs become the same-sized BGRA source; corrupt and non-JPEG data are rejected.
    func testJPEGDecoderRequiresCompleteBoundedJPEG() throws {
        let width = 16, height = 12
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let data = encoded as Data
        let decoded = try XCTUnwrap(PetWirelessCameraDecoder.decodeImage(data))
        XCTAssertEqual(decoded.width, width)
        XCTAssertEqual(decoded.height, height)
        let pixels = try XCTUnwrap(PetWirelessCameraDecoder.decodeJPEG(data))
        XCTAssertEqual(CVPixelBufferGetWidth(pixels), width)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(pixels), kCVPixelFormatType_32BGRA)
        XCTAssertNil(PetWirelessCameraDecoder.decodeImage(Data(data.dropLast(10))))
        XCTAssertNil(PetWirelessCameraDecoder.decodeImage(Data(repeating: 0, count: 100)))
        XCTAssertNil(PetWirelessCameraDecoder.decodeImage(Data(repeating: 0, count: 262_145)))
    }
}

/// Holds callback history so tests can replay delayed network completions without any I/O.
private final class MicrophoneFixture: @unchecked Sendable {
    var receivers: [(Data, CapturedAudioFrameTiming?) -> Void] = []
    var disconnections: [() -> Void] = []
    var unsubscribed: [UUID] = []
    var onUnsubscribe: (() -> Void)?
    private let lock = NSLock()
    private var selection = true

    var selected: Bool {
        get { lock.withLock { selection } }
        set { lock.withLock { selection = newValue } }
    }

    var source: PetWirelessMicrophoneSource {
        .init(isSelected: { self.selected }, identity: { "pet-wifi:test:microphone" }, subscribe: { receive, disconnected in
            self.receivers.append(receive)
            self.disconnections.append(disconnected)
            return UUID()
        }, unsubscribe: { identifier in
            self.lock.withLock { self.unsubscribed.append(identifier) }
            self.onUnsubscribe?()
        })
    }
}
