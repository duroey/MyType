import XCTest
@testable import Type4Me

final class AgentActivityQueryTests: XCTestCase {
    /// Natural list classifiers and ASR punctuation still require a complete selection command.
    func testNaturalChineseOrdinalsAndASRPunctuation() {
        let cases: [(String, Int)] = [
            ("第一条", 1), ("第一项", 1), ("第一个", 1),
            ("第二条。", 2), ("第三项，", 3), ("第4条！", 4),
            ("选择第五项", 5), ("选第六条", 6), ("打开第七项", 7),
            (" 第 8 条， ", 8), ("“第九项。”", 9),
            ("第10条", 10), ("第十一项", 11), ("第二十一条", 21),
            ("第四十项", 40), ("选择40", 40),
        ]
        for (text, number) in cases {
            XCTAssertEqual(AgentActivityQuery.parse(text).intent, .ordinal(number), text)
        }
    }

    /// Keeps every existing one-to-nine Chinese, numeric and English selection form usable.
    func testExistingOrdinalFormsRemainSupported() {
        let chinese = ["一", "二", "三", "四", "五", "六", "七", "八", "九"]
        let english = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth"]
        for index in chinese.indices {
            let number = index + 1
            for text in ["第\(chinese[index])个", "第\(number)个", "选\(number)",
                         "选择第\(chinese[index])个", "打开第\(chinese[index])个",
                         english[index], "the \(english[index]) one", "\(number)"] {
                XCTAssertEqual(AgentActivityQuery.parse(text).intent, .ordinal(number), text)
            }
        }
        XCTAssertEqual(AgentActivityQuery.parse("The first one,").intent, .ordinal(1))
    }

    /// Titles or multi-selection phrases must remain searches instead of opening an unrelated row.
    func testOrdinalPrefixesInsideSearchTitlesAreNotSelectionCommands() {
        for text in ["第一条量化策略", "第一项优化方案", "第一个策略", "选择第一条量化策略",
                     "打开第一条量化策略", "第一条和第二条", "第一条，第二条", "first strategy"] {
            guard case .search = AgentActivityQuery.parse(text).intent else {
                XCTFail("A complete title must remain a search: \(text)")
                continue
            }
        }
        XCTAssertEqual(AgentActivityQuery.parse("第一条量化策略").intent, .search("第一条量化策略", continuing: false))
        XCTAssertEqual(AgentActivityQuery.parse("打开第一条量化策略").intent, .search("第一条量化策略", continuing: false))
    }

    /// Invalid numeric bodies and values outside Int cannot become row indexes.
    func testInvalidOrdinalNumbersAreNotAccepted() {
        for text in ["第0条", "第-1条", "第+1项", "第1.5条", "第十一二项", "第十十条",
                     "1 2", "第1 2条", "2026 10 31", "10", "12", "40", "2026", "20261031", "01",
                     String(repeating: "9", count: 100)] {
            guard case .search = AgentActivityQuery.parse(text).intent else {
                XCTFail("Invalid ordinal was accepted: \(text)")
                continue
            }
        }
        XCTAssertEqual(AgentActivityQuery.parse("第\(Int.max)项").intent, .ordinal(Int.max))
    }

    /// Pending-choice feedback must explain the real recording trigger in both languages.
    func testSelectionFeedbackRequiresTheAgentShortcutAndRendersLanguageAtDisplayTime() {
        let result = AgentRouterResult(outcome: .selectionRequired)
        XCTAssertEqual(result.message(language: .zh), "再按 Agent 快捷键说“第一条”，或点击列表中的会话。")
        XCTAssertEqual(result.message(language: .en), "Press the Agent shortcut again and say “the first one”, or click a conversation in the list.")
        XCTAssertEqual(result.message(language: .zh), "再按 Agent 快捷键说“第一条”，或点击列表中的会话。")
    }
}
