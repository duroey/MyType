import XCTest
@testable import Type4Me

/// Checks sample ownership without opening an audio or video device.
final class ActiveSpeakerAudioPreRollTests: XCTestCase {
    /// A confirmation arriving later must preserve the original first phoneme bytes.
    func testFrameAfterAuthorizedOnsetIsPreservedVerbatim() {
        let original = Data([1, 0, 2, 0, 3, 0])
        XCTAssertEqual(ActiveSpeakerAudioPreRoll.audio(original, startedAt: 100, notBefore: 99.8), original)
    }

    /// The onset-containing frame is sliced rather than discarded as a whole.
    func testBoundaryWithinFrameKeepsAllAuthorizedSamples() {
        let original = Data([1, 0, 2, 0, 3, 0, 4, 0])
        let boundary = 100 + 1.5 / Double(ActiveSpeakerMFCC.sampleRate)
        XCTAssertEqual(ActiveSpeakerAudioPreRoll.audio(original, startedAt: 100, notBefore: boundary),
                       Data([3, 0, 4, 0]))
    }

    /// Old utterance audio cannot enter a new attention or focus interval.
    func testWhollyEarlierAudioIsRejected() {
        XCTAssertNil(ActiveSpeakerAudioPreRoll.audio(Data([1, 0]), startedAt: 100, notBefore: 100.1))
    }

    /// A speaking energy check must not borrow samples beyond its last confirmed frame.
    func testEnergyBoundaryTrimsTheTailOfItsOverlappingFrame() {
        let original = Data([1, 0, 2, 0, 3, 0, 4, 0])
        let end = 100 + 2.5 / Double(ActiveSpeakerMFCC.sampleRate)
        XCTAssertEqual(ActiveSpeakerAudioPreRoll.audio(original, startedAt: 100, notBefore: 100, notAfter: end),
                       Data([1, 0, 2, 0]))
        XCTAssertNil(ActiveSpeakerAudioPreRoll.audio(original, startedAt: 100, notBefore: 100, notAfter: 99))
    }

    /// Malformed PCM and invalid capture boundaries fail closed.
    func testInvalidAudioAndTimesAreRejected() {
        XCTAssertNil(ActiveSpeakerAudioPreRoll.audio(Data([1]), startedAt: 100, notBefore: 100))
        for invalid in [Double.nan, .infinity, -1] {
            XCTAssertNil(ActiveSpeakerAudioPreRoll.audio(Data([1, 0]), startedAt: invalid, notBefore: 100))
            XCTAssertNil(ActiveSpeakerAudioPreRoll.audio(Data([1, 0]), startedAt: 100, notBefore: invalid))
        }
    }
}
