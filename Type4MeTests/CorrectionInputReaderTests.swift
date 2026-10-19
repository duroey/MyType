import XCTest
@testable import Type4Me

final class CorrectionInputReaderTests: XCTestCase {
    /// Marker prefixes use UTF-16 lengths even when the field begins with an emoji.
    func testMarkerPrefixesProduceUTF16Selection() {
        XCTAssertEqual(
            CorrectionInputReader.inferredSelectionRange(
                value: "😀 Claude Code 尾", prefixToStart: "😀 ", prefixToEnd: "😀 Claude Code",
                selectedText: "Claude Code", followingText: " 尾"
            ),
            NSRange(location: 3, length: 11)
        )
    }

    /// A backwards selection yields the same ordered text range as a forward selection.
    func testReverseMarkerSelectionUsesOrderedBounds() {
        XCTAssertEqual(
            CorrectionInputReader.inferredSelectionRange(
                value: "A word Z", prefixToStart: "A word", prefixToEnd: "A ",
                selectedText: "word", followingText: " Z"
            ),
            NSRange(location: 2, length: 4)
        )
    }

    /// An empty editor's markers establish a real zero-length caret.
    func testEmptyMarkerFieldAndCaretAreConsistent() {
        XCTAssertEqual(
            CorrectionInputReader.inferredSelectionRange(
                value: "", prefixToStart: "", prefixToEnd: "", selectedText: "", followingText: ""
            ),
            NSRange(location: 0, length: 0)
        )
    }

    /// Prefixes from another field must not be treated as offsets in the current field.
    func testDifferentFieldPrefixIsRejected() {
        XCTAssertNil(CorrectionInputReader.inferredSelectionRange(
            value: "A word Z", prefixToStart: "B ", prefixToEnd: "B word",
            selectedText: "word", followingText: " Z"
        ))
    }

    /// A change during marker reads cannot be hidden by compatible prefix lengths.
    func testChangedSelectionOrSuffixIsRejected() {
        XCTAssertNil(CorrectionInputReader.inferredSelectionRange(
            value: "A word Z", prefixToStart: "A ", prefixToEnd: "A word",
            selectedText: "work", followingText: " Z"
        ))
        XCTAssertNil(CorrectionInputReader.inferredSelectionRange(
            value: "A word Z", prefixToStart: "A ", prefixToEnd: "A word",
            selectedText: "word", followingText: " Q"
        ))
    }
}
