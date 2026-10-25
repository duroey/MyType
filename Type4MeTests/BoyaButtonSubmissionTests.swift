import XCTest
import ApplicationServices
@testable import Type4Me

final class BoyaButtonSubmissionTests: XCTestCase {
    func testEmptyInputReceivesDefaultReply() {
        XCTAssertEqual(BoyaButtonActionSender.submission(characterCount: 0), .defaultReply)
    }

    func testExistingTextIsSubmittedWithoutAppendingGo() {
        for text in ["继续检查", "Go", "hello", " ", "\n", "🦊"] {
            XCTAssertEqual(BoyaButtonActionSender.submission(characterCount: text.utf16.count), .returnOnly)
        }
    }

    func testLargeInputNeedsOnlyReturn() {
        XCTAssertEqual(BoyaButtonActionSender.submission(characterCount: 1_000_000), .returnOnly)
    }

    func testUnknownOrInvalidInputDoesNotReceiveGo() {
        XCTAssertNil(BoyaButtonActionSender.submission(characterCount: nil))
        XCTAssertNil(BoyaButtonActionSender.submission(characterCount: -1))
    }

    func testCodexEmptyComposerDoesNotCountItsVisiblePlaceholderAsDraftText() {
        // Captured from the empty Codex composer: AX counts the CSS placeholder plus a newline.
        XCTAssertEqual(readInput(characterCount: 16), .defaultReply)
    }

    func testCodexPlaceholderRecognitionDoesNotDependOnLanguageOrLabelLength() {
        XCTAssertEqual(readInput(characterCount: 41), .defaultReply)
    }

    func testClaudeEmptyComposerDoesNotCountItsStructuralNewlineAsDraftText() {
        // Captured from Claude: the empty editor exposes one newline and an empty-document marker.
        XCTAssertEqual(readInput(
            characterCount: 1, bundleIdentifier: "com.anthropic.claudefordesktop",
            editorClasses: ["tiptap", "ProseMirror"], childClasses: [["is-empty", "is-editor-empty"]]
        ), .defaultReply)
    }

    func testClaudeParagraphEmptyMarkerAloneCannotProveTheWholeDraftIsEmpty() {
        XCTAssertEqual(readInput(
            characterCount: 1, bundleIdentifier: "com.anthropic.claudefordesktop",
            editorClasses: ["tiptap", "ProseMirror"], childClasses: [["is-empty"]]
        ), .returnOnly)
    }

    func testClaudeExistingTextAndWhitespaceAreNotReplacedWithGo() {
        for count in [1, 16] {
            XCTAssertEqual(readInput(
                characterCount: count, bundleIdentifier: "com.anthropic.claudefordesktop",
                editorClasses: ["tiptap", "ProseMirror"], childClasses: [[]]
            ), .returnOnly)
        }
    }

    func testClaudeAdditionalParagraphPreventsDefaultReply() {
        XCTAssertEqual(readInput(
            characterCount: 2, bundleIdentifier: "com.anthropic.claudefordesktop",
            editorClasses: ["tiptap", "ProseMirror"], childClasses: [["is-empty", "is-editor-empty"], []]
        ), .returnOnly)
    }

    func testEmptyEditorDecorationsAreScopedToTheirVerifiedApplications() {
        XCTAssertEqual(readInput(
            bundleIdentifier: "com.anthropic.claudefordesktop", childClasses: [["placeholder"]]
        ), .returnOnly)
        for bundleIdentifier in ["com.openai.codex", "com.example.editor"] {
            XCTAssertEqual(readInput(
                characterCount: 1, bundleIdentifier: bundleIdentifier,
                childClasses: [["is-empty", "is-editor-empty"]]
            ), .returnOnly)
        }
    }

    func testTypedTextMatchingThePlaceholderLengthStillSendsOnlyReturn() {
        XCTAssertEqual(readInput(characterCount: 16, childClasses: [[]]), .returnOnly)
    }

    func testMultipleParagraphsCannotBeMistakenForAnEmptyComposer() {
        XCTAssertEqual(readInput(childClasses: [["placeholder"], []]), .returnOnly)
    }

    func testAnotherApplicationCannotUseCodexPlaceholderProof() {
        XCTAssertEqual(readInput(bundleIdentifier: "com.example.editor"), .returnOnly)
        XCTAssertEqual(readInput(bundleIdentifier: nil), .returnOnly)
    }

    func testOtherCodexControlsRetainTheirRealCharacterCount() {
        XCTAssertEqual(readInput(editorClasses: ["search-input"]), .returnOnly)
        XCTAssertEqual(readInput(editorClasses: nil), .returnOnly)
        XCTAssertEqual(readInput(childClasses: []), .returnOnly)
    }

    func testExpiredInputReadNeverChoosesGo() {
        XCTAssertNil(readInput(deadline: ProcessInfo.processInfo.systemUptime - 1))
    }

    /// Replays native metadata without reading a live app or posting keyboard events.
    ///
    /// Args:
    ///   characterCount: AX-reported UTF-16 length, including generated placeholder text.
    ///   bundleIdentifier: Owner of the verified control.
    ///   editorClasses: Root CSS classes, or nil when the attribute is unavailable.
    ///   childClasses: Classes on each direct child paragraph of the editor.
    ///   deadline: Optional expired deadline for the bounded-read regression.
    /// Returns:
    ///   The production reader's submission decision for the fixture.
    private func readInput(
        characterCount: Int = 16,
        bundleIdentifier: String? = "com.openai.codex",
        editorClasses: [String]? = ["ProseMirror"],
        childClasses: [[String]] = [["placeholder"]],
        deadline: Double? = nil
    ) -> BoyaButtonActionSender.Submission? {
        let input = AXUIElementCreateApplication(1)
        let children = childClasses.indices.map { AXUIElementCreateApplication(pid_t($0 + 2)) }
        return BoyaButtonActionSender.readSubmission(
            input, applicationBundleIdentifier: bundleIdentifier,
            configuration: .init(), deadline: deadline ?? (ProcessInfo.processInfo.systemUptime + 1),
            readAttribute: { name, element in
                if CFEqual(element, input) {
                    switch name as String {
                    case kAXNumberOfCharactersAttribute as String:
                        return (.success, NSNumber(value: characterCount))
                    case "AXDOMClassList":
                        guard let editorClasses else { return (.attributeUnsupported, nil) }
                        return (.success, editorClasses as CFArray)
                    case kAXChildrenAttribute as String:
                        return (.success, children as CFArray)
                    default:
                        return (.attributeUnsupported, nil)
                    }
                }
                if name as String == "AXDOMClassList",
                   let index = children.firstIndex(where: { CFEqual($0, element) }) {
                    return (.success, childClasses[index] as CFArray)
                }
                return (.attributeUnsupported, nil)
            }
        )
    }
}
