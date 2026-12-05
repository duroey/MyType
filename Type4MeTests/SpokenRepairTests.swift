import XCTest
import Type4MeIntelliSenseCore
@testable import Type4Me

final class SpokenRepairTests: XCTestCase {
    func testShortTextExemptionChecksForRepairsOnlyInVoicePolish() {
        var polish = ProcessingMode.formalWriting
        polish.shortTextExemption = 50
        for text in ["周五见，不对，周四见。", "有 30，30 来个人。", "我想做成，我想做个入口。", "Mail Kim, sorry, Jo."] {
            XCTAssertNil(polish.shortOutput(for: text), text)
        }
        for text in ["明天见。", "这个方案不对。", "接口不对称。", "大约要 50 多分钟。", "不要改成 30 元。"] {
            XCTAssertEqual(polish.shortOutput(for: text), text)
        }
        XCTAssertEqual(polish.shortOutput(for: "还剩五十度五十多度。"), "还剩五十多度。")
        XCTAssertEqual(polish.shortOutput(for: "剩 50 度、50 多度呢。"), "剩 50 多度呢。")
        XCTAssertEqual(polish.shortOutput(for: "今天今天出门时没带钥匙。"), "今天出门时没带钥匙。")
        XCTAssertNil(polish.shortOutput(for: "今天今天出门，不对，明天再出门。"))
        var direct = ProcessingMode.smartDirect
        direct.shortTextExemption = 50
        XCTAssertEqual(direct.shortOutput(for: "今天今天出门。"), "今天今天出门。")
        polish.shortTextExemption = 0
        XCTAssertNil(polish.shortOutput(for: "明天见。"))
        polish.prompt = "保留说话人的全部重复：{text}"
        XCTAssertEqual(polish.cleanSpokenRepetitions("今天今天出门。", supportedBy: "今天今天出门。"), "今天今天出门。")
    }

    func testEstimateRepairPreservesTheFinalPrecisionAndAllOtherFacts() {
        let raw = "到80度就停了。稍后应该还能剩50度、50多度呢。"
        let output = "到 80 度就停了。稍后应该还能剩 50 度、50 多度呢。"
        let expected = "到 80 度就停了。稍后应该还能剩 50 多度呢。"
        XCTAssertEqual(SpokenTranscriptRepair.clean(output, supportedBy: raw), expected)
        XCTAssertEqual(SpokenTranscriptRepair.clean(expected, supportedBy: raw), expected)
        let two = "还剩二十张二十来张。估计有 8 人，8 人左右。"
        XCTAssertEqual(SpokenTranscriptRepair.clean(two, supportedBy: two), "还剩二十来张。估计有 8 人左右。")
    }

    func testDoesNotMergeAlternativesQuotesOrAnUnsupportedModelRestatement() {
        let single = "还剩50度、50多度。"
        for ambiguous in ["两杯水分别还剩50度、50多度。", "今早还剩50度，昨晚还剩50多度。",
                          "她原话是“还剩50度、50多度”。", "还剩50度、50多度吗？", "还剩50度、50多度、60度三种都有。",
                          "还剩50度、50多度，甚至60度都有可能。", "还剩50度、60多度。", "还剩50克、50多毫升。"] {
            XCTAssertEqual(SpokenTranscriptRepair.clean(ambiguous, supportedBy: ambiguous), ambiguous)
            XCTAssertEqual(SpokenTranscriptRepair.clean(single, supportedBy: ambiguous), single)
        }
    }

    func testOpeningRepairKeepsTheRestOfTheClauseAndIntentionalEmphasis() {
        let sentence = "今天，今天，今天走得真早。我们我们也没等到车。"
        XCTAssertEqual(SpokenTranscriptRepair.clean(sentence, supportedBy: sentence), "今天走得真早。我们也没等到车。")
        for text in ["今天，今天一定要办完。", "我说的是“今天今天”。", "重要，重要的事情要记下来。", "今天！今天！"] {
            XCTAssertEqual(SpokenTranscriptRepair.clean(text, supportedBy: text), text)
        }
    }

    func testLocalRepairRemovesAnExplicitWeekdayOrSameUnitReplacement() {
        let raw = "会议约在周三，哦不，周五。原来的另一场仍在周三。预算定在 12 元，哦不，15 元。"
        XCTAssertEqual(
            SpokenTranscriptRepair.clean(raw, supportedBy: raw),
            "会议约在周五。原来的另一场仍在周三。预算定在 15 元。"
        )
        let unsafe = "她说“周三，哦不，周五”。预算从 12 元到 15 元。"
        XCTAssertEqual(SpokenTranscriptRepair.clean(unsafe, supportedBy: unsafe), unsafe)
    }

    func testVoicePolishValidationDistinguishesRepairFromLostSpeech() {
        let raw = "周三见，不对，周五见。会上还需要核对摄像头重新连接后的自动恢复步骤。"
        let validation = VoicePolishValidation(transcript: raw)
        XCTAssertNil(validation.issue(in: "周五见。会上还需要核对摄像头重新连接后的自动恢复步骤。"))
        XCTAssertEqual(
            validation.issue(in: "周三见，周五见。会上还需要核对摄像头重新连接后的自动恢复步骤。"),
            .retainedCorrection
        )
        XCTAssertEqual(validation.issue(in: "周五见。"), .missingContent)

        let alternatives = "周三或周五都可以，周四也有空。条件是能取得到场人员的许可。"
        XCTAssertNil(VoicePolishValidation(transcript: alternatives).issue(in: alternatives))
        let literalURL = "请把 https://example.org/search?q=result 发给我。"
        XCTAssertNil(VoicePolishValidation(transcript: literalURL).issue(in: literalURL))
    }
}
