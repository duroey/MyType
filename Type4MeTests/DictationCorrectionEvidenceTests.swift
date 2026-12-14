import XCTest
@testable import Type4Me

final class DictationCorrectionEvidenceTests: XCTestCase {
    func testWordMustBeCompleteInTheEditedSentenceEvenIfItIsAWordInIsolation() async throws {
        let evidence = await DictationCorrectionEvidence.collect(
            original: "这两个指标可能都是负因子", edited: "这两个指标可能都是主因子"
        )
        let edit = try XCTUnwrap(evidence.first)
        XCTAssertEqual(edit.removed, "负")
        XCTAssertEqual(edit.inserted, "主")
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit)) as? [String: String]
        XCTAssertEqual(Set(try XCTUnwrap(payload).keys), ["originalContext", "editedContext", "removed", "inserted"])
        for fragment in ["主因", "是主", "是主因", "都是主", "都是主因", "能都是主", "是主因子", "都是主因子"] {
            XCTAssertTrue(accepted(fragment, in: evidence).isEmpty, fragment)
        }
        XCTAssertTrue(SemanticCorrectionAnalyzer.validateEvidenceResponse(
            #"[{"edit":0,"pair":6,"basis":"pronunciation"}]"#, evidence: evidence
        ).isEmpty)
    }

    func testAQuestionIsNotLearnedAsVocabularyEvenWithoutPunctuation() async {
        let evidence = await DictationCorrectionEvidence.collect(original: "模型是啥", edited: "模型是什么")
        XCTAssertTrue(evidence.isEmpty)
        XCTAssertFalse(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("模型是什麼"))
        XCTAssertFalse(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("What is this"))
        XCTAssertTrue(SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm("什么值得买"))

        let nameInQuestion = await DictationCorrectionEvidence.collect(
            original: "冯记是什么人", edited: "冯骥是什么人"
        )
        XCTAssertEqual(accepted("冯骥", in: nameInQuestion).map(\.wrong), ["冯记"])
    }

    func testOnlyReplacementsCanTeachWords() async {
        for (original, edited) in [
            ("通知实验室取件", "通知实验室取件"), ("通知实验室取件", "通知实验室取件！"),
            ("请冯记参加会议。", "请参加会议。"), ("Ask Wright today.", "Ask today."),
            ("请把记录发给制图组", "请把记录发给白鹿制图组"),
            ("请把图纸放好", "请把图纸放好。另请联系星灯声学组。"),
            ("用 Claude", "用 ClaudeGo"), ("创建 Agent", "创建 AgentGo"),
            ("请联系 alice@example.com", "请联系 bob@example.com"),
        ] {
            let evidence = await DictationCorrectionEvidence.collect(original: original, edited: edited)
            XCTAssertTrue(evidence.isEmpty, edited)
        }
    }

    func testWholeNamesAndTechnicalTermsNeedNotSoundAlike() async {
        for (original, edited, word, source) in [
            ("请先清洗这批零件", "请先钝化这批零件", "钝化", "清洗"),
            ("社区书店今天下午开放参观", "白桦天文站今天下午开放参观", "白桦天文站", "社区书店"),
            ("请先把这块板擦干净，再贴标签", "请先把这块板去毛刺，再贴标签", "去毛刺", "擦干净"),
            ("请把青羽社加入实验名单", "请把清羽社加入实验名单", "清羽社", "青羽社"),
            ("我查一下净能热力", "我查一下京能热力", "京能热力", "净能热力"),
            ("我们去五彩浅山", "我们去舞彩浅山", "舞彩浅山", "五彩浅山"),
            ("我们需要语音共享功能", "我们需要云共享功能", "云共享", "语音共享"),
            ("请打开 Antigra", "请打开 antigravity", "antigravity", "Antigra"),
            ("请先把这两层材料复合", "请先把这两层材料复核", "复核", "复合"),
            ("Please send it to Sean.", "Please send it to Shawn.", "Shawn", "Sean"),
            ("用 typeles", "用 typeless", "typeless", "typeles"),
            ("请用Open AI", "请用OpenAI", "OpenAI", "Open AI"),
        ] {
            let evidence = await DictationCorrectionEvidence.collect(original: original, edited: edited)
            let confirmed = accepted(word, in: evidence)
            XCTAssertEqual(confirmed.map(\.wrong), [source], word)
            for pair in confirmed {
                XCTAssertEqual(String(Array(original)[pair.originalRange]), source)
                XCTAssertEqual(String(Array(edited)[pair.editedRange]), word)
            }
        }
    }

    func testHomophonesDoNotJustifyBorrowingSurroundingWords() async {
        let evidence = await DictationCorrectionEvidence.collect(
            original: "我们都是复合材料", edited: "我们都是复核材料"
        )
        XCTAssertEqual(accepted("复核", in: evidence).map(\.wrong), ["复合"])
        for fragment in ["都是复核", "复核材料", "核材", "是复核", "材料", "复核报告"] {
            XCTAssertTrue(accepted(fragment, in: evidence).isEmpty, fragment)
        }
    }

    func testSourceMustBeAnActualRecognitionMistake() async throws {
        let evidence = await DictationCorrectionEvidence.collect(original: "用 Ghosty", edited: "用 Ghostty")
        let correction = try XCTUnwrap(accepted("Ghostty", in: evidence).first)
        XCTAssertTrue(correction.replacesRecognition(in: "用 ghosty。"))
        XCTAssertFalse(correction.replacesRecognition(in: "用别的工具。"))
        XCTAssertFalse(correction.replacesRecognition(in: "用 MyGhosty。"))
        XCTAssertFalse(correction.replacesRecognition(in: "对比 Ghosty 和 Ghostty。"))
    }

    func testIndependentEditsRetainCharacterOffsetsBeyondTheContextWindow() async throws {
        let prefix = String(repeating: "👩‍💻记录。", count: 10)
        let old = prefix + "周三请冯记演示 Antigravty。"
        let new = prefix + "周四请冯骥再演示 Antigravity。"
        let evidence = await DictationCorrectionEvidence.collect(original: old, edited: new)
        let name = try XCTUnwrap(evidence.firstIndex { $0.removed == "记" })
        let product = try XCTUnwrap(evidence.firstIndex { $0.removed == "Antigravty" })
        let response = #"[{"edit":\#(name),"word":"冯骥"},{"edit":\#(product),"word":"Antigravity"}]"#
        let confirmed = SemanticCorrectionAnalyzer.validateEvidenceResponse(response, evidence: evidence)
        XCTAssertEqual(confirmed.map(\.corrected), ["冯骥", "Antigravity"])
        var style = Array(new)
        for pair in confirmed.reversed() { style.replaceSubrange(pair.editedRange, with: pair.wrong) }
        XCTAssertEqual(String(style), prefix + "周四请冯记再演示 Antigravty。")
        XCTAssertTrue(accepted("周四", in: evidence).isEmpty)
    }

    func testInvalidDuplicateOrUnrelatedExtractionCannotTeachAVocabularyWord() async {
        let evidence = await DictationCorrectionEvidence.collect(
            original: "周三送到石榴水质站", edited: "周四送到石榴水质站"
        )
        XCTAssertTrue(accepted("石榴水质站", in: evidence).isEmpty)
        let spelling = await DictationCorrectionEvidence.collect(original: "Use Ghosty", edited: "Use Ghostty")
        for response in [
            #"[{"edit":0,"word":"Ghostty"},{"edit":0,"word":"Ghostty"}]"#,
            #"[{"edit":1,"word":"Ghostty"}]"#, #"[{"edit":0,"word":"Ghost"}]"#,
            #"[{"edit":0,"word":"ghostty"}]"#, "[]", "not JSON",
        ] {
            XCTAssertTrue(SemanticCorrectionAnalyzer.validateEvidenceResponse(response, evidence: spelling).isEmpty)
        }
    }

    private func accepted(
        _ word: String, in evidence: [DictationCorrectionEvidence]
    ) -> [DictationCorrectionEvidence.Pair] {
        SemanticCorrectionAnalyzer.validateEvidenceResponse(
            #"[{"edit":0,"word":"\#(word)"}]"#, evidence: evidence
        )
    }
}
