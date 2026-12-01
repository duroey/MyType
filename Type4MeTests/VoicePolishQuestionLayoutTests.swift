import XCTest
@testable import Type4Me

final class VoicePolishQuestionLayoutTests: XCTestCase {
    func testModelMayGroupSeveralQuestionsAndTheirAnswersWithoutEditingText() throws {
        let first = "Who can approve the extension? Can a second reviewer approve it?  I think either one can."
        let second = "When will the new schedule appear? It might take until next week."
        let layout = try XCTUnwrap(VoicePolishQuestionLayout(collapsed: first + " " + second))
        XCTAssertEqual(layout.applying("[4]"), first + "\n\n" + second)
        XCTAssertEqual(layout.applying("```json\n[4]\n```"), first + "\n\n" + second)
        for invalid in ["[]", "[1]", "[4, 3]", "[4, 4]", "[4, 9]", "Here is my answer."] {
            XCTAssertNil(layout.applying(invalid))
        }
    }

    func testAlreadyOrganizedTextShortFollowupsAndQuestionMarksInURLsSkipRepair() {
        XCTAssertNil(VoicePolishQuestionLayout(collapsed: "几点出发？要带伞吗？"))
        let paragraph = "Could you check the links at https://example.org/search?q=first and https://example.org/results?id=second before we publish the new page?"
        XCTAssertNil(VoicePolishQuestionLayout(collapsed: paragraph))
        XCTAssertNil(VoicePolishQuestionLayout(collapsed: paragraph + "\n\nWhat is the deadline?"))
        let realFollowup = VoicePolishQuestionLayout(collapsed: paragraph + " What is the deadline?")
        XCTAssertEqual(realFollowup?.applying("[2]"), paragraph + "\n\nWhat is the deadline?")
    }
}
