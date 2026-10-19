import Foundation
import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class ContextCaptureBindingTests: XCTestCase {
    func testLegacySnapshotDecodesWithoutSelectionAndReason() throws {
        let data = Data(#"{"bundleIdentifier":"com.example.Editor","appName":"Editor","appCategory":"document","controlCategory":"multiLine","contextBeforeCursor":"before","contextAfterCursor":"after","availability":"full","wasTruncated":false}"#.utf8)
        let snapshot = try JSONDecoder().decode(IntelliSenseContextSnapshot.self, from: data)
        XCTAssertEqual(snapshot.selectedText, "")
        XCTAssertNil(snapshot.captureReason)
        XCTAssertEqual(try JSONDecoder().decode(IntelliSenseContextSnapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }

    func testDevelopmentChatNeedsExplicitInputMetadata() {
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXTextArea", subrole: "", identifier: "chat-input", appCategory: .development
        ), .multiLine)
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXTextArea", subrole: "", placeholder: "输入消息", appCategory: .development
        ), .multiLine)
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXTextArea", subrole: "", identifier: "editor", appCategory: .development
        ), .code)
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXTextArea", subrole: "", description: "Source code editor", identifier: "chat-input", appCategory: .development
        ), .code)
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXWebArea", subrole: "", identifier: "chat-input", appCategory: .development
        ), .code)
    }

    func testTerminalSecureAndUnknownControlsDoNotAllowContext() {
        XCTAssertFalse(IntelliSenseContextCapturer.allowsTextRead(appCategory: .terminal, controlCategory: .multiLine))
        XCTAssertFalse(IntelliSenseContextCapturer.allowsTextRead(appCategory: .development, controlCategory: .code))
        XCTAssertFalse(IntelliSenseContextCapturer.allowsTextRead(appCategory: .browser, controlCategory: .unknown))
        XCTAssertTrue(IntelliSenseContextCapturer.isProtectedControl(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertEqual(IntelliSenseContextCapturer.classifyControl(
            role: "AXTextField", subrole: "AXSecureTextField", placeholder: "chat input", appCategory: .development
        ), .unknown)
    }

    func testSingleFailedSideUsesSizeCheckedFallback() {
        let value = "prefix SELECT suffix"
        var fallbackReads = 0
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 7, length: 6), configuration: .init(), characterCount: value.utf16.count,
            stringForRange: { range in
                guard range.location < 12 else { return nil }
                return ContextUTF16Window.slice(value, range: range)
            },
            boundedValue: { fallbackReads += 1; return value }, expired: { false }
        )
        XCTAssertEqual(result?.before, "prefix ")
        XCTAssertEqual(result?.selected, "SELECT")
        XCTAssertEqual(result?.after, " suffix")
        XCTAssertEqual(fallbackReads, 1)
    }

    func testUnknownOrExcessiveValueLengthNeverReadsEntireValue() {
        for count: Int? in [nil, 100_001] {
            var fallbackReads = 0
            let result = ContextTextRevision.sample(
                selection: CFRange(location: 2, length: 0), configuration: .init(), characterCount: count,
                stringForRange: { _ in nil }, boundedValue: { fallbackReads += 1; return "private value" },
                expired: { false }
            )
            XCTAssertNil(result)
            XCTAssertEqual(fallbackReads, 0)
        }
    }

    func testOversizedOrOverflowingSelectionNeverReadsText() {
        for range in [CFRange(location: 0, length: 401), CFRange(location: Int.max, length: 1)] {
            var reads = 0
            let result = ContextTextRevision.sample(
                selection: range, configuration: .init(), characterCount: nil,
                stringForRange: { _ in reads += 1; return "" }, boundedValue: { reads += 1; return "" },
                expired: { false }
            )
            XCTAssertNil(result)
            XCTAssertEqual(reads, 0)
        }
    }

    func testUnicodeWindowCutsInwardWithoutBrokenSurrogate() {
        XCTAssertEqual(ContextUTF16Window.slice("A😀B", range: CFRange(location: 2, length: 2)), "B")
        XCTAssertEqual(ContextUTF16Window.slice("A😀B", range: CFRange(location: 0, length: 2)), "A")
        XCTAssertEqual(ContextUTF16Window.slice("A😀B", range: CFRange(location: 1, length: 2)), "😀")
        XCTAssertEqual(ContextUTF16Window.slice("A😀B", range: CFRange(location: 1, length: 1)), "")
        XCTAssertNil(ContextUTF16Window.slice("A😀B", range: CFRange(location: Int.max, length: 1)))
    }

    func testSelectionAndSameLengthTextChangesInvalidateRevision() {
        let original = revision("prefix SELECT suffix", selection: CFRange(location: 7, length: 6))
        XCTAssertNotNil(original)
        XCTAssertNotEqual(original, revision("prefix REVISE suffix", selection: CFRange(location: 7, length: 6)))
        XCTAssertNotEqual(original, revision("prefix SELECT suffix", selection: CFRange(location: 8, length: 5)))
    }

    func testDocumentMetadataDisappearanceCannotBeHiddenByWindowFallback() {
        let original = ContextInputIdentity(
            window: nil, controlIdentifier: "composer", controlDocument: "conversation-A",
            windowDocument: "conversation-A", windowTitle: "Chat"
        )
        let changed = ContextInputIdentity(
            window: nil, controlIdentifier: "composer", controlDocument: nil,
            windowDocument: "conversation-A", windowTitle: "Chat"
        )
        XCTAssertEqual(original.document, changed.document)
        XCTAssertFalse(original.matches(changed))
    }

    func testExpiredSamplingReturnsNoPartialContext() {
        var reads = 0
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 2, length: 0), configuration: .init(), characterCount: 4,
            stringForRange: { _ in reads += 1; return "value" }, boundedValue: { reads += 1; return "value" },
            expired: { true }
        )
        XCTAssertNil(result)
        XCTAssertEqual(reads, 0)
    }

    func testTimedOutWorkersRetainCapacityUntilTheyActuallyReturn() async {
        let started = expectation(description: "both admitted workers started")
        started.expectedFulfillmentCount = 2
        let finished = expectation(description: "both workers exited")
        finished.expectedFulfillmentCount = 2
        let gate = DispatchSemaphore(value: 0)
        let configuration = ContextCaptureConfiguration()
        let workers = (0..<2).map { _ in
            Task {
                await ContextCaptureExecutor.run(configuration: configuration, timeout: .milliseconds(40)) { _ in
                    started.fulfill()
                    _ = gate.wait(timeout: .now() + 1)
                    finished.fulfill()
                    return true
                }
            }
        }
        await fulfillment(of: [started], timeout: 1)
        for worker in workers {
            if case .timedOut = await worker.value {} else { XCTFail("Blocking worker must time out for its caller") }
        }
        let third = await ContextCaptureExecutor.run(configuration: configuration) { _ in true }
        if case .busy = third {} else { XCTFail("A caller timeout must not admit unbounded replacement workers") }
        gate.signal()
        gate.signal()
        await fulfillment(of: [finished], timeout: 1)
    }

    func testConfigurationRejectsUnboundedConcurrencyAndInvalidTimeouts() throws {
        var configuration = try ContextCaptureConfiguration.bundled()
        XCTAssertEqual(configuration.totalTimeoutSeconds, 0.3)
        configuration.maximumConcurrentReads = 3
        XCTAssertThrowsError(try configuration.validate())
        configuration = .init()
        configuration.accessibilityTimeoutSeconds = .infinity
        XCTAssertThrowsError(try configuration.validate())
    }

    /// Builds a deterministic revision using the production sampler without accessing AX.
    ///
    /// Args:
    ///   value: Synthetic input contents.
    ///   selection: Selection to sample.
    /// Returns:
    ///   The same bounded representation used for pre-delivery validation.
    private func revision(_ value: String, selection: CFRange) -> ContextTextRevision? {
        ContextTextRevision.sample(
            selection: selection, configuration: .init(), characterCount: value.utf16.count,
            stringForRange: { ContextUTF16Window.slice(value, range: $0) }, boundedValue: { value }, expired: { false }
        )
    }
}
