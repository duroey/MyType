import XCTest
@testable import Type4Me

final class FocusStandbyAudioTests: XCTestCase {
    private let buffer = FocusStandbyAudio()
    private let sampleCount = AudioCaptureEngine.samplesPerFrame

    private func packet(_ index: Int) -> Data {
        (0..<sampleCount).map { Int16(truncatingIfNeeded: index * sampleCount + $0).littleEndian }
            .withUnsafeBytes { Data($0) }
    }

    @discardableResult
    private func capture(_ index: Int, owner: Int = 1, clock: AudioCaptureClockSnapshot = .uptime) -> Int? {
        buffer.receive(packet(index), timing: .init(sourceStartedAt: Double(index) * 0.02, clock: clock), owner: owner)
    }

    func testStandbyRetainsTheCameraTimeHorizonAndRoutesLivePacketsOnce() {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<100 { XCTAssertNil(capture(index)) }
        let promotion = buffer.resume(clickAt: nil, now: 2)
        XCTAssertEqual(promotion.frames.map(\.data), (52..<100).map(packet))
        XCTAssertTrue(promotion.earlierUtteranceFrames.isEmpty)
        XCTAssertNil(promotion.clickAudioStart)
        XCTAssertTrue(buffer.resume(clickAt: nil, now: 2).frames.isEmpty)
        let live = capture(100)!
        XCTAssertTrue(buffer.mayDeliver(live))
        buffer.configure(owner: 1, standby: true)
        XCTAssertFalse(buffer.mayDeliver(live))
        XCTAssertTrue(buffer.resume(clickAt: nil, now: 2.02).frames.isEmpty)
    }

    func testClickInsidePacketPinsTheOriginalWindowBeforeMouseUp() throws {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<10 { capture(index) }
        // The click lands five milliseconds into an in-flight packet. Focus is confirmed 275 ms later.
        let click = 0.205
        buffer.pinClick(at: click)
        for index in 10..<24 { capture(index) }
        let promotion = buffer.resume(clickAt: click, now: 0.48)
        XCTAssertEqual(promotion.frames.map(\.data), (0..<24).map(packet))
        let start = try XCTUnwrap(promotion.clickAudioStart)
        XCTAssertEqual(start, 0, accuracy: 1e-9)
        var delivered = Data()
        for frame in promotion.frames {
            if let pcm = ActiveSpeakerAudioPreRoll.audio(frame.data, startedAt: frame.timing.capturedAt!, notBefore: start) {
                delivered.append(pcm)
            }
        }
        XCTAssertNotNil(capture(24))
        delivered.append(packet(24))
        let expected = (0..<8000).map { Int16($0).littleEndian }.withUnsafeBytes { Data($0) }
        XCTAssertEqual(delivered, expected)
    }

    func testOnlyTheLeadingStreamKeepsExtraMediaWhileItsPartnerIsLate() throws {
        for timing in ActiveSpeakerInputTiming.allCases {
            for lag in [0.0, 0.30] {
                buffer.configure(owner: 1, standby: true)
                var latestVideo = 0.0
                var videoDuration = 0.0
                for index in 0..<100 {
                    let time = Double(index) * 0.02
                    capture(index)
                    while latestVideo <= time - lag {
                        videoDuration = try XCTUnwrap(buffer.observeVideo(at: latestVideo, inputTiming: timing))
                        latestVideo += timing.videoFrameInterval
                    }
                }
                let frames = buffer.resume(clickAt: nil, now: 2).frames
                let retained = Double(frames.count) * 0.02
                XCTAssertEqual(videoDuration, FocusSpeechWindow.duration, accuracy: 0.0001)
                XCTAssertEqual(retained, min(ActiveSpeakerTiming.maximumContextDuration, FocusSpeechWindow.duration + lag),
                               accuracy: timing.videoFrameInterval + 0.021)
                XCTAssertGreaterThanOrEqual(frames.count * sampleCount, timing.sampleCount(for: .responsive))
                XCTAssertLessThanOrEqual(frames.count, FocusStandbyAudio.frameCount)
            }
        }
    }

    func testDelayedFocusKeepsClickedPCMExactlyOnceAfterItLeavesModelContext() throws {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<100 { capture(index) }
        let click = 2.005
        buffer.pinClick(at: click)
        for index in 100..<165 { capture(index) }
        let promotion = buffer.resume(clickAt: click, now: 3.3)
        let contextStart = 165 - FocusStandbyAudio.frameCount
        XCTAssertEqual(promotion.frames.map(\.data), (contextStart..<165).map(packet))
        XCTAssertEqual(promotion.earlierUtteranceFrames.map(\.data), (52..<contextStart).map(packet))
        let start = try XCTUnwrap(promotion.clickAudioStart)
        let delivered = (promotion.earlierUtteranceFrames + promotion.frames).compactMap { frame in
            ActiveSpeakerAudioPreRoll.audio(frame.data, startedAt: frame.timing.capturedAt!, notBefore: start)
        }.reduce(into: Data()) { $0.append($1) }
        let first = Int((start * 16_000).rounded())
        let expected = (first..<165 * sampleCount).map { Int16(truncatingIfNeeded: $0).littleEndian }
        XCTAssertEqual(delivered, expected.withUnsafeBytes { Data($0) })
    }

    func testSupersededExpiredAndKeyboardFocusCanUseContextButCannotIncludeEarlierSpeech() {
        for click: TimeInterval? in [nil, 0.14, 0.21] {
            buffer.configure(owner: 1, standby: true)
            for index in 0..<8 { capture(index) }
            buffer.pinClick(at: 0.14)
            for index in 8..<12 { capture(index) }
            buffer.pinClick(at: 0.21)
            for index in 12..<20 { capture(index) }
            let end = click == 0.21 ? 104 : 20
            for index in 20..<end { capture(index) }
            let now = Double(end) * 0.02
            let taken = buffer.resume(clickAt: click, now: now)
            XCTAssertEqual(taken.frames.map(\.data), (max(0, end - FocusSpeechWindow.packetCount)..<end).map(packet))
            XCTAssertTrue(taken.earlierUtteranceFrames.isEmpty)
            XCTAssertNil(taken.clickAudioStart)
        }
    }

    func testDeviceReleaseAndCaptureDiscontinuitiesDiscardEarlierSpeech() {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<5 { capture(index) }
        buffer.pinClick(at: 0.1)
        capture(12) // gap on the same clock
        let afterGap = buffer.resume(clickAt: 0.1, now: 0.26)
        XCTAssertEqual(afterGap.frames.map(\.data), [packet(12)])
        XCTAssertNil(afterGap.clickAudioStart)
        buffer.configure(owner: 1, standby: true)
        capture(13)
        buffer.configure(owner: nil, standby: false)
        buffer.configure(owner: 2, standby: true)
        XCTAssertNil(capture(14, owner: 1))
        capture(15, owner: 2)
        let next = AudioCaptureClockSnapshot(id: .init(capture: UUID(), epoch: 0),
            sourceAnchor: 0, uptimeAnchor: 0, relativeRate: 1)
        capture(16, owner: 2, clock: next)
        XCTAssertEqual(buffer.resume(clickAt: nil, now: 0.34).frames.map(\.data), [packet(16)])
    }
}
