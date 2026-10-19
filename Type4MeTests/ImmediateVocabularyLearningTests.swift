import XCTest
@testable import Type4Me

final class ImmediateVocabularyLearningTests: XCTestCase {
    /// The reported ASR spelling is eligible for a hotword without forcing a substitution.
    func testReportedWordCanBecomeVocabularyAfterLowAffinityRejection() async {
        let original = "我试试你现在能不能识别我的 tablets"
        let edited = "我试试你现在能不能识别我的 typeless"
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: original, edited: edited, confirmedMappings: []
        )
        XCTAssertEqual(result, .rejected(.lowAffinity))
        XCTAssertEqual(
            ImmediateCorrectionAnalyzer.vocabularyFallback(original: original, edited: edited),
            .candidate(wrongText: "tablets", correctedText: "typeless")
        )
    }

    /// The fallback still requires a single, non-sensitive lexical edit in the dictated span.
    func testVocabularyFallbackRejectsFactsSentencesAndAdditionalWords() {
        for (original, edited) in [
            ("明天买苹果", "明天买微软"),
            ("Use tablets", "Do not use typeless"),
            ("Use tablets today", "Use typeless tomorrow"),
            ("Use tablets", "Use tablets and typeless"),
            ("Send to a@example.com", "Send to b@example.com"),
            ("版本 12 tablets", "版本 13 typeless"),
        ] {
            XCTAssertNil(ImmediateCorrectionAnalyzer.vocabularyFallback(original: original, edited: edited))
        }
    }
}
