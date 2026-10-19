import XCTest
@testable import Type4Me

final class CorrectionObservationBaselineTests: XCTestCase {
    /// A placeholder newline may disappear without preventing read-only learning observation.
    func testEmptyParagraphCanProduceReadOnlyBaseline() {
        let match = CorrectionObservationBaseline.locate(
            beforeValue: "\n", postValue: "Claude Code", insertedText: "Claude Code"
        )
        XCTAssertEqual(match?.rawRange, NSRange(location: 0, length: 11))
        XCTAssertEqual(match?.observedText, "Claude Code")
    }

    /// Newline normalization retains a reversible raw range around the actual displayed span.
    func testNormalizedMatchPreservesRawUTF16Range() {
        let match = CorrectionObservationBaseline.locate(
            beforeValue: "😀 ", postValue: "😀 \u{200B}Claude\r\n Code\u{200B}",
            insertedText: "Claude Code"
        )
        XCTAssertEqual(match?.rawRange, NSRange(location: 4, length: 13))
        XCTAssertEqual(match?.observedText, "Claude\r\n Code")
    }

    /// Original text containing the full output cannot prove this output is newly observed.
    func testAlreadyPresentOutputIsRejectedAfterNormalization() {
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "Claude\n Code", postValue: "Claude Code", insertedText: "Claude Code"
        ))
    }

    /// Repeated output remains ambiguous even if its raw spellings have different line breaks.
    func testRepeatedNormalizedOutputIsRejected() {
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "Claude Code Claude\n Code", insertedText: "Claude Code"
        ))
    }

    /// Overlapping occurrences also make a newly observed output ambiguous.
    func testOverlappingOutputIsRejected() {
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "aaa", insertedText: "aa"
        ))
    }

    /// A subsequent correction cannot replace the original sent text as the initial baseline.
    func testAlreadyEditedOutputIsRejected() {
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "typeless", insertedText: "tablets"
        ))
    }

    /// ZWJ sequences stay intact rather than being mistaken for removable editor sentinels.
    func testEmojiZWJIsPreserved() {
        let match = CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "\u{200B}👩‍💻 Claude", insertedText: "👩‍💻 Claude"
        )
        XCTAssertEqual(match?.rawRange, NSRange(location: 1, length: 12))
        XCTAssertEqual(match?.observedText, "👩‍💻 Claude")
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "👩💻 Claude", insertedText: "👩‍💻 Claude"
        ))
    }

    /// A composed visible character maps back to its complete decomposed source spelling.
    func testCanonicalNormalizationRetainsRawCombiningSequence() {
        let match = CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "e\u{301}", insertedText: "é"
        )
        XCTAssertEqual(match?.rawRange, NSRange(location: 0, length: 2))
        XCTAssertEqual(match?.observedText.utf16.count, 2)
    }

    /// The same configured whole-value bound applies before allocating projection maps.
    func testOversizedFieldIsRejected() {
        var configuration = TextDeliveryConfiguration()
        configuration.maximumValueUTF16Length = 4
        XCTAssertNil(CorrectionObservationBaseline.locate(
            beforeValue: "", postValue: "12345", insertedText: "5", configuration: configuration
        ))
    }
}
