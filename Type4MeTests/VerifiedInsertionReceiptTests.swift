import AppKit
import XCTest
@testable import Type4Me

final class VerifiedInsertionReceiptTests: XCTestCase {
    /// Keeps the tracked insertion in raw UTF-16 coordinates after an emoji.
    func testExactInsertionReturnsRawUTF16Range() {
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "😀 前 后", afterValue: "😀 前 Claude Code后",
                beforeSelectedRange: NSRange(location: 5, length: 0),
                afterSelectedRange: NSRange(location: 16, length: 0),
                insertedText: "Claude Code"
            ),
            NSRange(location: 5, length: 11)
        )
    }

    /// Accepts editor boundary sentinels without including them in a revise range.
    func testBoundaryArtifactsStillLocateExactRawInsertion() {
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "\u{200B}", afterValue: "\u{200B}\nClaude Code\n\u{200B}",
                beforeSelectedRange: NSRange(location: 1, length: 0),
                afterSelectedRange: NSRange(location: 13, length: 0),
                insertedText: "Claude Code"
            ),
            NSRange(location: 2, length: 11)
        )
    }

    /// A real trailing newline cannot be discarded like a sentinel boundary.
    func testOrdinaryTrailingNewlineMustBePreserved() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "", afterValue: "Claude Code\n",
            beforeSelectedRange: NSRange(location: 0, length: 0),
            afterSelectedRange: NSRange(location: 11, length: 0),
            insertedText: "Claude Code"
        ))
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "A\n", afterValue: "AClaude Code\n",
                beforeSelectedRange: NSRange(location: 1, length: 0),
                afterSelectedRange: NSRange(location: 12, length: 0),
                insertedText: "Claude Code"
            ),
            NSRange(location: 1, length: 11)
        )
    }

    /// Equal pre-existing text proves delivery only when the selected text becomes a caret.
    func testEqualReplacementRequiresCaretEvidence() {
        for range in [NSRange(location: 0, length: 11), nil] as [NSRange?] {
            XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
                beforeValue: "Claude Code", afterValue: "Claude Code",
                beforeSelectedRange: NSRange(location: 0, length: 11),
                afterSelectedRange: range, insertedText: "Claude Code"
            ))
        }
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "Claude Code", afterValue: "Claude Code",
                beforeSelectedRange: NSRange(location: 0, length: 11),
                afterSelectedRange: NSRange(location: 11, length: 0),
                insertedText: "Claude Code"
            ),
            NSRange(location: 0, length: 11)
        )
    }

    /// Hidden-character changes cannot substitute for a same-word caret receipt.
    func testHiddenBoundaryChangeStillRequiresEqualReplacementCaret() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "Claude Code", afterValue: "\u{200B}Claude Code\u{200B}",
            beforeSelectedRange: NSRange(location: 0, length: 11),
            afterSelectedRange: NSRange(location: 1, length: 11),
            insertedText: "Claude Code"
        ))
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "Claude Code", afterValue: "\u{200B}Claude Code\u{200B}",
                beforeSelectedRange: NSRange(location: 0, length: 11),
                afterSelectedRange: NSRange(location: 12, length: 0),
                insertedText: "Claude Code"
            ),
            NSRange(location: 1, length: 11)
        )
    }

    /// An immediate user correction is not proof of the original dictated spelling.
    func testEditedTextCannotBecomeTheInitialReceipt() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "", afterValue: "typeless",
            beforeSelectedRange: NSRange(location: 0, length: 0),
            afterSelectedRange: NSRange(location: 8, length: 0),
            insertedText: "tablets"
        ))
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "before ", afterValue: "changed Claude Code",
            beforeSelectedRange: NSRange(location: 7, length: 0),
            afterSelectedRange: NSRange(location: 19, length: 0),
            insertedText: "Claude Code"
        ))
    }

    /// Matching text elsewhere does not overrule the captured original selection.
    func testKnownSelectionRejectsInsertionAtAnotherOffset() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "A B", afterValue: "A BClaude Code",
            beforeSelectedRange: NSRange(location: 0, length: 0),
            afterSelectedRange: NSRange(location: 14, length: 0),
            insertedText: "Claude Code"
        ))
    }

    /// Unknown selections retain only the existing exact single-change fallback.
    func testMissingSelectionAcceptsExactDiffButRejectsExistingSubstring() {
        XCTAssertEqual(
            VerifiedInsertionReceipt.insertedRange(
                beforeValue: "A B", afterValue: "A Claude CodeB",
                beforeSelectedRange: nil, afterSelectedRange: nil,
                insertedText: "Claude Code"
            ),
            NSRange(location: 2, length: 11)
        )
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "A Claude CodeB", afterValue: "A Claude CodeB",
            beforeSelectedRange: nil, afterSelectedRange: nil,
            insertedText: "Claude Code"
        ))
    }

    /// A projected receipt stays conservative when its raw spelling is not unique.
    func testProjectedReceiptRejectsDuplicateRawSpellings() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "Claude Code ", afterValue: "\u{200B}Claude Code Claude Code\u{200B}",
            beforeSelectedRange: NSRange(location: 12, length: 0),
            afterSelectedRange: NSRange(location: 24, length: 0),
            insertedText: "Claude Code"
        ))
    }

    /// A raw revise range must not be guessed through altered characters inside the word.
    func testProjectedMatchWithoutExactRawWordIsRejected() {
        XCTAssertNil(VerifiedInsertionReceipt.insertedRange(
            beforeValue: "", afterValue: "Claude\u{200B} Code",
            beforeSelectedRange: NSRange(location: 0, length: 0),
            afterSelectedRange: NSRange(location: 12, length: 0),
            insertedText: "Claude Code"
        ))
    }

    /// Invalid selection offsets never overflow or bypass exact insertion proof.
    func testInvalidSelectionUsesOnlyExactDiff() {
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 0)] {
            XCTAssertEqual(
                VerifiedInsertionReceipt.insertedRange(
                    beforeValue: "A", afterValue: "AClaude Code",
                    beforeSelectedRange: range, afterSelectedRange: nil,
                    insertedText: "Claude Code"
                ),
                NSRange(location: 1, length: 11)
            )
        }
    }

    /// Identical text in another AX control cannot start a correction observer.
    func testObservationContextRejectsAnotherControlOrProcess() {
        let element = AXUIElementCreateApplication(10)
        let before = snapshot(element: element, processIdentifier: 10, value: "", selection: .init(location: 0, length: 0))
        let after = snapshot(element: element, processIdentifier: 10, value: "Claude Code", selection: .init(location: 11, length: 0))
        XCTAssertNotNil(context(before: before, after: after))

        var otherField = after
        otherField.element = AXUIElementCreateApplication(11)
        XCTAssertNil(context(before: before, after: otherField))

        var otherProcess = after
        otherProcess.processIdentifier = 11
        XCTAssertNil(context(before: before, after: otherProcess))

        var secure = after
        secure.subrole = "AXSecureTextField"
        XCTAssertNil(context(before: before, after: secure))
    }

    /// Creates a passive snapshot fixture without performing any AX reads.
    private func snapshot(
        element: AXUIElement, processIdentifier: pid_t, value: String, selection: NSRange
    ) -> TextInjectionEngine.FocusedElementSnapshot {
        .init(
            element: element, processIdentifier: processIdentifier, bundleIdentifier: "com.example.editor",
            role: "AXTextArea", value: value, selectedRange: selection,
            isEditable: true, hasFocusedElement: true
        )
    }

    /// Exercises the real snapshot-to-observer boundary using only fixture values.
    private func context(
        before: TextInjectionEngine.FocusedElementSnapshot,
        after: TextInjectionEngine.FocusedElementSnapshot
    ) -> CorrectionObservationContext? {
        TextInjectionEngine.makeObservationContext(
            before: before, after: after, pastedText: "Claude Code", sourceText: "Claude Code",
            sourceRecordID: "receipt-fixture", modeID: UUID(), outcome: .inserted
        )
    }
}
