import AppKit
import ApplicationServices
import XCTest
@testable import Type4Me

final class PasteboardHistoryPolicyTests: XCTestCase {
    func testOpaqueFlavorBytesAndItemOrderSurviveTemporaryPaste() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var reference: Pasteboard?
        XCTAssertEqual(PasteboardCreate(pasteboard.name.rawValue as CFString, &reference), noErr)
        let board = try XCTUnwrap(reference)
        XCTAssertEqual(PasteboardClear(board), noErr)
        let legacyName = "com.trolltech.anymime.WeChat_RichEdit_Format"
        let customName = "org.example.promise_Binary"
        let marker = PasteboardHistoryPolicy.transientType.rawValue
        let source: [[(String, Data)]] = [
            [("public.utf8-plain-text", Data("first".utf8)), (legacyName, Data([0x00, 0xff, 0x80]))],
            [(customName, Data()), (legacyName, Data([0xfe, 0x00])), (marker, Data([0x35]))],
        ]
        for (index, flavors) in source.enumerated() {
            let id = try XCTUnwrap(PasteboardItemID(bitPattern: (index + 1) * 11))
            for (name, bytes) in flavors {
                let flags: PasteboardFlavorFlags = name == legacyName ? .notSaved : []
                XCTAssertEqual(PasteboardPutItemFlavor(board, id, name as CFString, bytes as CFData, flags), noErr)
            }
        }
        let snapshot = ClipboardSnapshot.capture(from: pasteboard)
        XCTAssertTrue(snapshot.isComplete)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("temporary", forType: .string))
        snapshot.restore(to: pasteboard, expectedChangeCount: pasteboard.changeCount)

        PasteboardSynchronize(board)
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, source.count)
        for (index, flavors) in source.enumerated() {
            let names = flavors.map { $0.0 }
            XCTAssertEqual(items[index].types.map(\.rawValue), names.contains(marker) ? names : names + [marker])
            var itemID: PasteboardItemID?
            XCTAssertEqual(PasteboardGetItemIdentifier(board, index + 1, &itemID), noErr)
            let id = try XCTUnwrap(itemID)
            for (name, original) in flavors {
                var actual: CFData?
                XCTAssertEqual(PasteboardCopyItemFlavorData(board, id, name as CFString, &actual), noErr)
                XCTAssertEqual(try XCTUnwrap(actual) as Data, original)
                if name == legacyName {
                    var flags: PasteboardFlavorFlags = []
                    XCTAssertEqual(PasteboardGetItemFlavorFlags(board, id, name as CFString, &flags), noErr)
                    XCTAssertTrue(flags.contains(.notSaved))
                }
            }
        }
    }

    func testRestoredClipboardIsMarkedTransientAndPreservesAllItems() throws {
        let pasteboard = NSPasteboard(name: .init("Type4MeTests.restore.\(UUID().uuidString)"))
        pasteboard.clearContents()

        let first = NSPasteboardItem()
        first.setString("first", forType: .string)
        let second = NSPasteboardItem()
        second.setString("second", forType: .string)
        XCTAssertTrue(pasteboard.writeObjects([first, second]))

        let snapshot = TextInjectionEngine.ClipboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("temporary injection", forType: .string)
        let expectedChangeCount = pasteboard.changeCount

        snapshot.restore(to: pasteboard, expectedChangeCount: expectedChangeCount)

        let restoredItems = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(restoredItems.compactMap { $0.string(forType: .string) }, ["first", "second"])
        XCTAssertTrue(restoredItems.allSatisfy {
            $0.types.contains(PasteboardHistoryPolicy.transientType)
        })
    }

    func testEmptySnapshotClearsTemporaryInjection() {
        let pasteboard = NSPasteboard(name: .init("Type4MeTests.empty.\(UUID().uuidString)"))
        pasteboard.clearContents()
        let snapshot = TextInjectionEngine.ClipboardSnapshot.capture(from: pasteboard)

        pasteboard.setString("temporary injection", forType: .string)
        snapshot.restore(to: pasteboard, expectedChangeCount: pasteboard.changeCount)

        XCTAssertTrue(pasteboard.pasteboardItems?.isEmpty ?? true)
    }

    func testRestoreDoesNotOverwriteConcurrentClipboardChange() {
        let pasteboard = NSPasteboard(name: .init("Type4MeTests.race.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let snapshot = TextInjectionEngine.ClipboardSnapshot.capture(from: pasteboard)

        pasteboard.clearContents()
        pasteboard.setString("temporary injection", forType: .string)
        let staleExpectedChangeCount = pasteboard.changeCount
        pasteboard.clearContents()
        pasteboard.setString("user copied this", forType: .string)

        snapshot.restore(to: pasteboard, expectedChangeCount: staleExpectedChangeCount)

        XCTAssertEqual(pasteboard.string(forType: .string), "user copied this")
    }

    func testTemporaryCopyNoOpDoesNotNeedRestoration() {
        XCTAssertFalse(PasteboardHistoryPolicy.shouldRestoreTemporaryCopy(
            previousChangeCount: 10,
            currentChangeCount: 10
        ))
        XCTAssertTrue(PasteboardHistoryPolicy.shouldRestoreTemporaryCopy(
            previousChangeCount: 10,
            currentChangeCount: 11
        ))
    }
}
