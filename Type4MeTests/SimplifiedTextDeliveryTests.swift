import AppKit
import ApplicationServices
import XCTest
@testable import Type4Me

final class SimplifiedTextDeliveryTests: XCTestCase {
    func testWeChatFallbackRequiresMissingFocusAfterWindowSearch() {
        let noEditor = InputDeliveryDiagnostics.FocusLookupSnapshot(source: .descendant, failure: .noValue)
        XCTAssertTrue(WeChatHotkeyPasteTarget.permitsFallback(
            attemptedInWeChat: true, isForegroundFallback: true, hasExactControl: false, lookup: noEditor
        ))
        XCTAssertFalse(WeChatHotkeyPasteTarget.permitsFallback(
            attemptedInWeChat: false, isForegroundFallback: true, hasExactControl: false, lookup: noEditor
        ))
        XCTAssertFalse(WeChatHotkeyPasteTarget.permitsFallback(
            attemptedInWeChat: true, isForegroundFallback: true, hasExactControl: true, lookup: noEditor
        ))
        for failure in [InputDeliveryDiagnostics.FocusLookupFailure.ambiguous, .unsupported, .deadlineExceeded, .targetChanged] {
            XCTAssertFalse(WeChatHotkeyPasteTarget.permitsFallback(
                attemptedInWeChat: true, isForegroundFallback: true, hasExactControl: false,
                lookup: .init(source: .descendant, failure: failure)
            ))
        }
    }

    func testOpaqueEditorPasteSendsOnceAndRetainsAnUnverifiedResult() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.observe = { .unavailable }
        let queue = DispatchQueue(label: "MyType.tests.opaque-editor")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let text = "单行输入也使用粘贴"

        let result = await Task.detached { delivery.pasteIntoUnverifiableEditor(text) { target } }.value

        XCTAssertEqual(result, .pasteAttempted)
        XCTAssertEqual(board.pasteboard.string(forType: .string), text)
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(target.unicodeCalls + target.directCalls, 0)
    }

    func testOpaqueEditorPasteKeepsTheResultWhenTheWindowChangesBeforeDispatch() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.observe = { .unavailable }
        let queue = DispatchQueue(label: "MyType.tests.opaque-editor-window-change")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in target.current = false })
        let text = "保留给用户粘贴"

        let result = await Task.detached { delivery.pasteIntoUnverifiableEditor(text) { target } }.value

        XCTAssertEqual(result, .clipboardOnly)
        XCTAssertEqual(board.pasteboard.string(forType: .string), text)
        XCTAssertEqual(target.shortcutCalls + target.unicodeCalls + target.directCalls, 0)
    }

    /// Failed or incomplete keyboard delivery retains the full result for manual paste.
    func testKeyboardFailureCopiesResultForManualPaste() async {
        for attempt in [TextDeliveryAttempt.unavailable, .rejected, .uncertain, .partiallyDispatched] {
            let board = isolatedClipboard()
            let target = SimpleDeliveryTarget()
            target.unicodeResult = attempt
            let queue = DispatchQueue(label: "MyType.tests.failed-keyboard")
            let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
            let result = await Task.detached {
                delivery.deliver("本次没有完整输入的文字", retainResult: false) { target }
            }.value
            queue.sync {}
            XCTAssertEqual(result, .clipboardOnly)
            let feedback = TextInjectionEngine.deliveryOutcome(result)
            XCTAssertTrue(feedback.requiresAttention)
            XCTAssertTrue(feedback.completionMessage.contains(L("复制", "Copied")))
            XCTAssertEqual(board.pasteboard.string(forType: .string), "本次没有完整输入的文字")
            XCTAssertFalse(board.pasteboard.types?.contains(PasteboardHistoryPolicy.transientType) == true)
            XCTAssertEqual(target.unicodeCalls, 1)
            XCTAssertEqual(target.shortcutCalls + target.directCalls, 0)
        }
    }

    /// Missing input focus copies both single-line and multiline results without sending input.
    func testMissingTargetCopiesWithoutDispatch() async {
        for text in ["没有输入框", "没有输入框\n第二行"] {
            let board = isolatedClipboard()
            let target = SimpleDeliveryTarget()
            target.current = false
            let queue = DispatchQueue(label: "MyType.tests.missing-input")
            let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
            let result = await Task.detached {
                delivery.deliver(text, retainResult: false) { target }
            }.value
            queue.sync {}
            XCTAssertEqual(result, .clipboardOnly)
            XCTAssertEqual(board.pasteboard.string(forType: .string), text)
            XCTAssertEqual(target.unicodeCalls + target.shortcutCalls + target.directCalls, 0)
        }
    }

    /// Failed paste cleanup cannot overwrite the result retained for manual paste.
    func testFailedPasteKeepsResultAfterTemporaryClipboardCleanup() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.shortcut = { false }
        let queue = DispatchQueue(label: "MyType.tests.failed-paste")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver("第一行\n第二行", retainResult: false) { target }
        }.value
        queue.sync {}
        XCTAssertEqual(result, .clipboardOnly)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "第一行\n第二行")
        XCTAssertFalse(board.pasteboard.types?.contains(PasteboardHistoryPolicy.transientType) == true)
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(target.unicodeCalls + target.directCalls, 0)
    }

    /// A focused button or page without editing evidence must not qualify as an editor.
    func testNonInputControlsDoNotQualifyForAutomaticDelivery() {
        for role in ["AXButton", "AXCheckBox", "AXRadioButton", "AXStaticText", "AXWindow",
                     "AXWebArea", "AXGroup", "AXScrollArea"] {
            XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
                role: role, subrole: nil, isEnabled: true, isEditable: nil
            ), .blocked)
        }
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: nil, subrole: nil, isEnabled: nil, isEditable: nil, metadataReadable: false
        ), .blocked)
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: "AXButton", subrole: nil, isEnabled: true, isEditable: true
        ), .blocked)
    }

    /// Text controls need no AXEditable flag; custom editors need positive editing evidence.
    func testEditableControlsRetainAutomaticDelivery() {
        for role in ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"] {
            XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
                role: role, subrole: nil, isEnabled: true, isEditable: nil
            ), .verifiableText)
        }
        for role in ["AXGroup", "AXWebArea"] {
            XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
                role: role, subrole: nil, isEnabled: true, isEditable: true
            ), .opaque)
        }
    }

    /// A failed clipboard write must not tell the user that a manual copy is ready.
    func testClipboardFallbackWriteFailureIsReported() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.current = false
        let queue = DispatchQueue(label: "MyType.tests.failed-copy")
        let delivery = TextDeliveryCoordinator(
            clipboard: RejectingRecoveryClipboard(base: board), queue: queue, wait: { _ in }
        )
        let result = await Task.detached {
            delivery.deliver("待复制内容", retainResult: false) { target }
        }.value
        XCTAssertEqual(result, .clipboardWriteFailed)
        XCTAssertTrue(TextInjectionEngine.deliveryOutcome(result).requiresAttention)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
        XCTAssertEqual(target.unicodeCalls + target.shortcutCalls, 0)
    }

    /// Early preflight failures wait behind an earlier paste before keeping the fallback.
    func testManualCopyWaitsForEarlierPasteCleanup() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.manual-copy-order")
        let releaseCleanup = DispatchSemaphore(value: 0)
        var paused = false
        var cleanupTimedOut = false
        target.observe = { target.shortcutCalls > 0 ? .unavailable : .unchanged }
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in
            if target.shortcutCalls > 0, !paused {
                paused = true
                cleanupTimedOut = releaseCleanup.wait(timeout: .now() + 2) == .timedOut
            }
        })
        let first = await Task.detached {
            delivery.deliver("上一段\n待粘贴", retainResult: false) { target }
        }.value
        XCTAssertEqual(first, .inputDispatched)
        let fallback = Task.detached { delivery.copyForManualPaste("下一段找不到输入框") }
        releaseCleanup.signal()
        let result = await fallback.value
        queue.sync {}
        XCTAssertEqual(result, .clipboardOnly)
        XCTAssertFalse(cleanupTimedOut)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "下一段找不到输入框")
        XCTAssertFalse(board.pasteboard.types?.contains(PasteboardHistoryPolicy.transientType) == true)
    }

    /// An unavailable keyboard route must not silently switch to AX writing.
    func testKeyboardFailureDoesNotWriteWithAccessibility() {
        let target = SimpleDeliveryTarget()
        target.unicodeResult = .unavailable
        XCTAssertEqual(ClipboardFreeDeliveryTransaction().deliver(to: target), .notDelivered)
        XCTAssertEqual(target.unicodeCalls, 1)
        XCTAssertEqual(target.directCalls, 0)
    }

    /// Unavailable paste actions restore the clipboard without attempting an AX write.
    func testUnavailablePasteRestoresClipboardWithoutDirectWrite() {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.shortcut = { false }
        let result = ClipboardDeliveryTransaction(clipboard: board, wait: { _ in })
            .deliver("first\nsecond", to: target, restoreOriginal: true)
        XCTAssertEqual(result, .notDelivered)
        XCTAssertEqual(target.directCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// A plain-text paste must preserve the original image, rich text and file URL.
    func testTemporaryPastePreservesNonTextClipboardFormats() {
        let board = isolatedClipboard()
        let item = NSPasteboardItem()
        let formats: [NSPasteboard.PasteboardType: Data] = [
            .png: Data([137, 80, 78, 71]),
            .rtf: Data("{\\rtf1 original}".utf8),
            .fileURL: Data("file:///tmp/original.png".utf8)
        ]
        for (type, data) in formats { item.setData(data, forType: type) }
        board.pasteboard.clearContents()
        XCTAssertTrue(board.pasteboard.writeObjects([item]))
        let target = SimpleDeliveryTarget()
        var received: String?
        target.shortcut = {
            received = board.pasteboard.string(forType: .string)
            return true
        }
        target.observe = { received != nil ? .inserted : .unchanged }
        XCTAssertEqual(ClipboardDeliveryTransaction(clipboard: board, wait: { _ in })
            .deliver("first\nsecond", to: target, restoreOriginal: true), .inserted)
        XCTAssertEqual(received, "first\nsecond")
        for (type, data) in formats {
            XCTAssertEqual(board.pasteboard.data(forType: type), data)
        }
    }

    /// A target change must leave the original clipboard untouched.
    func testChangedTargetDoesNotLeaveDictationOnClipboard() {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.current = false
        XCTAssertEqual(ClipboardDeliveryTransaction(clipboard: board, wait: { _ in })
            .deliver("first\nsecond", to: target, restoreOriginal: true), .notDelivered)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
        XCTAssertEqual(target.shortcutCalls + target.directCalls, 0)
    }

    /// Single-line length never selects paste; every standard line separator does.
    func testRoutingDependsOnLineBreaksRatherThanLength() {
        XCTAssertFalse(TextDeliveryCoordinator.requiresPaste(String(repeating: "长文本😀", count: 2_000)))
        for separator in ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"] {
            XCTAssertTrue(TextDeliveryCoordinator.requiresPaste("first\(separator)second"))
        }
    }

    func testOnlyMatchingEditorURLsRequirePasteForSingleLine() throws {
        let editorPages = [
            "https://docs.google.com/document/d/document-id/edit",
            "https://docs.qq.com/doc/document-id",
            "https://docs.qq.com/sheet/sheet-id?tab=1",
        ]
        let otherPages = [
            "http://docs.qq.com/doc/document-id",
            "https://docs.qq.com.example.org/doc/document-id",
            "https://docs.google.com/document/",
            "https://docs.google.com/document/download",
            "https://docs.google.com/spreadsheets/d/sheet-id/edit",
            "https://docs.qq.com/home?url=https://docs.qq.com/doc/document-id",
        ]
        for page in editorPages {
            let url = try XCTUnwrap(URL(string: page))
            XCTAssertTrue(TextDeliveryCoordinator.requiresPaste("single line", pageURL: url), page)
        }
        for page in otherPages {
            let url = try XCTUnwrap(URL(string: page))
            XCTAssertFalse(TextDeliveryCoordinator.requiresPaste("single line", pageURL: url), page)
        }
    }

    func testPreferredWebAreaAllowsPasteWhenEditabilityIsUnknown() {
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: "AXWebArea", subrole: nil, isEnabled: true, isEditable: nil, allowsOpaqueWebArea: true
        ), .opaque)
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: "AXWebArea", subrole: "AXSecureTextField", isEnabled: true, isEditable: nil, allowsOpaqueWebArea: true
        ), .blocked)
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: "AXWebArea", subrole: nil, isEnabled: true, isEditable: false, allowsOpaqueWebArea: true
        ), .blocked)
        XCTAssertEqual(NativeTextDeliveryTarget.controlAccess(
            role: "AXButton", subrole: nil, isEnabled: true, isEditable: nil, allowsOpaqueWebArea: true
        ), .blocked)
    }

    /// The integrated single-line path neither pastes nor changes the user's clipboard.
    func testSingleLineUsesKeyboardAndPreservesClipboard() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.single-line")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver(
                String(repeating: "长文本😀", count: 2_000), retainResult: false, bundleIdentifier: "com.google.Chrome",
                pageURL: URL(string: "https://docs.google.com/document/")
            ) { target }
        }.value
        queue.sync {}
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(target.unicodeCalls, 1)
        XCTAssertEqual(target.shortcutCalls + target.directCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// AppKit can offer a virtual UTF-8 type for an item whose raw text is only UTF-16.
    func testWeChatPastesOnceAndRestoresOriginalUTF16AndPrivateFormats() async throws {
        let board = isolatedClipboard()
        var reference: Pasteboard?
        XCTAssertEqual(PasteboardCreate(board.pasteboard.name.rawValue as CFString, &reference), noErr)
        let raw = try XCTUnwrap(reference)
        XCTAssertEqual(PasteboardClear(raw), noErr)
        let item = try XCTUnwrap(PasteboardItemID(bitPattern: 3))
        let formats: [(String, Data)] = [
            ("public.utf16-plain-text", try XCTUnwrap("原内容".data(using: .utf16LittleEndian))),
            ("com.trolltech.anymime.WeChat_RichEdit_Format", Data([0xff, 0x00, 0x80])),
        ]
        for (name, bytes) in formats {
            XCTAssertEqual(PasteboardPutItemFlavor(raw, item, name as CFString, bytes as CFData, []), noErr)
        }

        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.wechat-utf16")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        var received: String?
        target.shortcut = {
            received = board.pasteboard.string(forType: .string)
            return true
        }
        target.observe = { received == nil ? .unchanged : .inserted }
        let result = await Task.detached {
            delivery.deliver("口述内容", retainResult: false, bundleIdentifier: "com.tencent.xinWeChat") { target }
        }.value
        queue.sync {}

        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(received, "口述内容")
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(target.unicodeCalls + target.directCalls, 0)
        let restored = try XCTUnwrap(board.capture().items.first)
        XCTAssertEqual(restored.map(\.name), formats.map { $0.0 } + [PasteboardHistoryPolicy.transientType.rawValue])
        XCTAssertEqual(restored.prefix(formats.count).map(\.bytes), formats.map { $0.1 })
    }

    func testPreferredAppPastesSingleLineOnceWithoutReadback() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        target.observe = { .unavailable }
        let queue = DispatchQueue(label: "MyType.tests.preferred-paste-app")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver("单行文字", retainResult: false, bundleIdentifier: "COM.MICROSOFT.EXCEL") { target }
        }.value
        queue.sync {}

        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(target.unicodeCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    func testPreferredWebPagePastesSingleLineInChrome() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let text = "一行口述"
        target.observe = { .unavailable }
        target.shortcut = { board.pasteboard.string(forType: .string) == text }
        let queue = DispatchQueue(label: "MyType.tests.preferred-paste-page")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver(
                text, retainResult: false, bundleIdentifier: "com.google.Chrome",
                pageURL: URL(string: "https://docs.google.com/document/d/document-id/edit")
            ) { target }
        }.value
        queue.sync {}

        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(target.unicodeCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// Keeping a result is independent of how its text is inserted.
    func testExplicitCopyPreferenceStillUsesKeyboardForSingleLine() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.single-line-retained")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver("hello", retainResult: true) { target }
        }.value
        queue.sync {}
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(target.unicodeCalls, 1)
        XCTAssertEqual(target.shortcutCalls + target.directCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "hello")
    }

    /// Dispatch feedback is available while cleanup is deliberately paused in the background.
    func testMultilineFeedbackDoesNotWaitForClipboardRestoration() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.multiline-feedback")
        let releaseCleanup = DispatchSemaphore(value: 0)
        var cleanupPaused = false
        var cleanupTimedOut = false
        var received: String?
        target.shortcut = {
            received = board.pasteboard.string(forType: .string)
            return true
        }
        target.observe = { target.shortcutCalls > 0 ? .unavailable : .unchanged }
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in
            if target.shortcutCalls > 0, !cleanupPaused {
                cleanupPaused = true
                cleanupTimedOut = releaseCleanup.wait(timeout: .now() + 2) == .timedOut
            }
        })
        let result = await Task.detached {
            delivery.deliver("first\nsecond", retainResult: false) { target }
        }.value
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertEqual(received, "first\nsecond")
        XCTAssertEqual(board.pasteboard.string(forType: .string), "first\nsecond")
        releaseCleanup.signal()
        queue.sync {}
        XCTAssertFalse(cleanupTimedOut)
        XCTAssertEqual(target.unicodeCalls + target.directCalls, 0)
        XCTAssertEqual(target.shortcutCalls, 1)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// The next dictation cannot snapshot the previous dictation's temporary clipboard.
    func testConsecutiveMultilineDeliveriesShareTheCleanupLane() async {
        let board = isolatedClipboard()
        let first = SimpleDeliveryTarget()
        let second = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.multiline-consecutive")
        let releaseCleanup = DispatchSemaphore(value: 0)
        var didPause = false
        var cleanupTimedOut = false
        var received: [String] = []
        first.shortcut = {
            received.append(board.pasteboard.string(forType: .string) ?? "")
            return true
        }
        second.shortcut = {
            received.append(board.pasteboard.string(forType: .string) ?? "")
            return true
        }
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in
            if first.shortcutCalls > 0, !didPause {
                didPause = true
                cleanupTimedOut = releaseCleanup.wait(timeout: .now() + 2) == .timedOut
            }
        })
        let firstResult = await Task.detached {
            delivery.deliver("first\nmessage", retainResult: false) { first }
        }.value
        let secondResult = Task.detached {
            delivery.deliver("second\nmessage", retainResult: false) { second }
        }
        XCTAssertEqual(firstResult, .inputDispatched)
        XCTAssertEqual(second.shortcutCalls, 0)
        releaseCleanup.signal()
        let result = await secondResult.value
        queue.sync {}
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertFalse(cleanupTimedOut)
        XCTAssertEqual(received, ["first\nmessage", "second\nmessage"])
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// Submitting text and copying something new after dispatch cannot be undone by cleanup.
    func testEnterAndNewCopyAfterDispatchKeepNormalFeedbackAndNewClipboard() async {
        let board = isolatedClipboard()
        let target = SimpleDeliveryTarget()
        let queue = DispatchQueue(label: "MyType.tests.multiline-submitted")
        target.shortcut = {
            _ = board.write("user copy", transient: false)
            return true
        }
        target.observe = { target.shortcutCalls > 0 ? .changed : .unchanged }
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let result = await Task.detached {
            delivery.deliver("first\nsecond", retainResult: false) { target }
        }.value
        queue.sync {}
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertFalse(TextInjectionEngine.deliveryOutcome(result).requiresAttention)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "user copy")
        XCTAssertEqual(target.shortcutCalls, 1)
    }

    /// Refusing an incomplete snapshot must happen before replacing any clipboard contents.
    func testOversizedSnapshotDoesNotChangeClipboardOrDispatch() {
        let backing = isolatedClipboard()
        var configuration = TextDeliveryConfiguration()
        configuration.maximumClipboardSnapshotBytes = 2
        let board = SystemTextDeliveryClipboard(pasteboard: backing.pasteboard, configuration: configuration)
        let target = SimpleDeliveryTarget()
        XCTAssertEqual(ClipboardDeliveryTransaction(clipboard: board, wait: { _ in })
            .deliver("first\nsecond", to: target, restoreOriginal: true), .clipboardBackupUnavailable)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
        XCTAssertEqual(target.shortcutCalls + target.directCalls, 0)
    }

    func testMultilineAndFollowingShortUtteranceEachReachEditorOnce() async {
        let board = isolatedClipboard()
        let queue = DispatchQueue(label: "MyType.tests.previous-utterance")
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in })
        let first = SimpleDeliveryTarget()
        let last = SimpleDeliveryTarget()
        var field = ""
        first.shortcut = {
            field += board.pasteboard.string(forType: .string) ?? ""
            return true
        }
        first.observe = { field.isEmpty ? .unchanged : .inserted }
        last.onUnicode = { field += "最后一句。" }
        let outcomes = await Task.detached {
            let a = delivery.deliver("第一段。\n第二段。", retainResult: false) { first }
            let b = delivery.deliver("最后一句。", retainResult: false) { last }
            return [a, b]
        }.value
        queue.sync {}
        XCTAssertEqual(outcomes, [.inputDispatched, .inputDispatched])
        XCTAssertEqual(field, "第一段。\n第二段。最后一句。")
        XCTAssertEqual(first.shortcutCalls, 1)
        XCTAssertEqual(last.unicodeCalls, 1)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    func testBackupFailureCopiesFullTextWithoutResending() async {
        for (text, bundle) in [("单行口述", "com.tencent.xinWeChat"), ("一\n二", "com.example.Editor")] {
            let board = isolatedClipboard()
            let unavailable = FirstSnapshotUnavailableClipboard(base: board)
            let target = SimpleDeliveryTarget()
            let delivery = TextDeliveryCoordinator(clipboard: unavailable, wait: { _ in })
            let result = await Task.detached {
                delivery.deliver(text, retainResult: false, bundleIdentifier: bundle) { target }
            }.value

            XCTAssertEqual(result, .clipboardOnly)
            XCTAssertEqual(TextInjectionEngine.deliveryOutcome(result), .copiedToClipboard)
            XCTAssertEqual(unavailable.captures, 1)
            XCTAssertEqual(target.shortcutCalls + target.unicodeCalls + target.directCalls, 0)
            XCTAssertEqual(board.pasteboard.string(forType: .string), text)
            XCTAssertFalse(board.pasteboard.types?.contains(PasteboardHistoryPolicy.transientType) == true)
        }
    }

    func testNewCopyDuringFailedBackupTakesPrecedenceOverDictation() async {
        let board = isolatedClipboard()
        let unavailable = FirstSnapshotUnavailableClipboard(base: board)
        unavailable.duringCapture = { _ = board.write("user copy", transient: false) }
        let delivery = TextDeliveryCoordinator(clipboard: unavailable, wait: { _ in })
        let target = SimpleDeliveryTarget()
        let result = await Task.detached { delivery.deliver("一\n二", retainResult: false) { target } }.value
        XCTAssertEqual(result, .clipboardChanged)
        XCTAssertEqual(unavailable.captures, 1)
        XCTAssertEqual(target.shortcutCalls, 0)
        XCTAssertEqual(board.pasteboard.string(forType: .string), "user copy")
    }

    func testFailedTemporaryWriteOnlyReportsCopyWhenPermanentWriteSucceeds() async {
        for canCopy in [true, false] {
            let board = isolatedClipboard()
            let clipboard = RejectingRecoveryClipboard(base: board, allowPermanentCopy: canCopy)
            let target = SimpleDeliveryTarget()
            let delivery = TextDeliveryCoordinator(clipboard: clipboard, wait: { _ in })
            let result = await Task.detached { delivery.deliver("一\n二", retainResult: false) { target } }.value
            XCTAssertEqual(result, canCopy ? .clipboardOnly : .clipboardWriteFailed)
            XCTAssertEqual(target.shortcutCalls, 0)
            XCTAssertEqual(board.pasteboard.string(forType: .string), canCopy ? "一\n二" : "original")
        }
    }

    /// A later target snapshots the field after the earlier paste has actually changed it.
    func testQueuedTargetCapturesContentAfterPreviousPaste() async {
        let board = isolatedClipboard()
        let queue = DispatchQueue(label: "MyType.tests.delayed-paste")
        let deliveryLane = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: deliveryLane, value: true)
        let releaseFirstPaste = DispatchSemaphore(value: 0)
        var field = "original field"
        var firstDispatched = false
        var firstConsumed = false
        var cleanupTimedOut = false
        var secondBaseline: String?
        let delivery = TextDeliveryCoordinator(clipboard: board, queue: queue, wait: { _ in
            if firstDispatched, !firstConsumed {
                cleanupTimedOut = releaseFirstPaste.wait(timeout: .now() + 2) == .timedOut
                field += "first\nmessage"
                firstConsumed = true
            }
        })
        let firstResult = await Task.detached {
            delivery.deliver("first\nmessage", retainResult: false) {
                XCTAssertEqual(DispatchQueue.getSpecific(key: deliveryLane), true)
                let target = SimpleDeliveryTarget()
                let baseline = field
                target.observe = { field == baseline ? .unchanged : .inserted }
                target.shortcut = {
                    firstDispatched = true
                    return true
                }
                return target
            }
        }.value
        let secondResult = Task.detached {
            delivery.deliver("second\nmessage", retainResult: false) {
                XCTAssertEqual(DispatchQueue.getSpecific(key: deliveryLane), true)
                let target = SimpleDeliveryTarget()
                let baseline = field
                secondBaseline = baseline
                target.observe = {
                    if field == baseline { return .unchanged }
                    return field == baseline + "second\nmessage" ? .inserted : .changed
                }
                target.shortcut = {
                    field += board.pasteboard.string(forType: .string) ?? ""
                    return true
                }
                return target
            }
        }
        XCTAssertEqual(firstResult, .inputDispatched)
        releaseFirstPaste.signal()
        let result = await secondResult.value
        queue.sync {}
        XCTAssertEqual(result, .inputDispatched)
        XCTAssertFalse(cleanupTimedOut)
        XCTAssertEqual(secondBaseline, "original fieldfirst\nmessage")
        XCTAssertEqual(field, "original fieldfirst\nmessagesecond\nmessage")
        XCTAssertEqual(board.pasteboard.string(forType: .string), "original")
    }

    /// A stalled lazy provider times out, rejects overlapping reads, then releases its capacity.
    func testClipboardReaderTimeoutDoesNotQueueMoreWork() {
        let queue = DispatchQueue(label: "MyType.tests.clipboard-reader")
        let reader = ClipboardSnapshotReader(queue: queue)
        let releaseProvider = DispatchSemaphore(value: 0)
        let expected = ClipboardSnapshot(items: [], changeCount: 42)
        let first = reader.read(timeout: 0.05) {
            _ = releaseProvider.wait(timeout: .now() + 2)
            return expected
        }
        XCTAssertFalse(first.isComplete)
        let overlapping = reader.read(timeout: 0.05) {
            XCTFail("A busy reader must not enqueue another provider call")
            return expected
        }
        XCTAssertFalse(overlapping.isComplete)
        releaseProvider.signal()
        queue.sync {}
        let fresh = reader.read(timeout: 1) { expected }
        XCTAssertTrue(fresh.isComplete)
        XCTAssertEqual(fresh.changeCount, 42)
    }

    /// Creates a private board; these tests never access the user's clipboard.
    ///
    /// Returns:
    ///   A clipboard fixture released after the test.
    private func isolatedClipboard() -> SystemTextDeliveryClipboard {
        let board = NSPasteboard(name: .init("MyType.simple-delivery.\(UUID().uuidString)"))
        let clipboard = SystemTextDeliveryClipboard(pasteboard: board)
        XCTAssertNotNil(clipboard.write("original", transient: false))
        addTeardownBlock { board.releaseGlobally() }
        return clipboard
    }
}

private final class FirstSnapshotUnavailableClipboard: TextDeliveryClipboard {
    let base: SystemTextDeliveryClipboard
    var changeCount: Int { base.changeCount }
    var duringCapture: () -> Void = {}
    private(set) var captures = 0

    init(base: SystemTextDeliveryClipboard) { self.base = base }
    func capture() -> ClipboardSnapshot {
        captures += 1
        if captures == 1 {
            let previous = changeCount
            duringCapture()
            return ClipboardSnapshot(items: [], changeCount: previous, isComplete: false)
        }
        return base.capture()
    }
    func write(
        _ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot?, ifUnchangedSince generation: Int
    ) -> TextDeliveryClipboardReceipt? {
        base.write(text, transient: transient, restoring: snapshot, ifUnchangedSince: generation)
    }
    func owns(_ text: String, receipt: TextDeliveryClipboardReceipt) -> Bool { base.owns(text, receipt: receipt) }
    func restore(_ snapshot: ClipboardSnapshot, changeCount: Int) { base.restore(snapshot, changeCount: changeCount) }
}

private final class SimpleDeliveryTarget: TextDeliveryTarget, ClipboardFreeTextDeliveryTarget {
    var current = true
    var unicodeResult: TextDeliveryAttempt = .dispatched
    var unicodeCalls = 0
    var onUnicode: () -> Void = {}
    var directCalls = 0
    var shortcutCalls = 0
    var shortcut: () -> Bool = { true }
    var observe: () -> TextDeliveryObservation = { .unchanged }

    func isCurrent() -> Bool { current }
    func observation() -> TextDeliveryObservation { observe() }
    func insertUsingUnicode(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        guard shouldDispatch() else { return .unavailable }
        unicodeCalls += 1
        onUnicode()
        return unicodeResult
    }
    func insertDirectly(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        directCalls += 1
        return .dispatched
    }
    func pasteUsingShortcut(shouldDispatch: () -> Bool) -> Bool {
        guard shouldDispatch() else { return false }
        shortcutCalls += 1
        return shortcut()
    }
    func pasteUsingMenu(shouldDispatch: () -> Bool) -> TextDeliveryAttempt { .unavailable }
}

/// Isolates a failed OS clipboard write while keeping snapshot and ownership behavior real.
private struct RejectingRecoveryClipboard: TextDeliveryClipboard {
    let base: SystemTextDeliveryClipboard
    var allowPermanentCopy = false
    var changeCount: Int { base.changeCount }

    func capture() -> ClipboardSnapshot { base.capture() }
    func write(
        _ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot?, ifUnchangedSince generation: Int
    ) -> TextDeliveryClipboardReceipt? {
        guard allowPermanentCopy, !transient else { return nil }
        return base.write(text, transient: false, restoring: snapshot, ifUnchangedSince: generation)
    }
    func owns(_ text: String, receipt: TextDeliveryClipboardReceipt) -> Bool { base.owns(text, receipt: receipt) }
    func restore(_ snapshot: ClipboardSnapshot, changeCount: Int) { base.restore(snapshot, changeCount: changeCount) }
}
