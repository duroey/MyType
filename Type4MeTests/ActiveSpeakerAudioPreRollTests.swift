import XCTest
@testable import Type4Me

/// Checks sample ownership without opening an audio or video device.
final class ActiveSpeakerAudioPreRollTests: XCTestCase {
    /// Later voiced positives remain eligible without borrowing strong negative holes or lead-in.
    func testSpeakingEnergyKeepsPositiveBodyAndExcludesNegativeHoles() throws {
        let times = [100.0, 100.08, 100.20]
        let original = (0..<6_400).map { index -> Int16 in
            let time = Double(index) / 16_000
            return (0.12..<0.16).contains(time) ? 2_000 : 5
        }.withUnsafeBytes { Data($0) }
        let selected = try XCTUnwrap(ActiveSpeakerAudioPreRoll.speakingAudio(
            original, startedAt: 100, speakingFrameTimes: times, notBefore: 100, now: 100.4
        ))
        XCTAssertTrue(selected.withUnsafeBytes { $0.bindMemory(to: Int16.self).allSatisfy { $0 == 5 } })
        let body = (0..<6_400).map { index -> Int16 in index >= 3_200 ? 200 : 5 }
            .withUnsafeBytes { Data($0) }
        let voiced = try XCTUnwrap(ActiveSpeakerAudioPreRoll.speakingAudio(
            body, startedAt: 100, speakingFrameTimes: times, notBefore: 100, now: 100.4
        ))
        XCTAssertTrue(voiced.withUnsafeBytes { $0.bindMemory(to: Int16.self).contains(200) })
        let rounding = times.count * ActiveSpeakerAudioPreRoll.maximumRoundingSamplesPerSpeakingFrame
            * MemoryLayout<Int16>.size
        XCTAssertGreaterThanOrEqual(voiced.count + rounding, 6 * AudioCaptureEngine.frameByteSize)
    }

    /// Overlapping intervals cannot duplicate PCM; invalid frame ordering stays closed.
    func testSpeakingPCMUnionRejectsMalformedTimesAndNeverDuplicatesSamples() throws {
        let original = Array(repeating: Int16(5), count: 6_400).withUnsafeBytes { Data($0) }
        let selected = try XCTUnwrap(ActiveSpeakerAudioPreRoll.speakingAudio(
            original, startedAt: 100, speakingFrameTimes: [100, 100.02, 100.04], notBefore: 100, now: 100.4
        ))
        XCTAssertLessThanOrEqual(selected.count, Int(0.081 * 16_000) * 2)
        for times in [[100.08, 100.04], [100, 100], [.nan], [100.5]] {
            XCTAssertNil(ActiveSpeakerAudioPreRoll.speakingAudio(
                original, startedAt: 100, speakingFrameTimes: times, notBefore: 100, now: 100.4
            ))
        }
    }

    /// Accepted sub-sample clock drift must not make six speaking frames disappear after clipping.
    func testSmallPacketTimestampDriftRetainsSixReformedEnergyFrames() {
        let packet = Array(repeating: Int16(200), count: 320).withUnsafeBytes { Data($0) }
        var pcm = Data()
        for index in 0..<6 {
            if let selected = ActiveSpeakerAudioPreRoll.speakingAudio(
                packet, startedAt: 100 + Double(index) * 0.0201,
                speakingFrameTimes: [100, 100.04, 100.08], notBefore: 100, now: 100.4
            ) { pcm.append(selected) }
        }
        let frames = Array(stride(from: 0, to: pcm.count, by: AudioCaptureEngine.frameByteSize)).count
        XCTAssertEqual(frames, 6)
    }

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
