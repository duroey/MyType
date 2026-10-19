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
                return self.axRange(value, requested: range)
            },
            boundedValue: { fallbackReads += 1; return value }, expired: { false }
        )
        XCTAssertEqual(result?.before, "prefix ")
        XCTAssertEqual(result?.selected, "SELECT")
        XCTAssertEqual(result?.after, " suffix")
        XCTAssertEqual(fallbackReads, 1)
    }

    /// Keeps the nearest 5,000 characters on each side without reading the whole field.
    func testDefaultWindowsKeepNearestFiveThousandCharacters() {
        let before = String(repeating: "前", count: 5_000)
        let after = String(repeating: "后", count: 5_000)
        let prefix = "discarded-before|" + before
        let value = prefix + "选中" + after + "|discarded-after"
        var fallbackReads = 0
        let result = ContextTextRevision.sample(
            selection: CFRange(location: prefix.utf16.count, length: 2), configuration: .init(),
            characterCount: value.utf16.count,
            stringForRange: { self.axRange(value, requested: $0) },
            boundedValue: { fallbackReads += 1; return value }, expired: { false }
        )
        XCTAssertEqual(result?.before, before)
        XCTAssertEqual(result?.selected, "选中")
        XCTAssertEqual(result?.after, after)
        XCTAssertEqual(result?.wasTruncated, true)
        XCTAssertEqual(fallbackReads, 0)
    }

    /// Counts complete emoji, ZWJ sequences, and combining sequences as characters.
    func testRangeWindowsPreserveExtendedGraphemeClusters() {
        for character in ["😀", "👨‍👩‍👧‍👦", "e\u{301}"] {
            let repeated = String(repeating: character, count: 5_001)
            let prefix = "discard-before|" + repeated
            let value = prefix + "选" + repeated + "|discard-after"
            let expected = String(repeating: character, count: 5_000)
            var fallbackReads = 0
            var sideReadLengths: [Int] = []
            let selection = CFRange(location: prefix.utf16.count, length: 1)
            let result = ContextTextRevision.sample(
                selection: selection, configuration: .init(), characterCount: value.utf16.count,
                stringForRange: { range in
                    if range.location != selection.location || range.length != selection.length {
                        sideReadLengths.append(range.length)
                    }
                    return self.axRange(value, requested: range)
                },
                boundedValue: { fallbackReads += 1; return nil }, expired: { false }
            )
            XCTAssertEqual(result?.before, expected, "Before window split \(character)")
            XCTAssertEqual(result?.after, expected, "After window split \(character)")
            XCTAssertEqual(result?.before.count, 5_000)
            XCTAssertEqual(result?.after.count, 5_000)
            XCTAssertEqual(result?.selected, "选")
            XCTAssertEqual(fallbackReads, 0)
            XCTAssertTrue(sideReadLengths.allSatisfy { $0 <= 100_000 })
        }
    }

    /// Rejects a formerly plausible partial ZWJ read by requiring the full source boundary.
    func testWindowDoesNotCountBrokenZWJFragmentsAsCompleteCharacters() {
        let side = "👨‍👩‍👧‍👦" + String(repeating: "😀", count: 4_996) + "ABC"
        XCTAssertEqual(side.count, 5_000)
        XCTAssertEqual(side.utf16.count, 10_006)
        let value = side + "选" + side
        var fallbackReads = 0
        let result = ContextTextRevision.sample(
            selection: CFRange(location: side.utf16.count, length: 1), configuration: .init(),
            characterCount: value.utf16.count,
            stringForRange: { self.axRange(value, requested: $0) },
            boundedValue: { fallbackReads += 1; return nil }, expired: { false }
        )
        XCTAssertEqual(result?.before, side)
        XCTAssertEqual(result?.after, side)
        XCTAssertEqual(result?.before.count, 5_000)
        XCTAssertEqual(result?.after.count, 5_000)
        XCTAssertFalse(result?.before.contains("\u{FFFD}") ?? true)
        XCTAssertFalse(result?.after.contains("\u{FFFD}") ?? true)
        XCTAssertEqual(result?.wasTruncated, false)
        XCTAssertEqual(fallbackReads, 0)
    }

    /// Uses proven line-feed boundaries when both field edges exceed the range-read ceiling.
    func testLargeSourcesUseLineBoundariesWithoutReadingTheWholeValue() {
        let before = String(repeating: "👨‍👩‍👧‍👦", count: 5_000)
        let after = String(repeating: "e\u{301}", count: 5_000)
        let prefix = String(repeating: "旧", count: 100_001) + "\n" + before
        let suffix = after + "\n" + String(repeating: "远", count: 100_001)
        let value = prefix + "选" + suffix
        var fallbackReads = 0
        var requestedLengths: [Int] = []
        let result = ContextTextRevision.sample(
            selection: CFRange(location: prefix.utf16.count, length: 1), configuration: .init(),
            characterCount: value.utf16.count,
            stringForRange: { range in
                requestedLengths.append(range.length)
                return self.axRange(value, requested: range)
            },
            boundedValue: { fallbackReads += 1; return nil }, expired: { false }
        )
        XCTAssertEqual(result?.before, before)
        XCTAssertEqual(result?.selected, "选")
        XCTAssertEqual(result?.after, after)
        XCTAssertEqual(result?.wasTruncated, true)
        XCTAssertTrue(requestedLengths.allSatisfy { $0 <= 100_000 })
        XCTAssertEqual(fallbackReads, 0)
    }

    /// Refuses capped source fragments without a field edge or a hard line boundary.
    func testLargeSourcesWithoutLineBoundariesFailClosed() {
        let longSide = String(repeating: "字", count: 100_001)
        for beforeSelection in [true, false] {
            let value = beforeSelection ? longSide + "选" : "选" + longSide
            var fallbackReads = 0
            let result = ContextTextRevision.sample(
                selection: CFRange(location: beforeSelection ? longSide.utf16.count : 0, length: 1),
                configuration: .init(), characterCount: value.utf16.count,
                stringForRange: { self.axRange(value, requested: $0) },
                boundedValue: { fallbackReads += 1; return nil }, expired: { false }
            )
            XCTAssertNil(result)
            XCTAssertEqual(fallbackReads, 0)
        }
    }

    /// Preserves selections beyond former context and explicit-selection limits.
    func testSelectionHasNoIndependentCharacterOrFallbackLengthCap() {
        for length in [401, 20_001, 100_001] {
            let selected = String(repeating: "字", count: length)
            let value = "前" + selected + "后"
            var fallbackReads = 0
            let result = ContextTextRevision.sample(
                selection: CFRange(location: 1, length: length), configuration: .init(),
                characterCount: value.utf16.count,
                stringForRange: { self.axRange(value, requested: $0) },
                boundedValue: { fallbackReads += 1; return nil }, expired: { false }
            )
            XCTAssertEqual(result?.before, "前")
            XCTAssertEqual(result?.selected, selected)
            XCTAssertEqual(result?.after, "后")
            XCTAssertEqual(result?.selectionLength, length)
            XCTAssertEqual(result?.wasTruncated, false)
            XCTAssertEqual(fallbackReads, 0)
        }
    }

    /// Uses a checked whole value when a control omits its total character count.
    func testUnknownLengthValueFallbackWorksAtEndAndWithFollowingText() {
        for followingText in ["", "后续文字"] {
            let before = "项目名称是 MyType。"
            let selected = "待替换"
            let value = before + selected + followingText
            var fallbackReads = 0
            let result = ContextTextRevision.sample(
                selection: CFRange(location: before.utf16.count, length: selected.utf16.count),
                configuration: .init(), characterCount: nil, stringForRange: { _ in nil },
                boundedValue: { fallbackReads += 1; return value }, expired: { false }
            )
            XCTAssertEqual(result?.before, before)
            XCTAssertEqual(result?.selected, selected)
            XCTAssertEqual(result?.after, followingText)
            XCTAssertEqual(fallbackReads, 1)
        }
    }

    /// Accepts a successful short or empty suffix without inventing missing text.
    func testUnknownLengthAcceptsSuccessfulShortSuffixWithoutValueFallback() {
        for followingText in ["", "尾巴"] {
            let before = "项目是 "
            let selected = "MyType"
            let value = before + selected + followingText
            let result = ContextTextRevision.sample(
                selection: CFRange(location: before.utf16.count, length: selected.utf16.count),
                configuration: .init(), characterCount: nil,
                stringForRange: { self.availableRange(value, requested: $0) },
                boundedValue: { nil }, expired: { false }
            )
            XCTAssertEqual(result?.before, before)
            XCTAssertEqual(result?.selected, selected)
            XCTAssertEqual(result?.after, followingText)
        }
    }

    /// Treats a failed suffix request differently from a successfully empty suffix.
    func testUnknownLengthDoesNotTreatUnavailableSuffixAsEmpty() {
        let value = "项目是 MyType"
        let result = ContextTextRevision.sample(
            selection: CFRange(location: value.utf16.count, length: 0), configuration: .init(),
            characterCount: nil,
            stringForRange: { self.axRange(value, requested: $0) },
            boundedValue: { nil }, expired: { false }
        )
        XCTAssertNil(result)
    }

    /// Refuses an oversized whole-value fallback before issuing the value read.
    func testKnownExcessiveValueLengthNeverReadsEntireValue() {
        var fallbackReads = 0
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 2, length: 0), configuration: .init(), characterCount: 100_001,
            stringForRange: { _ in nil }, boundedValue: { fallbackReads += 1; return "private value" },
            expired: { false }
        )
        XCTAssertNil(result)
        XCTAssertEqual(fallbackReads, 0)
    }

    /// Checks an unknown value's returned size before using any of its contents.
    func testUnknownLengthRejectsOversizedWholeValueFallback() {
        var fallbackReads = 0
        let value = String(repeating: "字", count: 100_001)
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 2, length: 0), configuration: .init(), characterCount: nil,
            stringForRange: { _ in nil }, boundedValue: { fallbackReads += 1; return value },
            expired: { false }
        )
        XCTAssertNil(result)
        XCTAssertEqual(fallbackReads, 1)
    }

    /// Rejects a selection outside an unknown-length fallback's actual contents.
    func testUnknownLengthValueFallbackValidatesSelectionBounds() {
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 6, length: 1), configuration: .init(), characterCount: nil,
            stringForRange: { _ in nil }, boundedValue: { "short" }, expired: { false }
        )
        XCTAssertNil(result)
    }

    /// Keeps overflow and invalid-range guards even though long selections are supported.
    func testInvalidOrOverflowingSelectionNeverReadsText() {
        for range in [
            CFRange(location: -1, length: 0), CFRange(location: 0, length: -1),
            CFRange(location: Int.max, length: 1),
        ] {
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

    /// Requires complete selected text rather than silently keeping a short response.
    func testIncompleteSelectedRangeDoesNotProducePartialContext() {
        let selected = String(repeating: "字", count: 20_001)
        let value = "前" + selected + "后"
        let selection = CFRange(location: 1, length: selected.utf16.count)
        let result = ContextTextRevision.sample(
            selection: selection, configuration: .init(), characterCount: value.utf16.count,
            stringForRange: { range in
                let cutOffset = selection.location + selection.length / 2
                if range.location <= cutOffset, range.location + range.length > cutOffset {
                    return self.axRange(
                        value, requested: CFRange(location: range.location, length: cutOffset - range.location)
                    )
                }
                return self.axRange(value, requested: range)
            },
            boundedValue: { nil }, expired: { false }
        )
        XCTAssertNil(result)
    }

    /// Refuses selected half-surrogates even when the AX bridge repairs them to a replacement character.
    func testHalfSurrogateSelectionsAreRejected() {
        let value = "A😀B"
        for selection in [CFRange(location: 2, length: 1), CFRange(location: 1, length: 1)] {
            XCTAssertEqual(axRange(value, requested: selection), "\u{FFFD}")
            for count: Int? in [value.utf16.count, nil] {
                let result = ContextTextRevision.sample(
                    selection: selection, configuration: .init(), characterCount: count,
                    stringForRange: { self.axRange(value, requested: $0) },
                    boundedValue: { nil }, expired: { false }
                )
                XCTAssertNil(result)
            }
        }
    }

    /// Refuses a collapsed cursor between the two code units of a surrogate pair.
    func testCollapsedCursorInsideSurrogatePairIsRejected() {
        let value = "A😀B"
        for count: Int? in [value.utf16.count, nil] {
            let result = ContextTextRevision.sample(
                selection: CFRange(location: 2, length: 0), configuration: .init(), characterCount: count,
                stringForRange: { self.axRange(value, requested: $0) },
                boundedValue: { nil }, expired: { false }
            )
            XCTAssertNil(result)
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

    /// Detects a same-length edit deep inside a selection exceeding 20,000 characters.
    func testLongSelectedTextIsFullyIncludedInRevisionComparison() {
        let left = String(repeating: "甲", count: 10_001)
        let right = String(repeating: "乙", count: 10_001)
        let selected = left + "原" + right
        let changed = left + "改" + right
        let selection = CFRange(location: 1, length: selected.utf16.count)
        let original = revision("前" + selected + "后", selection: selection)
        let updated = revision("前" + changed + "后", selection: selection)
        XCTAssertNotNil(original)
        XCTAssertNotNil(updated)
        XCTAssertEqual(original?.selected, selected)
        XCTAssertEqual(updated?.selected, changed)
        XCTAssertNotEqual(original, updated)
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

    /// Discards already read text if the shared deadline expires during collection.
    func testDeadlineExpirationDuringSamplingReturnsNoPartialContext() {
        let value = "前选中后"
        var expired = false
        let result = ContextTextRevision.sample(
            selection: CFRange(location: 1, length: 2), configuration: .init(), characterCount: value.utf16.count,
            stringForRange: { range in
                expired = true
                return self.axRange(value, requested: range)
            },
            boundedValue: { value }, expired: { expired }
        )
        XCTAssertNil(result)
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
        XCTAssertEqual(configuration.beforeCharacterLimit, 5_000)
        XCTAssertEqual(configuration.afterCharacterLimit, 5_000)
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
            stringForRange: { self.axRange(value, requested: $0) }, boundedValue: { value }, expired: { false }
        )
    }

    /// Simulates a range API that successfully returns the available suffix at EOF.
    ///
    /// Args:
    ///   value: Synthetic input contents.
    ///   requested: Requested UTF-16 range, possibly extending beyond the end.
    /// Returns:
    ///   The available text, including an empty successful result exactly at EOF.
    private func availableRange(_ value: String, requested: CFRange) -> String? {
        guard ContextUTF16Window.valid(requested), requested.location <= value.utf16.count else { return nil }
        return axRange(
            value,
            requested: CFRange(location: requested.location, length: min(requested.length, value.utf16.count - requested.location))
        )
    }

    /// Simulates AX returning the requested UTF-16 range through a repairing String bridge.
    ///
    /// Args:
    ///   value: Synthetic input contents before the native range read.
    ///   requested: Exact UTF-16 range, which may split a surrogate pair.
    /// Returns:
    ///   A string preserving the requested code-unit length, with damaged surrogates repaired.
    private func axRange(_ value: String, requested: CFRange) -> String? {
        guard ContextUTF16Window.valid(requested) else { return nil }
        let units = Array(value.utf16)
        guard requested.location <= units.count, requested.length <= units.count - requested.location else { return nil }
        return String(decoding: units[requested.location..<(requested.location + requested.length)], as: UTF16.self)
    }
}
