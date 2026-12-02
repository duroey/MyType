import XCTest
@testable import Type4Me

final class MiniCPMDuplexTests: XCTestCase {
    func testAudioFramesPreserveBoundariesAndAllSamples() {
        var assembler = MiniCPMAudioFrames()
        let first = Data(repeating: 1, count: MiniCPMAudioFrames.bytesPerFrame - 4)
        XCTAssertTrue(assembler.append(first).isEmpty)
        let frames = assembler.append(Data(repeating: 2, count: MiniCPMAudioFrames.bytesPerFrame + 8))
        XCTAssertEqual(frames, [first + Data(repeating: 2, count: 4),
                                Data(repeating: 2, count: MiniCPMAudioFrames.bytesPerFrame)])
        XCTAssertEqual(assembler.append(first).first, Data(repeating: 2, count: 4) + first)
    }

    func testExistingCallRendersTheCurrentlySelectedLanguage() {
        let phase = MiniCPMPhase.talking
        XCTAssertEqual(phase.title(.en), "In a call")
        XCTAssertEqual(phase.title(.zh), "通话中")
        for phase: MiniCPMPhase in [.opening, .pairing, .ready, .connecting, .talking, .unavailable] {
            XCTAssertNotEqual(phase.title(.en), phase.title(.zh))
        }
    }
}
