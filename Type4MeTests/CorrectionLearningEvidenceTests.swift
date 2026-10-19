import AppKit
import XCTest
@testable import Type4Me

final class CorrectionLearningEvidenceTests: XCTestCase {
    /// Editor paragraph artifacts may permit observation without permitting automatic rewriting.
    func testEmptyParagraphDisappearingProducesObservationOnlyEvidence() throws {
        let element = AXUIElementCreateApplication(10)
        let before = snapshot(element: element, value: "\n", caret: 1)
        let after = snapshot(element: element, value: "我试试，这个 Tableau 到底行不行？", caret: 21)
        let context = try XCTUnwrap(makeContext(before: before, after: after))
        XCTAssertFalse(context.permitsAutomaticReplacement)
        XCTAssertEqual(context.injectedRange, NSRange(location: 0, length: after.value!.utf16.count))
    }

    /// A node-relative selection must not prevent a unique newly appearing utterance being observed.
    func testNodeRelativeSelectionDoesNotBecomeRewritePermission() throws {
        let element = AXUIElementCreateApplication(10)
        let utterance = "我试试，这个 Tableau 到底行不行？"
        let before = snapshot(element: element, value: "原有文字\n", caret: 0)
        let after = snapshot(element: element, value: "原有文字\n" + utterance, caret: utterance.utf16.count)
        let context = try XCTUnwrap(makeContext(before: before, after: after))
        XCTAssertFalse(context.permitsAutomaticReplacement)
        XCTAssertEqual(context.injectedRange.location, "原有文字\n".utf16.count)
    }

    /// The same compatibility path still rejects another control and secure input.
    func testObservationOnlyEvidenceRetainsIdentityAndSensitiveFieldGuards() {
        let element = AXUIElementCreateApplication(10)
        let before = snapshot(element: element, value: "\n", caret: 1)
        var after = snapshot(element: AXUIElementCreateApplication(11), value: "我试试，这个 Tableau 到底行不行？", caret: 21)
        XCTAssertNil(makeContext(before: before, after: after))
        after.element = element
        after.subrole = "AXSecureTextField"
        XCTAssertNil(makeContext(before: before, after: after))
    }

    /// Matching an existing sentence alone never establishes ownership of a new dictation.
    func testPreexistingUtteranceDoesNotStartCompatibilityObservation() {
        let element = AXUIElementCreateApplication(10)
        let value = "我试试，这个 Tableau 到底行不行？"
        let before = snapshot(element: element, value: value, caret: 0)
        let after = snapshot(element: element, value: value, caret: 0)
        XCTAssertNil(makeContext(before: before, after: after))
    }

    /// Exact AX receipts retain their existing permission; marker coordinates do not gain it.
    func testMarkerSnapshotCannotBeUpgradedEvenWhenValuesLookExact() throws {
        let element = AXUIElementCreateApplication(10)
        let before = snapshot(element: element, value: "", caret: 0)
        var after = snapshot(element: element, value: "我试试，这个 Tableau 到底行不行？", caret: 21)
        XCTAssertTrue(try XCTUnwrap(makeContext(before: before, after: after)).permitsAutomaticReplacement)
        after.isLearningSnapshotOnly = true
        XCTAssertFalse(try XCTUnwrap(makeContext(before: before, after: after)).permitsAutomaticReplacement)
    }

    /// Builds passive fixtures without reading or writing any real application.
    private func snapshot(element: AXUIElement, value: String, caret: Int) -> TextInjectionEngine.FocusedElementSnapshot {
        .init(element: element, processIdentifier: 10, bundleIdentifier: "com.example.editor",
              role: "AXTextArea", value: value, selectedRange: NSRange(location: caret, length: 0),
              isEditable: true, hasFocusedElement: true)
    }

    /// Exercises the production observation permission boundary with fixture data only.
    private func makeContext(
        before: TextInjectionEngine.FocusedElementSnapshot, after: TextInjectionEngine.FocusedElementSnapshot
    ) -> CorrectionObservationContext? {
        TextInjectionEngine.makeObservationContext(
            before: before, after: after, pastedText: "我试试，这个 Tableau 到底行不行？",
            sourceText: "我试试，这个 Tableau 到底行不行？", sourceRecordID: "fixture", modeID: UUID(),
            outcome: .inserted, allowLearningBaseline: true
        )
    }
}
