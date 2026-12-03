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

    func testOnlyFourPacketsSurviveIdleAndFocusRoutesSubsequentPacketsOnce() {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<100 { XCTAssertNil(capture(index)) }
        let frames = buffer.resume(clickAt: nil, now: 2)
        XCTAssertEqual(frames.map(\.data), (96..<100).map(packet))
        XCTAssertTrue(buffer.resume(clickAt: nil, now: 2).isEmpty)
        let live = capture(100)!
        XCTAssertTrue(buffer.mayDeliver(live))
        buffer.configure(owner: 1, standby: true)
        XCTAssertFalse(buffer.mayDeliver(live))
        XCTAssertTrue(buffer.resume(clickAt: nil, now: 2.02).isEmpty)
    }

    func testClickInsidePacketSurvivesDelayedFocusAndKeepsFirstSampleThroughHandoff() {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<10 { capture(index) }
        // The click lands five milliseconds into an in-flight packet. Focus is confirmed 275 ms later.
        let click = 0.205
        buffer.pinClick(at: click)
        for index in 10..<24 { capture(index) }
        let frames = buffer.resume(clickAt: click, now: 0.48)
        XCTAssertEqual(frames.map(\.data), (6..<24).map(packet))
        var delivered = Data()
        for frame in frames {
            if let pcm = ActiveSpeakerAudioPreRoll.audio(frame.data, startedAt: frame.timing.capturedAt!, notBefore: click) {
                delivered.append(pcm)
            }
        }
        XCTAssertNotNil(capture(24))
        delivered.append(packet(24))
        let expected = (3280..<8000).map { Int16($0).littleEndian }.withUnsafeBytes { Data($0) }
        XCTAssertEqual(delivered, expected)
    }

    func testSupersededExpiredAndDifferentClicksOnlySeeTheShortRing() {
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
            XCTAssertEqual(taken.map(\.data), (end-4..<end).map(packet))
        }
    }

    func testDeviceReleaseAndCaptureDiscontinuitiesDiscardEarlierSpeech() {
        buffer.configure(owner: 1, standby: true)
        for index in 0..<5 { capture(index) }
        buffer.pinClick(at: 0.1)
        capture(12) // gap on the same clock
        XCTAssertEqual(buffer.resume(clickAt: 0.1, now: 0.26).map(\.data), [packet(12)])
        buffer.configure(owner: 1, standby: true)
        capture(13)
        buffer.configure(owner: nil, standby: false)
        buffer.configure(owner: 2, standby: true)
        XCTAssertNil(capture(14, owner: 1))
        capture(15, owner: 2)
        let next = AudioCaptureClockSnapshot(id: .init(capture: UUID(), epoch: 0),
            sourceAnchor: 0, uptimeAnchor: 0, relativeRate: 1)
        capture(16, owner: 2, clock: next)
        XCTAssertEqual(buffer.resume(clickAt: nil, now: 0.34).map(\.data), [packet(16)])
    }
}
