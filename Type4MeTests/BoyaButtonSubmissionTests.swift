import XCTest
import ApplicationServices
@testable import Type4Me

final class BoyaButtonSubmissionTests: XCTestCase {
    func testEmptyInputReceivesDefaultReply() {
        XCTAssertEqual(readInput(characterCount: 0, bundleIdentifier: nil), .defaultReply)
    }

    func testOnlyWhitespaceOrInvisibleEditorMarkersReceiveGoBeforeReturn() {
        for text in [" ", "\n", "\r\n\t", "\u{00A0}\u{3000}", "\u{2028}\u{2029}",
                     "\u{200B}", "\u{FEFF}", " \u{2060}\u{200C}\u{200D}\n"] {
            XCTAssertEqual(readInput(
                characterCount: text.utf16.count, value: text, bundleIdentifier: "com.example.editor"
            ), .defaultReply)
        }
    }

    func testExistingTextIsSubmittedWithoutAppendingGo() {
        for text in ["继续检查", "Go", "hello", "🦊", " \u{200B}字\n", "\t。 ", "👩‍💻", "\u{FFFC}"] {
            XCTAssertEqual(readInput(
                characterCount: text.utf16.count, value: text, childClasses: [[]]
            ), .returnOnly)
        }
    }

    func testLargeInputNeedsOnlyReturn() {
        XCTAssertEqual(readInput(characterCount: 1_000_000), .returnOnly)
    }

    func testUnknownOrInvalidInputDoesNotReceiveGo() {
        XCTAssertNil(readInput(characterCount: nil))
        XCTAssertNil(readInput(characterCount: -1))
        XCTAssertEqual(readInput(characterCount: 3, value: " ", childClasses: [[]]), .returnOnly)
        XCTAssertEqual(readInput(characterCount: 3, snapshot: "", childClasses: [[]]), .returnOnly)
    }

    func testSnapshotFallbackUsesTheSameBlankRuleWithOrWithoutACount() {
        for count: Int? in [nil, 2] {
            XCTAssertEqual(readInput(characterCount: count, snapshot: "\u{200B}\n", childClasses: [[]]), .defaultReply)
            XCTAssertEqual(readInput(characterCount: count, snapshot: "x\n", childClasses: [[]]), .returnOnly)
        }
        XCTAssertEqual(readInput(characterCount: nil, snapshot: ""), .defaultReply)
    }

    func testWhitespaceOnlyParagraphsDoNotNeedAnEmptyEditorMarker() {
        for app in ["com.openai.codex", "com.anthropic.claudefordesktop"] {
            XCTAssertEqual(readInput(
                characterCount: 3, value: " \n\n", bundleIdentifier: app, childClasses: [[], []]
            ), .defaultReply)
        }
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

    func testClaudePositiveCountAloneDoesNotJustifyAddingGo() {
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

    /// Replays native attributes without reading a live app or posting keyboard events.
    ///
    /// Args:
    ///   characterCount: AX-reported UTF-16 length, or nil when unsupported.
    ///   value: The control's AXValue, when available.
    ///   snapshot: Text from the bounded fallback reader, when available.
    ///   bundleIdentifier: Owner of the verified control.
    ///   editorClasses: Root CSS classes, or nil when the attribute is unavailable.
    ///   childClasses: Classes on each direct child paragraph of the editor.
    ///   deadline: Optional expired deadline for the bounded-read regression.
    /// Returns:
    ///   The production reader's submission decision for the fixture.
    private func readInput(
        characterCount: Int? = 16,
        value: String? = nil,
        snapshot: String? = nil,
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
                    case kAXNumberOfCharactersAttribute:
                        guard let characterCount else { return (.attributeUnsupported, nil) }
                        return (.success, NSNumber(value: characterCount))
                    case kAXValueAttribute:
                        guard let value else { return (.attributeUnsupported, nil) }
                        return (.success, value as CFString)
                    case "AXDOMClassList":
                        guard let editorClasses else { return (.attributeUnsupported, nil) }
                        return (.success, editorClasses as CFArray)
                    case kAXChildrenAttribute:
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
            },
            readSnapshot: { _, _, _ in snapshot }
        )
    }
}
