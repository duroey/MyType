import XCTest
@testable import Type4Me

final class VoicePolishLayoutTests: XCTestCase {
    func testModelMayGroupSeveralQuestionsAndTheirAnswersWithoutEditingText() throws {
        let first = "Who can approve the extension? Can a second reviewer approve it?  I think either one can."
        let second = "When will the new schedule appear? It might take until next week."
        let layout = try XCTUnwrap(VoicePolishLayout(collapsed: first + " " + second))
        XCTAssertEqual(layout.applying("[4]"), first + "\n\n" + second)
        XCTAssertEqual(layout.applying("```json\n[4]\n```"), first + "\n\n" + second)
        for invalid in ["[]", "[1]", "[4, 3]", "[4, 4]", "[4, 9]", "Here is my answer."] {
            XCTAssertNil(layout.applying(invalid))
        }
    }

    func testAlreadyOrganizedTextShortFollowupsAndQuestionMarksInURLsSkipRepair() {
        XCTAssertNil(VoicePolishLayout(collapsed: "几点出发？要带伞吗？"))
        let paragraph = "Could you check the links at https://example.org/search?q=first and https://example.org/results?id=second before we publish the new page?"
        XCTAssertNil(VoicePolishLayout(collapsed: paragraph))
        XCTAssertNil(VoicePolishLayout(collapsed: paragraph + "\n\nWhat is the deadline?"))
        let realFollowup = VoicePolishLayout(collapsed: paragraph + " What is the deadline?")
        XCTAssertEqual(realFollowup?.applying("[2]"), paragraph + "\n\nWhat is the deadline?")
    }

    func testLongStatementTopicsCanBeSeparatedWithoutRewritingThem() throws {
        let background = "客户端这边要先补上离线模式的说明。方案已经定了，旧版用户仍然可以按原来的步骤恢复，文档里面要把旧版的完整例子一并保留下来。"
        let otherTopic = "本周发布还需要值班同事复查回滚流程。检查结果要留在发布记录里，之后可以查到每一次回滚的原因和相关日志。"
        let layout = try XCTUnwrap(VoicePolishLayout(collapsed: background + otherTopic))
        XCTAssertEqual(layout.applying("[3]"), background + "\n\n" + otherTopic)
    }

    func testSpokenOrdinalsBecomeNumberedItemsWithoutLosingDetails() throws {
        let raw = "我有三个事项。第一点，周五发通知。第二点，让客户端同事一起看。第三点，复查两次失败的日志。确认完再提交结果。"
        let outline = try XCTUnwrap(VoicePolishLayout.spokenOutline(in: raw))
        XCTAssertEqual(outline.itemCount, 3)
        XCTAssertEqual(outline.text, "我有三个事项。\n\n1. 周五发通知。\n\n2. 让客户端同事一起看。\n\n3. 复查两次失败的日志。确认完再提交结果。")
        XCTAssertNil(VoicePolishLayout.spokenOutline(in: "第一点的说法有问题。第三点本来要留给同事。"))
    }
}
