import XCTest
@testable import Type4Me

final class InputDeliveryDiagnosticsTests: XCTestCase {
    /// New stores have no dependency on real applications, controls, or previous diagnostics.
    func testNewStoreIsEmpty() {
        let snapshot = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype").snapshot()
        XCTAssertNil(snapshot.lastExternalFocus)
        XCTAssertNil(snapshot.lastDelivery)
    }

    /// Opening this app's settings must retain the last external target, including its timestamp.
    func testOwnSettingsCannotReplaceTheExternalFocusSnapshot() {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        store.recordExternalFocus(
            bundleIdentifier: "com.test.editor", proof: .system, role: .textArea,
            isEditable: true, isSecure: false
        )
        let original = store.snapshot().lastExternalFocus
        store.recordExternalFocus(
            bundleIdentifier: "com.test.mytype", proof: .system, role: .textField,
            isEditable: true, isSecure: false
        )
        XCTAssertEqual(store.snapshot().lastExternalFocus, original)
    }

    /// Arbitrary AX strings cannot become role metadata or leak through copied diagnostics.
    func testRoleAndBundleMetadataAreAllowlisted() throws {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        let untrusted = "window title / selected text\nprivate payload"
        store.recordExternalFocus(
            bundleIdentifier: untrusted, proof: .frontmostFallback,
            role: .init(whitelisting: untrusted), isEditable: nil, isSecure: nil
        )
        let snapshot = store.snapshot()
        XCTAssertNil(snapshot.lastExternalFocus?.bundleIdentifier)
        XCTAssertEqual(snapshot.lastExternalFocus?.role, .other)
        XCTAssertEqual(InputDeliveryDiagnostics.ControlRole(whitelisting: nil), .unknown)
        XCTAssertEqual(InputDeliveryDiagnostics.ControlRole(whitelisting: "AXWebArea"), .webArea)
        let data = try JSONEncoder().encode(snapshot)
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("private payload"))
        XCTAssertFalse(encoded.contains("selected text"))
    }

    /// A generic manual-copy result must keep the actual failure and its original time.
    func testManualPastePreservesSpecificFailure() {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        for reason in [InputDeliveryDiagnostics.DeliveryReason.postEventNotReady, .noFocus, .targetChanged, .partiallyDispatched] {
            store.recordDelivery(reason: reason)
            let original = store.snapshot().lastDelivery
            store.recordDelivery(reason: .notDispatched, preservingSpecificFailure: true)
            XCTAssertEqual(store.snapshot().lastDelivery, original)
        }
        store.recordDelivery(reason: .success)
        XCTAssertEqual(store.snapshot().lastDelivery?.reason, .success)
    }

    /// Later focus polling and manual-copy recovery cannot erase the delivery's lookup failure.
    func testDeliveryLookupIsPinnedToItsOwnAttempt() throws {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        let lookup = InputDeliveryDiagnostics.FocusLookupSnapshot(
            source: .application, failure: .cannotComplete, activation: .enabled, hasElement: false
        )
        store.recordDelivery(reason: .noFocus, focusLookup: lookup)
        store.recordExternalFocus(
            bundleIdentifier: "com.test.other", proof: .system, role: .textArea,
            isEditable: true, isSecure: false
        )
        store.recordDelivery(reason: .notDispatched, preservingSpecificFailure: true)
        XCTAssertEqual(store.snapshot().lastDelivery?.focusLookup, lookup)
        let encoded = try JSONEncoder().encode(store.snapshot())
        XCTAssertEqual(try JSONDecoder().decode(InputDeliveryDiagnostics.Snapshot.self, from: encoded), store.snapshot())
        store.recordDelivery(reason: .success)
        XCTAssertNil(store.snapshot().lastDelivery?.focusLookup)
    }

    /// A bounded store contains only the latest external focus and latest fixed result.
    func testNewAttemptReplacesPriorValueSnapshots() {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        store.recordDelivery(reason: .postEventNotReady)
        store.recordDelivery(reason: .clipboardWriteFailed)
        XCTAssertEqual(store.snapshot().lastDelivery?.reason, .clipboardWriteFailed)
        for bundle in ["com.test.first", "com.test.second"] {
            store.recordExternalFocus(
                bundleIdentifier: bundle, proof: .system, role: .unknown,
                isEditable: nil, isSecure: nil
            )
        }
        XCTAssertEqual(store.snapshot().lastExternalFocus?.bundleIdentifier, "com.test.second")
    }

    /// Shortcut preflight prevents even preparing the fake event route when posting is denied.
    func testDeniedPostAccessNeverInvokesShortcutDispatch() {
        var dispatchCalls = 0
        XCTAssertFalse(NativeTextDeliveryTarget.dispatchShortcutIfReady(
            canPostEvents: { false },
            dispatch: {
                dispatchCalls += 1
                return true
            }
        ))
        XCTAssertEqual(dispatchCalls, 0)
    }

    /// Refusing keyboard events allows exactly one native menu attempt with no actual pasteboard.
    func testDeniedPostAccessCanUseOneNativeMenuFallback() {
        let clipboard = MemoryDiagnosticClipboard()
        let target = DiagnosticDeliveryTarget()
        target.canPostEvents = false
        target.menuAttempt = .dispatched
        target.menuInserts = true
        let result = ClipboardDeliveryTransaction(clipboard: clipboard, wait: { _ in })
            .deliver("fixture", to: target, restoreOriginal: false)
        XCTAssertEqual(result, .inserted)
        XCTAssertEqual(target.eventDispatchCalls, 0)
        XCTAssertEqual(target.menuCalls, 1)
    }

    /// A denied shortcut and unavailable menu leave the fixture for manual recovery, without claiming dispatch.
    func testDeniedPostAccessAndUnavailableMenuRemainClipboardOnly() {
        let clipboard = MemoryDiagnosticClipboard()
        let target = DiagnosticDeliveryTarget()
        target.canPostEvents = false
        let result = ClipboardDeliveryTransaction(clipboard: clipboard, wait: { _ in })
            .deliver("fixture", to: target, restoreOriginal: false)
        XCTAssertEqual(result, .clipboardOnly)
        XCTAssertEqual(clipboard.text, "fixture")
        XCTAssertEqual(target.eventDispatchCalls, 0)
        XCTAssertEqual(target.menuCalls, 1)
        XCTAssertEqual(NativeTextDeliveryTarget.diagnosticReason(for: result, failureReason: .postEventNotReady), .postEventNotReady)
    }

    /// Partial or ambiguous sends retain their diagnosis after recovery copies the full result.
    func testRecoveryCopyCannotHidePartialOrUncertainDispatch() {
        for reason in [InputDeliveryDiagnostics.DeliveryReason.partiallyDispatched, .uncertainDispatch] {
            XCTAssertEqual(NativeTextDeliveryTarget.diagnosticReason(for: .clipboardOnly, failureReason: reason), reason)
        }
        XCTAssertEqual(NativeTextDeliveryTarget.diagnosticReason(for: .inputPartiallyDispatched, failureReason: nil), .partiallyDispatched)
        XCTAssertEqual(NativeTextDeliveryTarget.diagnosticReason(for: .inputAttempted, failureReason: nil), .uncertainDispatch)
        XCTAssertEqual(NativeTextDeliveryTarget.diagnosticReason(for: .clipboardWriteFailed, failureReason: .partiallyDispatched), .clipboardWriteFailed)
    }
}

/// Exercises the production transaction using only in-memory fixture data.
private final class MemoryDiagnosticClipboard: TextDeliveryClipboard {
    var text: String?
    private(set) var changeCount = 0

    func capture() -> ClipboardSnapshot { .init(items: [], changeCount: changeCount) }

    func write(
        _ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot?, ifUnchangedSince generation: Int
    ) -> TextDeliveryClipboardReceipt? {
        guard generation == changeCount else { return nil }
        if let snapshot, snapshot.changeCount != changeCount { return nil }
        changeCount += 1
        self.text = text
        return .init(changeCount: changeCount, identifier: "fixture-\(changeCount)")
    }

    func owns(_ text: String, receipt: TextDeliveryClipboardReceipt) -> Bool {
        self.text == text && changeCount == receipt.changeCount && receipt.identifier == "fixture-\(changeCount)"
    }

    func restore(_ snapshot: ClipboardSnapshot, changeCount: Int) {
        guard self.changeCount == changeCount else { return }
        text = nil
        self.changeCount += 1
    }
}

/// Uses injected readiness and fixed outcomes, never CGEvents or Accessibility.
private final class DiagnosticDeliveryTarget: TextDeliveryTarget {
    var canPostEvents = true
    var menuAttempt: TextDeliveryAttempt = .unavailable
    var menuInserts = false
    var eventDispatchCalls = 0
    var menuCalls = 0
    private var inserted = false

    func isCurrent() -> Bool { true }
    func observation() -> TextDeliveryObservation { inserted ? .inserted : .unchanged }

    func pasteUsingShortcut(shouldDispatch: () -> Bool) -> Bool {
        NativeTextDeliveryTarget.dispatchShortcutIfReady(canPostEvents: { canPostEvents }) {
            guard shouldDispatch() else { return false }
            eventDispatchCalls += 1
            return true
        }
    }

    func pasteUsingMenu(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        menuCalls += 1
        guard shouldDispatch() else { return .unavailable }
        inserted = menuInserts
        return menuAttempt
    }
}
