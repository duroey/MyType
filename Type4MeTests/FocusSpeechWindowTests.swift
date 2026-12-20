import XCTest
@testable import Type4Me

final class FocusSpeechWindowTests: XCTestCase {
    func testOpeningUsesHalfOfTheSame960msWindowOnBothInputs() {
        XCTAssertEqual(FocusSpeechWindow.packetCount, 48)
        XCTAssertEqual(FocusSpeechWindow.pictureCount(frameInterval: 1.0 / 25), 24)
        for loudCount in [23, 24] {
            let packets = (0..<48).map { index in
                FocusSpeechWindow.Packet(number: index, data: Data(), timing: .init(sourceStartedAt: Double(index) * 0.02,
                    clock: .uptime), rms: index.isMultiple(of: 2) && index / 2 < loudCount ? 100 : 0)
            }
            for owners in [11, 12] {
                let frames = (0..<24).map { index in
                    FocusSpeechWindow.Picture(time: Double(index) * 0.04,
                        owner: index.isMultiple(of: 2) && index / 2 < owners, direction: .facing)
                }
                let window = FocusSpeechWindow(packets: packets, pictures: frames, start: 0, end: 0.96, expectedPictures: 24, threshold: 100)
                XCTAssertEqual(window.isLoud, loudCount == 24)
                XCTAssertEqual(window.hasFacingOwner, owners == 12)
            }
        }
    }

    func testOwnerAndDirectionCannotWinOnDifferentExposures() {
        let disjoint = (0..<24).map { i in
            FocusSpeechWindow.Picture(time: Double(i) / 25, owner: i < 12, direction: i < 12 ? .yaw : .facing)
        }
        XCTAssertFalse(FocusSpeechWindow.hasFacingOwner(disjoint, expected: 24))
        XCTAssertNil(FocusSpeechWindow.visualEnd(Array(disjoint.prefix(12)), expected: 24))
        let neutral = (0..<24).map { i in
            FocusSpeechWindow.Picture(time: Double(i) / 25, owner: true,
                                      direction: i.isMultiple(of: 2) ? .eyeX : .poseUnavailable)
        }
        XCTAssertFalse(FocusSpeechWindow.hasFacingOwner(neutral, expected: 24))
        XCTAssertNil(FocusSpeechWindow.visualEnd(neutral, expected: 24))
    }

    func testClosingNeedsSevenEighthsOfTheSame960msWindowInNegativeVotes() {
        XCTAssertEqual(FocusSpeechWindow.duration, 0.96)
        XCTAssertEqual(FocusSpeechWindow.pictureCount(frameInterval: 1.0 / 20), 19)
        for quiet in [41, 42] {
            var silence = FocusWindowSilence(threshold: 60)
            let quietIndices = (0..<48).sorted { $0 % 4 < $1 % 4 }.prefix(quiet)
            for index in 0..<48 {
                let end = silence.consume(quietIndices.contains(index) ? 59 : 60)
                XCTAssertEqual(end, quietIndices.filter { $0 <= index }.count >= 42)
            }
        }
        for negative in [20, 21] {
            let absent = (0..<24).map { FocusSpeechWindow.Picture(time: Double($0) / 25, owner: $0 < negative ? false : nil) }
            XCTAssertEqual(FocusSpeechWindow.visualEnd(absent, expected: 24), negative == 21 ? .ownerAbsent : nil)
            let owner = absent.map { FocusSpeechWindow.Picture(time: $0.time, owner: true) }
            XCTAssertNil(FocusSpeechWindow.visualEnd(owner, expected: 24))
        }
    }

    func testTurnAndAbsenceShareOneVotePerRealExposure() {
        var pictures = (0..<20).map {
            FocusSpeechWindow.Picture(time: Double($0) / 25, owner: true, direction: .yaw)
        }
        XCTAssertNil(FocusSpeechWindow.visualEnd(pictures, expected: 24))
        pictures.append(.init(time: 0.80, owner: nil))
        XCTAssertNil(FocusSpeechWindow.visualEnd(pictures, expected: 24))
        pictures.append(.init(time: 0.84, owner: false))
        XCTAssertEqual(FocusSpeechWindow.visualEnd(pictures, expected: 24), .ownerTurnedAway)
        let window = FocusSpeechWindow(packets: [], pictures: pictures, start: 0, end: 0.96,
                                       expectedPictures: 24, threshold: 60)
        XCTAssertFalse(window.hasFacingOwner, "A recognized profile cannot open the window")
    }

    func testHalfSecondPauseBetweenSpokenPacketsDoesNotClose() {
        var silence = FocusWindowSilence(threshold: 60)
        for _ in 0..<48 { XCTAssertFalse(silence.consume(500)) }
        for _ in 0..<24 { XCTAssertFalse(silence.consume(1)) }
        for _ in 0..<48 { XCTAssertFalse(silence.consume(500)) }
        for _ in 0..<41 { XCTAssertFalse(silence.consume(1)) }
        XCTAssertTrue(silence.consume(1))
    }

    func testFinalPacketAndBacklogPrecedeEndAcrossBothClaimOrders() throws {
        for claimFirst in [false, true] {
            var fifo = FocusExternalAudioHandoffBuffer()
            fifo.beginBuffering(maxBufferedFrames: 1, afterPacket: 102)
            let owner = fifo.generation
            if claimFirst { XCTAssertEqual(fifo.claimDirectDelivery(), owner) }
            XCTAssertEqual(fifo.route(Data([102]), packetNumber: 102), .ignored)
            fifo.requestEnd(at: 2.095, reason: "ownerAbsent")
            for number in [103, 104, 104, 105, 106] {
                _ = fifo.route(Data([UInt8(number)]), packetNumber: number, capturedEnd: Double(number) * 0.02)
            }
            fifo.requestEnd(at: 2.2, reason: "quiet")
            fifo.seal()
            if !claimFirst { XCTAssertEqual(fifo.claimDirectDelivery(), owner) }
            var delivered: [FocusExternalAudioHandoffBuffer.Delivery] = []
            while let item = fifo.takeNextDelivery(ownerGeneration: owner) { delivered.append(item) }
            XCTAssertEqual(delivered, [.audio(Data([103])), .audio(Data([104])), .audio(Data([105])), .end("ownerAbsent")])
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
