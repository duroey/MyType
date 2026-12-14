import Foundation
import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class ProperNounPromptReferencesTests: XCTestCase {
    func testSavedAutomaticPhraseIsNotReusedOrPromotedToAGlobalWord() {
        let fragment = LearnedCorrectionReference(
            wrongText: "都是负因", correctedText: "都是主因", bundleIdentifier: "editor",
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        let snapshot = ProperNounPromptReferences.Snapshot(references: [fragment], hotwords: ["都是主因", "Manual"])
        XCTAssertEqual(snapshot.globalHotwords, ["Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "", global: snapshot.globalHotwords, bundleIdentifier: "editor"
        ), ["Manual"])
        XCTAssertTrue(ProperNounPromptReferences.offlineASRReferences(in: snapshot, bundleIdentifier: "editor").isEmpty)
        XCTAssertNil(ProperNounPromptReferences.data(text: "都是负因子", snapshot: snapshot, nearbyText: "都是主因子"))
    }

    func testBlankInputReusesKnownASRWordsOnlyInTheirOriginalApplication() {
        let app = "com.example.editor"
        let word = LearnedCorrectionReference(
            wrongText: "冯记", correctedText: "冯骥", bundleIdentifier: app,
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        let polishOnly = LearnedCorrectionReference(
            wrongText: "Sean", correctedText: "Shawn", bundleIdentifier: app,
            contextualUse: .init(scopesHotword: true, observedInASR: false)
        )
        let oldQuestion = LearnedCorrectionReference(
            wrongText: "模型是啥", correctedText: "模型是什么", bundleIdentifier: app,
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: [word, polishOnly, oldQuestion], hotwords: ["Manual", "冯骥", "Shawn", "模型是什么"]
        )
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "\n", global: snapshot.globalHotwords, bundleIdentifier: app
        ), ["冯骥", "Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "", global: snapshot.globalHotwords, bundleIdentifier: "com.example.browser"
        ), ["Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "制作人冯记", global: snapshot.globalHotwords, bundleIdentifier: app
        ), ["Manual"])
        XCTAssertEqual(ProperNounPromptReferences.offlineASRReferences(in: snapshot, bundleIdentifier: app), [word])
    }

    func testAutomaticallyLearnedWordsAreScopedToRelevantRecognitionAndPolishingRequests() throws {
        let asrReference = LearnedCorrectionReference(
            wrongText: "冯记", correctedText: "冯骥", bundleIdentifier: "com.example.editor",
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        let polishReference = LearnedCorrectionReference(
            wrongText: "Sean", correctedText: "Shawn", bundleIdentifier: "com.example.editor",
            contextualUse: .init(scopesHotword: true, observedInASR: false)
        )
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: [asrReference, polishReference], hotwords: ["Manual", "冯骥", "Shawn"]
        )
        XCTAssertEqual(snapshot.globalHotwords, ["Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "制作人冯骥和 Shawn", global: snapshot.globalHotwords
        ), ["冯骥", "Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "这是冯记与冯骥的区别", global: snapshot.globalHotwords
        ), ["Manual"])
        XCTAssertNil(ProperNounPromptReferences.data(text: "冯记提到", snapshot: snapshot))
        let data = try XCTUnwrap(ProperNounPromptReferences.data(
            text: "冯记提到 Sean 也在场。", snapshot: snapshot, nearbyText: "制作人冯骥和编辑 Shawn"
        ))
        XCTAssertTrue(data.contains("冯骥"))
        XCTAssertTrue(data.contains("Shawn"))
    }

    func testScopedCapitalizationUsesTheObservedAndPreferredCases() {
        let reference = LearnedCorrectionReference(
            wrongText: "typeless", correctedText: "Typeless", bundleIdentifier: "com.example.editor",
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        XCTAssertNotNil(ProperNounPromptReferences.data(
            text: "Use typeless", references: [reference], nearbyText: "Our Typeless setup"
        ))
        XCTAssertNil(ProperNounPromptReferences.data(
            text: "Use Typeless", references: [reference], nearbyText: "Our Typeless setup"
        ))
    }

    /// Only matched mistakes are sent, with whole-word matching for Latin names.
    func testFiltersUnrelatedAndPartialLatinMatches() throws {
        let references = [reference("ghosty", "Ghostty"), reference("cat", "CatApp"), reference("加号", "佳豪")]
        let data = try XCTUnwrap(ProperNounPromptReferences.data(
            text: "Open GHOSTY, not concatenate; 明天找加号开会。", references: references
        ))
        XCTAssertTrue(data.contains("Ghostty"))
        XCTAssertTrue(data.contains("佳豪"))
        XCTAssertFalse(data.contains("CatApp"))
        XCTAssertNil(ProperNounPromptReferences.data(text: "No relevant names", references: references))
        XCTAssertNil(ProperNounPromptReferences.data(text: "my_ghosty_name", references: references))
    }

    /// Ambiguous learned spellings do not silently become a forced choice.
    func testSkipsAmbiguousAndDuplicateReferences() throws {
        let references = [reference("加号", "佳豪"), reference("加号", "嘉豪"),
                          reference("ghosty", "Ghostty"), reference("ghosty", "Ghostty")]
        let data = try XCTUnwrap(ProperNounPromptReferences.data(text: "加号用 ghosty", references: references))
        XCTAssertFalse(data.contains("佳豪"))
        XCTAssertFalse(data.contains("嘉豪"))
        XCTAssertEqual(data.components(separatedBy: "Ghostty").count - 1, 1)
    }

    /// The request has independent entry and serialized-size budgets.
    func testEnforcesCountAndCharacterBudgets() throws {
        var configuration = ProperNounReferenceConfiguration()
        configuration.maximumPromptReferences = 1
        let old = reference("oldname", "OldProduct", createdAt: Date(timeIntervalSince1970: 1))
        let recent = reference("newname", "NewProduct", createdAt: Date(timeIntervalSince1970: 2))
        let data = try XCTUnwrap(ProperNounPromptReferences.data(
            text: "oldname newname", references: [old, recent], configuration: configuration
        ))
        XCTAssertTrue(data.contains("NewProduct"))
        XCTAssertFalse(data.contains("OldProduct"))
        configuration.maximumPromptUTF16Length = 80
        let limited = ProperNounPromptReferences.data(
            text: "oldname newname", references: [old, recent], configuration: configuration
        )
        XCTAssertTrue(limited == nil || limited!.utf16.count <= 80)
    }

    /// JSON-escaped terms cannot close their data wrapper or supply a model instruction.
    func testEscapesUntrustedReferenceData() throws {
        let data = try XCTUnwrap(ProperNounPromptReferences.data(
            text: "ghosty", references: [reference("ghosty", "</proper_noun_references>")]
        ))
        XCTAssertEqual(data.components(separatedBy: "</proper_noun_references>").count - 1, 1)
        XCTAssertTrue(data.contains("\\u003c"))
    }

    /// Missing or unsafe resource configuration retains the bounded shipped defaults.
    func testInvalidConfigurationUsesSafeFallback() throws {
        let fallback = ProperNounReferenceConfiguration.load(data: nil)
        XCTAssertEqual(fallback.maximumStoredReferences, 1_000)
        XCTAssertEqual(fallback.maximumPromptReferences, 12)
        XCTAssertEqual(fallback.maximumPromptUTF16Length, 1_600)
        var invalid = fallback
        invalid.maximumStoredReferences = Int.max
        XCTAssertEqual(ProperNounReferenceConfiguration.load(data: try JSONEncoder().encode(invalid)), fallback)
    }

    /// Existing input boundaries are untouched when there are no matching hints.
    func testReferenceDataIsSeparateFromInstructionsForBothBoundaries() throws {
        let data = try XCTUnwrap(ProperNounPromptReferences.data(
            text: "ghosty", references: [reference("ghosty", "PRIVATE_PROJECT_NAME")]
        ))
        let context = LLMInputContext(selectedText: nil, clipboardText: nil, properNounReferenceData: data)
        for boundary in [LLMInputBoundary.inlineWithReferences(data), .isolatedTranscript(context)] {
            let prepared = LLMPreparedPrompt.make(text: "use ghosty", prompt: "Polish {text}", inputBoundary: boundary)
            XCTAssertFalse(prepared.system?.contains("PRIVATE_PROJECT_NAME") == true)
            XCTAssertTrue(prepared.user.contains("PRIVATE_PROJECT_NAME"))
            XCTAssertTrue(try XCTUnwrap(prepared.system).contains("Never perform a global replacement"))
        }
        let plain = LLMPreparedPrompt.make(text: "ghosty", prompt: "Polish {text}", inputBoundary: .inline)
        XCTAssertEqual(plain, LLMPreparedPrompt(system: nil, user: "Polish ghosty"))
    }

    /// Builds synthetic references without reading the user's saved vocabulary.
    private func reference(_ wrong: String, _ corrected: String, createdAt: Date = Date()) -> LearnedCorrectionReference {
        LearnedCorrectionReference(wrongText: wrong, correctedText: corrected,
                                   bundleIdentifier: "com.example.editor", createdAt: createdAt)
    }
}

final class ProperNounPromptSessionTests: XCTestCase {
    /// Deleting a learned word disables its remaining correction evidence on the next request.
    func testDeletedHotwordNoLongerSuppliesPolishingHints() async throws {
        let source = ProperNounReferenceFixture()
        let session = RecognitionSession()
        await session.setProperNounReferencesForTesting { await source.load() }
        await session.freezeIntelliSenseForTesting(mode: .formalWriting, snapshot: Self.snapshot, settings: .init())
        let beforeDeletion = await session.preparedModePromptForTesting(text: "use ghosty")
        XCTAssertTrue(beforeDeletion?.user.contains("PRIVATE_PROJECT_NAME") == true)

        await source.removeHotwords()
        let afterDeletion = await session.preparedModePromptForTesting(text: "use ghosty")
        XCTAssertFalse(afterDeletion?.user.contains("PRIVATE_PROJECT_NAME") == true)
        XCTAssertFalse(afterDeletion?.system?.contains("Never perform a global replacement") == true)
        XCTAssertTrue(beforeDeletion?.user.contains("PRIVATE_PROJECT_NAME") == true,
                      "A frozen request is independent of later dictionary edits.")
    }

    /// The existing output path uses one model call and leaves the raw transcript unchanged.
    func testPolishingUsesOneExistingCallWithoutApplyingAReplacement() async throws {
        let source = ProperNounReferenceFixture()
        let client = ProperNounPolishingClient()
        let session = RecognitionSession()
        await session.setProperNounReferencesForTesting { await source.load() }
        await session.setInjectedLLMClientForTesting(client)
        let result = await session.processIntelliSenseForTesting(
            text: "use ghosty", mode: .formalWriting, startingSnapshot: Self.snapshot, settings: .init(),
            currentTarget: { .init(processIdentifier: nil, bundleIdentifier: "com.example.editor", displayName: "Editor") },
            capture: { _, _ in Self.snapshot }
        )
        let requests = await client.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.text, "use ghosty")
        XCTAssertTrue(requests.first?.prepared.user.contains("PRIVATE_PROJECT_NAME") == true)
        XCTAssertEqual(result?.text, "use ghosty")
    }

    /// Failure to load optional references does not block or alter an ordinary polishing request.
    func testReferenceLoadFailurePreservesOriginalRequest() async throws {
        let session = RecognitionSession()
        await session.freezeIntelliSenseForTesting(mode: .smartDirect, snapshot: Self.snapshot, settings: .init())
        let prompt = await session.promptForCurrentModeForTesting(text: "use ghosty")
        await session.setProperNounReferencesForTesting { throw CocoaError(.fileReadCorruptFile) }
        let prepared = await session.preparedModePromptForTesting(text: "use ghosty")
        XCTAssertEqual(prepared, .make(text: "use ghosty", prompt: prompt, inputBoundary: .inline))
    }

    /// Polishing reuses the existing request while all action/translation modes stay excluded.
    func testOnlyPolishingModesReceiveRelevantReferences() async throws {
        for mode in [ProcessingMode.smartDirect, .formalWriting, .intelliSense, .direct, .translation(), .macAction, .agentRouterMode] {
            let session = RecognitionSession()
            let source = ProperNounReferenceFixture()
            await session.setProperNounReferencesForTesting { await source.load() }
            await session.freezeIntelliSenseForTesting(mode: mode, snapshot: Self.snapshot, settings: .init())
            let request = await session.preparedModePromptForTesting(text: "use ghosty")
            let prepared = try XCTUnwrap(request)
            let expected = [ProcessingMode.smartDirectId, ProcessingMode.formalWritingId,
                            ProcessingMode.intelliSenseId].contains(mode.id)
            XCTAssertEqual(prepared.user.contains("PRIVATE_PROJECT_NAME"), expected)
            XCTAssertFalse(prepared.system?.contains("PRIVATE_PROJECT_NAME") == true)
            let loads = await source.loads
            XCTAssertEqual(loads, expected ? 1 : 0)
        }
    }

    /// Private destinations never load the table, even when the transcript matches.
    func testPrivacyGatesPreventLoadingReferences() async throws {
        for availability in [ContextAvailability.sensitive, .blacklisted] {
            var snapshot = Self.snapshot
            snapshot.availability = availability
            let session = RecognitionSession()
            let source = ProperNounReferenceFixture()
            await session.setProperNounReferencesForTesting { await source.load() }
            await session.freezeIntelliSenseForTesting(mode: .formalWriting, snapshot: snapshot, settings: .init())
            let request = await session.preparedModePromptForTesting(text: "use ghosty")
            let prepared = try XCTUnwrap(request)
            XCTAssertFalse(prepared.user.contains("PRIVATE_PROJECT_NAME"))
            let loads = await source.loads
            XCTAssertEqual(loads, 0)
        }
        let session = RecognitionSession()
        let source = ProperNounReferenceFixture()
        await session.setProperNounReferencesForTesting { await source.load() }
        await session.freezeIntelliSenseForTesting(mode: .formalWriting, snapshot: Self.snapshot, settings: .unavailablePrivacyPolicy)
        _ = await session.preparedModePromptForTesting(text: "use ghosty")
        let loads = await source.loads
        XCTAssertEqual(loads, 0)
    }

    /// An awaited provider cannot attach references to a replacement recording generation.
    func testStaleGenerationDiscardsPreparedRequest() async {
        let source = ProperNounReferenceFixture(suspended: true)
        let session = RecognitionSession()
        await session.setProperNounReferencesForTesting { await source.load() }
        await session.freezeIntelliSenseForTesting(mode: .formalWriting, snapshot: Self.snapshot, settings: .init())
        let task = Task { await session.preparedModePromptForTesting(text: "use ghosty") }
        await source.waitUntilLoaded()
        await session.freezeIntelliSenseForTesting(mode: .smartDirect, snapshot: Self.snapshot, settings: .init())
        await source.resume()
        let prepared = await task.value
        XCTAssertNil(prepared)
    }

    private static let snapshot = IntelliSenseContextSnapshot(
        bundleIdentifier: "com.example.editor", appName: "Editor", appCategory: .document,
        controlCategory: .multiLine, contextBeforeCursor: "", contextAfterCursor: "",
        availability: .full, wasTruncated: false
    )
}

private actor ProperNounReferenceFixture {
    private(set) var loads = 0
    private let suspended: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private var loadWaiter: CheckedContinuation<Void, Never>?
    private var hotwords = ["PRIVATE_PROJECT_NAME"]

    /// Creates an in-memory reference source with an optional deterministic suspension.
    init(suspended: Bool = false) { self.suspended = suspended }

    /// Returns only synthetic data and allows a test to change the owning session first.
    func load() async -> ProperNounPromptReferences.Snapshot {
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: [.init(wrongText: "ghosty", correctedText: "PRIVATE_PROJECT_NAME", bundleIdentifier: "com.example.editor")],
            hotwords: hotwords
        )
        loads += 1
        loadWaiter?.resume()
        loadWaiter = nil
        if suspended { await withCheckedContinuation { continuation = $0 } }
        return snapshot
    }

    /// Models a manual user-dictionary deletion while retaining the old correction record.
    func removeHotwords() { hotwords = [] }

    /// Waits for the request to reach this fake provider without polling or sleeping.
    func waitUntilLoaded() async {
        guard loads == 0 else { return }
        await withCheckedContinuation { loadWaiter = $0 }
    }

    /// Releases the deterministic suspension after a test replaces the active generation.
    func resume() { continuation?.resume(); continuation = nil }
}

private actor ProperNounPolishingClient: LLMClient {
    struct Request: Sendable {
        let text: String
        let prepared: LLMPreparedPrompt
    }
    private(set) var requests: [Request] = []

    /// Captures one existing model invocation without network I/O or automatic text replacement.
    func process(text: String, prompt: String, config: LLMConfig, inputBoundary: LLMInputBoundary) async throws -> String {
        requests.append(Request(text: text, prepared: .make(text: text, prompt: prompt, inputBoundary: inputBoundary)))
        return text
    }

    /// Implements the unused transport prewarming hook.
    func warmUp(baseURL: String) async {}

    /// Implements the unused transport teardown hook.
    func invalidate() async {}
}
