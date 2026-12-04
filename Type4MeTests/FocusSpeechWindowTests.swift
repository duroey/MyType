import XCTest
@testable import Type4Me

final class FocusSpeechWindowTests: XCTestCase {
    func testOpeningUsesHalfThePacketsAndSevenEighthsOfDistinctExposures() {
        let timing = ActiveSpeakerInputTiming.standard25
        XCTAssertEqual(timing.decisionPacketCount, 24)
        XCTAssertEqual(ActiveSpeakerInputTiming.companion20.decisionPacketCount, 30)
        for (loudCount, isLoud) in [(11, false), (12, true)] {
            let packets = (0..<24).map { index in
                FocusSpeechWindow.Packet(number: index, data: Data(), timing: .init(sourceStartedAt: Double(index) * 0.02,
                    clock: .uptime), rms: index.isMultiple(of: 2) && index / 2 < loudCount ? 100 : 0)
            }
            for owners in [10, 11] {
                let frames = (0..<12).map { FocusSpeechWindow.Picture(time: Double($0) * 0.04, owner: $0 < owners) }
                let window = FocusSpeechWindow(packets: packets, pictures: frames, start: 0, end: 0.48, expectedPictures: 12, threshold: 100)
                XCTAssertEqual(window.isLoud, isLoud)
                XCTAssertEqual(window.hasOwner, owners == 11)
                let ten = Dictionary(uniqueKeysWithValues: frames.prefix(10).map { ($0.time, true) })
                XCTAssertFalse(window.hasSpeaker(ten))
                let eleven = Dictionary(uniqueKeysWithValues: frames.prefix(11).map { ($0.time, true) })
                XCTAssertEqual(window.hasSpeaker(eleven), owners == 11)
                XCTAssertFalse(window.hasStoppedSpeaking([:]))
                XCTAssertEqual(window.hasStoppedSpeaking(eleven.mapValues { !$0 }), owners == 11)
            }
        }
    }

    func testQuietAndAbsentVotesUseTheSameWindowAndIgnoreUnknowns() {
        for (count, expected) in [(20, false), (21, true)] {
            var silence = FocusWindowSilence(threshold: 60, count: 24)
            let quietIndices = (0..<24).sorted { $0 % 4 < $1 % 4 }.prefix(count)
            for index in 0..<24 {
                let end = silence.consume(quietIndices.contains(index) ? 59 : 60)
                XCTAssertEqual(end, index == 23 && expected)
            }
        }
        for absent in [10, 11] {
            let frames = (0..<12).map { FocusSpeechWindow.Picture(time: Double($0), owner: $0 < absent ? false : nil) }
            XCTAssertEqual(FocusSpeechWindow.ownerAbsent(frames, expected: 12), absent == 11)
            XCTAssertFalse(FocusSpeechWindow.ownerAbsent(Array(frames.prefix(3)), expected: 12))
        }
    }

    func testFinalPacketAndBacklogPrecedeEndAcrossBothClaimOrders() throws {
        for claimFirst in [false, true] {
            var fifo = FocusExternalAudioHandoffBuffer()
            fifo.beginBuffering(maxBufferedFrames: 1, afterPacket: 102)
            let owner = fifo.generation
            if claimFirst { XCTAssertEqual(fifo.claimDirectDelivery(), owner) }
            XCTAssertEqual(fifo.route(Data([102]), packetNumber: 102), .ignored)
            fifo.requestEnd(at: 2.095, reason: "ownerStopped")
            for number in [103, 104, 104, 105, 106] {
                _ = fifo.route(Data([UInt8(number)]), packetNumber: number, capturedEnd: Double(number) * 0.02)
            }
            fifo.requestEnd(at: 2.2, reason: "quiet")
            fifo.seal()
            if !claimFirst { XCTAssertEqual(fifo.claimDirectDelivery(), owner) }
            var delivered: [FocusExternalAudioHandoffBuffer.Delivery] = []
            while let item = fifo.takeNextDelivery(ownerGeneration: owner) { delivered.append(item) }
            XCTAssertEqual(delivered, [.audio(Data([103])), .audio(Data([104])), .audio(Data([105])), .end("ownerStopped")])
            XCTAssertEqual(fifo.lastPacketEnd, 2.10)
            fifo.reset()
            fifo.beginBuffering(maxBufferedFrames: 1)
            XCTAssertNil(fifo.takeNextDelivery(ownerGeneration: owner))
            XCTAssertFalse(fifo.sealed)
        }
    }

    func testStalledCaptureSealsAfterItsLastCompletePacket() throws {
        var fifo = FocusExternalAudioHandoffBuffer()
        fifo.beginBuffering(maxBufferedFrames: 4)
        let owner = try XCTUnwrap(fifo.claimDirectDelivery())
        _ = fifo.route(Data([1]), capturedEnd: 7)
        fifo.requestEnd(at: 7.01, reason: "quiet")
        XCTAssertFalse(fifo.sealed)
        fifo.seal()
        fifo.seal()
        XCTAssertEqual(fifo.takeNextDelivery(ownerGeneration: owner), .audio(Data([1])))
        XCTAssertEqual(fifo.takeNextDelivery(ownerGeneration: owner), .end("quiet"))
        XCTAssertNil(fifo.takeNextDelivery(ownerGeneration: owner))
    }
}
