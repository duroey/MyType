import XCTest
@testable import Type4Me

final class CorrectionLearningPanelStatusTests: XCTestCase {
    /// Keeps the one-line toast bilingual while retaining the complete spelling.
    func testNoticeIncludesLearnedWordInBothLanguages() {
        let status = CorrectionLearningPanelStatus.automaticallyLearned
        XCTAssertEqual(status.message(correctedText: "Claude Code", language: .zh), "已记住 Claude Code")
        XCTAssertEqual(status.message(correctedText: "Claude Code", language: .en), "Remembered Claude Code")
        XCTAssertEqual(status.message(correctedText: "Claude Code", language: .zh), "已记住 Claude Code")
    }

    /// A failed operation must not use the saved-word wording of a success toast.
    func testFailedOperationsUseTheirActualStatusInBothLanguages() {
        for status in [CorrectionLearningPanelStatus.saveFailed, .undoFailed] {
            for language in [AppLanguage.zh, .en] {
                XCTAssertEqual(
                    status.message(correctedText: "Claude Code", language: language),
                    status.title(language: language)
                )
            }
        }
    }

    /// Checks that an automatic save offers undo without a second confirmation.
    func testAutomaticLearningOffersLocalizedUndo() {
        let status = CorrectionLearningPanelStatus.automaticallyLearned

        XCTAssertTrue(status.allowsUndo)
        XCTAssertFalse(status.isConfirmation)
        XCTAssertEqual(status.title(language: .zh), "已记住")
        XCTAssertEqual(status.actionTitle(language: .zh), "撤销")
        XCTAssertEqual(status.title(language: .en), "Remembered")
        XCTAssertEqual(status.actionTitle(language: .en), "Undo")
        XCTAssertEqual(status.title(language: .zh), "已记住")
    }

    /// Keeps failed undo distinguishable from success and preserves its retry.
    func testFailedUndoRemainsActionableUntilStorageConfirmsSuccess() {
        let failure = CorrectionLearningPanelStatus.undoFailed
        let success = CorrectionLearningPanelStatus.undone

        XCTAssertTrue(failure.allowsUndo)
        XCTAssertFalse(failure.isConfirmation)
        XCTAssertEqual(failure.title(language: .zh), "撤销失败，请重试")
        XCTAssertEqual(failure.title(language: .en), "Couldn’t undo. Try again")
        XCTAssertEqual(failure.actionTitle(language: .zh), "重试撤销")
        XCTAssertEqual(failure.actionTitle(language: .en), "Retry undo")

        XCTAssertFalse(success.allowsUndo)
        XCTAssertTrue(success.isConfirmation)
        XCTAssertEqual(success.title(language: .zh), "已撤销")
        XCTAssertEqual(success.title(language: .en), "Undone")
        XCTAssertNil(success.actionTitle(language: .zh))
        XCTAssertNil(success.actionTitle(language: .en))
    }

    /// Preserves the existing explicit-save flow without offering a false undo.
    func testLegacySaveStatusesDoNotExposeAutomaticUndo() {
        XCTAssertEqual(CorrectionLearningPanelStatus.candidate.actionTitle(language: .zh), "添加")
        XCTAssertEqual(CorrectionLearningPanelStatus.candidate.actionTitle(language: .en), "Add")
        XCTAssertFalse(CorrectionLearningPanelStatus.saveFailed.allowsUndo)
        XCTAssertEqual(CorrectionLearningPanelStatus.saveFailed.actionTitle(language: .zh), "重试")
        XCTAssertEqual(CorrectionLearningPanelStatus.saveFailed.actionTitle(language: .en), "Retry")
        XCTAssertEqual(CorrectionLearningPanelStatus.saveFailed.title(language: .zh), "保存失败，请重试")
        XCTAssertEqual(CorrectionLearningPanelStatus.saveFailed.title(language: .en), "Couldn’t save. Try again")
        XCTAssertTrue(CorrectionLearningPanelStatus.learned.isConfirmation)
        XCTAssertNil(CorrectionLearningPanelStatus.learned.actionTitle(language: .zh))
    }
}
