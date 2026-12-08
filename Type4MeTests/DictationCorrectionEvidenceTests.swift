import XCTest
@testable import Type4Me

final class DictationCorrectionEvidenceTests: XCTestCase {
    func testAQuestionIsNotLearnedAsVocabularyEvenWithoutPunctuation() async {
        let evidence = await DictationCorrectionEvidence.collect(original: "模型是啥", edited: "模型是什么")
        XCTAssertTrue(evidence.isEmpty)
        XCTAssertFalse(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("模型是什麼"))
        XCTAssertFalse(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("What is this"))
        XCTAssertTrue(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("什么值得买"))

        let nameInQuestion = await DictationCorrectionEvidence.collect(
            original: "冯记是什么人", edited: "冯骥是什么人"
        )
        XCTAssertTrue(nameInQuestion.flatMap(\.pairs).contains { $0.wrong == "冯记" && $0.corrected == "冯骥" })
    }

    func testSettledEditCanLearnChinesePronunciationAndEnglishSpellingIndependently() async throws {
        let evidence = await DictationCorrectionEvidence.collect(
            original: "周三请冯记演示 Antigravty。", edited: "周四请冯骥再演示 Antigravity。"
        )
        let name = try choice(in: evidence, wrong: "冯记", corrected: "冯骥", basis: "pronunciation")
        let product = try choice(in: evidence, wrong: "Antigravty", corrected: "Antigravity", basis: "spelling")
        let accepted = SemanticCorrectionAnalyzer.validateEvidenceResponse("[\(name),\(product)]", evidence: evidence)
        XCTAssertEqual(Set(accepted.map(\.corrected)), ["冯骥", "Antigravity"])
    }

    func testSoundAlikeEnglishNameDoesNotNeedAHighSpellingSimilarity() async throws {
        let evidence = await DictationCorrectionEvidence.collect(
            original: "Please send it to Sean.", edited: "Please send it to Shawn."
        )
        let decision = try choice(in: evidence, wrong: "Sean", corrected: "Shawn", basis: "pronunciation")
        XCTAssertEqual(SemanticCorrectionAnalyzer.validateEvidenceResponse("[\(decision)]", evidence: evidence)
            .map(\.corrected), ["Shawn"])
        XCTAssertTrue(SemanticCorrectionAnalyzer.validateEvidenceResponse("[\(decision),\(decision)]", evidence: evidence)
            .isEmpty)
    }

    func testDeletionOnlyProducesNoNameCandidate() async {
        let chinese = await DictationCorrectionEvidence.collect(original: "请冯记参加会议。", edited: "请参加会议。")
        let english = await DictationCorrectionEvidence.collect(original: "Ask Wright today.", edited: "Ask today.")
        XCTAssertTrue(chinese.isEmpty)
        XCTAssertTrue(english.isEmpty)
    }

    private func choice(
        in evidence: [DictationCorrectionEvidence], wrong: String, corrected: String, basis: String
    ) throws -> String {
        let edit = try XCTUnwrap(evidence.firstIndex { $0.pairs.contains { $0.wrong == wrong && $0.corrected == corrected } })
        let pair = try XCTUnwrap(evidence[edit].pairs.firstIndex { $0.wrong == wrong && $0.corrected == corrected })
        return "{\"edit\":\(edit),\"pair\":\(pair),\"basis\":\"\(basis)\"}"
    }
}
