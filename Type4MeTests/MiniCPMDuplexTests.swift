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

    func testQuietListeningAndASingleClickLetQueuedSpeechFinish() {
        var samples = [Float](repeating: 0, count: 16_000)
        samples[400] = 1
        var gate = MiniCPMPlaybackGate()
        gate.sent(samples.withUnsafeBytes { Data($0) }, number: 1, duringPlayback: true)
        XCTAssertFalse(gate.received(response: 1, listening: true))
        XCTAssertTrue(gate.acceptsAudio(response: 1))
    }

    func testOverlappingVoiceAndModelYieldDropOnlyInterruptedAudio() {
        let frame = [Float](repeating: 0.04, count: 16_000).withUnsafeBytes { Data($0) }
        var gate = MiniCPMPlaybackGate()
        gate.sent(frame, number: 1, duringPlayback: false)
        XCTAssertFalse(gate.received(response: 1, listening: true))
        gate.sent(frame, number: 2, duringPlayback: true)
        XCTAssertFalse(gate.received(response: 2, listening: false))
        XCTAssertTrue(gate.received(response: 3, listening: true))
        XCTAssertFalse(gate.received(response: 3, listening: true))
        XCTAssertFalse(gate.acceptsAudio(response: 2))
        XCTAssertFalse(gate.acceptsAudio(response: 3))
        XCTAssertTrue(gate.acceptsAudio(response: 4))
    }
}
