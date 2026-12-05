import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class AutomaticInputContextTests: XCTestCase {
    /// Every mode that generates inserted text shares the automatic context policy.
    func testContextIsBuiltIntoTextGenerationWithoutChangingActionOrRawModes() {
        for mode in [ProcessingMode.intelliSense, .smartDirect, .formalWriting, .translation(), customMode()] {
            XCTAssertTrue(mode.usesAutomaticInputContext)
        }
        for mode in [ProcessingMode.direct, .selectionAsk, .macAction, .agentRouterMode] {
            XCTAssertFalse(mode.usesAutomaticInputContext)
        }
    }

    /// Nearby text supplements the existing task without adding a second generation call.
    func testOrdinaryAndCustomPolishingAutomaticallyUseNearbyText() async throws {
        for mode in [ProcessingMode.smartDirect, .formalWriting, customMode()] {
            let client = AutomaticContextClient()
            let captures = AutomaticContextCaptures()
            let session = RecognitionSession()
            await session.setInjectedLLMClientForTesting(client)
            let result = await session.processIntelliSenseForTesting(
                text: "继续讨论 MyType", mode: mode,
                startingSnapshot: .unavailable,
                settings: IntelliSenseSettings(expressionLearningEnabled: true),
                currentTarget: { Self.editorTarget },
                capture: { _, _ in
                    await captures.record()
                    return Self.editorSnapshot
                }
            )
            let prompts = await client.prompts
            let prepared = await client.preparedPrompts
            let captureCount = await captures.count
            XCTAssertEqual(captureCount, 1)
            XCTAssertEqual(prompts.count, 1)
            let prompt = try XCTUnwrap(prompts.first)
            XCTAssertTrue(try XCTUnwrap(prepared.first).user.contains("NEARBY_PROJECT_TERM"))
            if mode.id == ProcessingMode.formalWritingId {
                XCTAssertFalse(prompt.contains("NEARBY_PROJECT_TERM"))
                XCTAssertFalse(prepared.first?.system?.contains("NEARBY_PROJECT_TERM") == true)
            }
            XCTAssertTrue(prompt.hasSuffix(mode.prompt))
            XCTAssertFalse(prompt.contains("# 当前输入场景"))
            XCTAssertEqual(result?.deliveryAllowed, true)
            XCTAssertEqual(result?.shouldTrackLearning, false)
            XCTAssertEqual(result?.contextAvailability, .full)
            XCTAssertNil(result?.trace, "Ordinary modes do not claim Intelli Sense style processing.")
        }
    }

    /// The destination check applies to ordinary polishing as well as Intelli Sense.
    func testOrdinaryPolishingRejectsAChangedInputRevision() async {
        let session = RecognitionSession()
        let client = AutomaticContextClient()
        await session.setInjectedLLMClientForTesting(client)
        let result = await session.processIntelliSenseForTesting(
            text: "继续输入", mode: .smartDirect,
            startingSnapshot: .unavailable, settings: IntelliSenseSettings(),
            contextBindingIsCurrent: { false },
            currentTarget: { Self.editorTarget },
            capture: { _, _ in Self.editorSnapshot }
        )
        let prompts = await client.prompts
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(result?.deliveryAllowed, false)
    }

    /// Raw transcription and existing short-text exemptions never add a context/model request.
    func testRawAndExemptOutputRemainDirect() async {
        for (mode, exemption) in [(ProcessingMode.direct, 0), (customMode(), 100)] {
            let session = RecognitionSession()
            let client = AutomaticContextClient()
            let captures = AutomaticContextCaptures()
            await session.setInjectedLLMClientForTesting(client)
            let result = await session.processIntelliSenseForTesting(
                text: "简单测试", mode: mode,
                startingSnapshot: .unavailable, settings: IntelliSenseSettings(),
                shortTextExemption: exemption,
                currentTarget: { Self.editorTarget },
                capture: { _, _ in
                    await captures.record()
                    return Self.editorSnapshot
                }
            )
            let prompts = await client.prompts
            let captureCount = await captures.count
            XCTAssertTrue(prompts.isEmpty)
            XCTAssertEqual(captureCount, 0)
            XCTAssertEqual(result?.text, "简单测试")
        }
    }

    func testVoicePolishCleansLocalShortResultsAndResidualModelOutput() async {
        for threshold in [50, 0] {
            let client = AutomaticContextClient() // Deliberately returns any transcript unchanged.
            let session = RecognitionSession()
            await session.setInjectedLLMClientForTesting(client)
            let result = await session.processIntelliSenseForTesting(
                text: "今天今天清点后还剩60块、60多块呢。", mode: .formalWriting,
                startingSnapshot: .unavailable, settings: IntelliSenseSettings(), shortTextExemption: threshold,
                currentTarget: { Self.editorTarget }, capture: { _, _ in Self.editorSnapshot }
            )
            let calls = await client.prompts.count
            XCTAssertEqual(calls, threshold == 0 ? 1 : 0)
            XCTAssertEqual(result?.text, "今天清点后还剩60多块呢。")
        }
    }

    /// Changing processing modes keeps context automatic without enabling expression learning.
    func testSwitchingIntoIntelliSenseStillUsesContextButDoesNotStartExpressionLearning() async throws {
        let client = AutomaticContextClient()
        let session = RecognitionSession()
        await session.setInjectedLLMClientForTesting(client)
        let settings = IntelliSenseSettings(expressionLearningEnabled: true)
        let result = await session.processIntelliSenseForTesting(
            text: "继续讨论 MyType", mode: .smartDirect, endingMode: .intelliSense,
            startingSnapshot: .unavailable, settings: settings,
            currentTarget: { Self.editorTarget },
            capture: { _, _ in Self.editorSnapshot }
        )
        let prompts = await client.prompts
        XCTAssertTrue(try XCTUnwrap(prompts.first).contains("NEARBY_PROJECT_TERM"))
        XCTAssertEqual(result?.shouldTrackLearning, false)
        XCTAssertEqual(result?.deliveryAllowed, true)
    }

    func testCollapsedQuestionsAreGroupedOnlyForTheDefaultVoicePolishMode() async throws {
        let topics = [
            "周六参观需要提前预约吗？已经登记的同行人还要重新填表吗？我记得上次我们好像只交了一份表格。",
            "午餐是在南馆领取吗？我已经订了两份素餐，想告诉朋友在什么地方碰面。",
            "结束以后还可以下载讲义吗？我想把老师提到的例题留到下次课再讨论。",
        ]
        let flat = topics.joined()
        let grouped = topics.joined(separator: "\n\n")
        var polish = ProcessingMode.formalWriting
        polish.punctuationMode = .preserve
        var custom = polish
        custom.prompt += "\n一律保留一个自然段。"
        for (mode, firstPass, breaks, expected, requests) in [
            (polish, flat, "[4,6]", grouped, 2),
            (polish, grouped, "[]", grouped, 1),
            (polish, flat, "[4,99]", flat, 2),
            (custom, flat, "[4,6]", flat, 1),
        ] {
            let client = AutomaticContextClient(paragraphBreaks: breaks)
            let session = RecognitionSession()
            await session.setInjectedLLMClientForTesting(client)
            let result = await session.processIntelliSenseForTesting(
                text: firstPass, mode: mode, startingSnapshot: .unavailable,
                settings: IntelliSenseSettings(), currentTarget: { Self.editorTarget },
                capture: { _, _ in Self.editorSnapshot }
            )
            let prompts = await client.preparedPrompts
            XCTAssertEqual(result?.text, expected)
            XCTAssertEqual(prompts.count, requests)
            if requests == 2 {
                let selection = try XCTUnwrap(prompts.last)
                XCTAssertEqual(selection.system, VoicePolishLayout.instructions)
                XCTAssertTrue(selection.user.contains("4. 午餐是在南馆领取吗？"))
                XCTAssertFalse(selection.user.contains("NEARBY_PROJECT_TERM"))
            }
        }
    }

    func testVoicePolishRetriesFromTheSourceWhenADetailGoesMissing() async throws {
        let raw = "第一点，通知定在周三，哦不，周五。第二点，让客户端同事一起审一下。第三点，复查失败日志。记得顺带记录重试和首次失败之间的完整时间差。"
        let truncated = "1. 通知定在周五。\n\n2. 让客户端同事一起审一下。\n\n3. 复查失败日志。"
        let final = truncated + "记得顺带记录重试和首次失败之间的完整时间差。"
        let client = AutomaticContextClient(polishedReplies: [truncated, final])
        let session = RecognitionSession()
        await session.setInjectedLLMClientForTesting(client)
        var mode = ProcessingMode.formalWriting
        mode.punctuationMode = .preserve
        let result = await session.processIntelliSenseForTesting(
            text: raw, mode: mode, startingSnapshot: .unavailable, settings: IntelliSenseSettings(),
            currentTarget: { Self.editorTarget }, capture: { _, _ in Self.editorSnapshot }
        )

        XCTAssertEqual(result?.text, final)
        let requests = await client.preparedPrompts
        XCTAssertEqual(requests.count, 2)
        let retry = try XCTUnwrap(requests.last)
        XCTAssertTrue(retry.user.contains("<transcript>\n\(raw)\n</transcript>"))
        XCTAssertFalse(retry.user.contains("NEARBY_PROJECT_TERM"))
    }

    func testVoicePolishFallsBackToTheCompleteNumberedTranscriptAfterOneFailedRetry() async {
        let raw = "第一点，通知定在周三，哦不，周五。第二点，让客户端同事一起审一下。第三点，复查失败日志。记得顺带记录重试和首次失败之间的完整时间差。"
        let expected = "1. 通知定在周五。\n\n2. 让客户端同事一起审一下。\n\n3. 复查失败日志。记得顺带记录重试和首次失败之间的完整时间差。"
        let client = AutomaticContextClient(polishedReplies: ["周三发通知。周五发通知。", "周五发通知。"])
        let session = RecognitionSession()
        await session.setInjectedLLMClientForTesting(client)
        var mode = ProcessingMode.formalWriting
        mode.punctuationMode = .preserve
        let result = await session.processIntelliSenseForTesting(
            text: raw, mode: mode, startingSnapshot: .unavailable, settings: IntelliSenseSettings(),
            currentTarget: { Self.editorTarget }, capture: { _, _ in Self.editorSnapshot }
        )

        XCTAssertEqual(result?.text, expected)
        let requests = await client.prompts.count
        XCTAssertEqual(requests, 2)
    }

    /// The manual editor and automation retain their original captured context.
    func testManualAndAutomationPolishingDoNotReadANewForegroundField() async throws {
        for (automation, manual) in [(true, false), (false, true)] {
            let client = AutomaticContextClient()
            let captures = AutomaticContextCaptures()
            let session = RecognitionSession()
            await session.setInjectedLLMClientForTesting(client)
            _ = await session.processIntelliSenseForTesting(
                text: "继续讨论 MyType", mode: .smartDirect,
                startingSnapshot: Self.editorSnapshot, settings: IntelliSenseSettings(),
                isAutomation: automation, manualInput: manual,
                currentTarget: { Self.editorTarget },
                capture: { _, _ in
                    await captures.record()
                    return .unavailable
                }
            )
            let prompts = await client.prompts
            let captureCount = await captures.count
            XCTAssertEqual(captureCount, 0)
            XCTAssertTrue(try XCTUnwrap(prompts.first).contains("NEARBY_PROJECT_TERM"))
        }
    }

    /// Context cannot replace the explicitly selected translation target or its task.
    func testTranslationKeepsItsTaskWhenContextIsAdded() async {
        let session = RecognitionSession()
        let mode = ProcessingMode.translation(target: .english)
        await session.freezeIntelliSenseForTesting(
            mode: mode, snapshot: Self.editorSnapshot, settings: IntelliSenseSettings()
        )
        let prompt = await session.promptForCurrentModeForTesting(text: "继续讨论 MyType")
        XCTAssertTrue(prompt.contains("NEARBY_PROJECT_TERM"))
        XCTAssertTrue(prompt.hasSuffix(mode.prompt))
        XCTAssertTrue(prompt.contains("English (en)"))
    }

    /// Failed privacy configuration never exposes previously captured text to a mode.
    func testUnavailablePrivacyPolicyOmitsContextFromOrdinaryPrompt() async {
        let session = RecognitionSession()
        let mode = customMode()
        await session.freezeIntelliSenseForTesting(
            mode: mode, snapshot: Self.editorSnapshot, settings: .unavailablePrivacyPolicy
        )
        let prompt = await session.promptForCurrentModeForTesting(text: "普通文本")
        XCTAssertEqual(prompt, mode.prompt)
    }

    /// Returns a task whose exact instruction must survive automatic context composition.
    private func customMode() -> ProcessingMode {
        ProcessingMode(id: UUID(), name: "Synthetic task", prompt: "CUSTOM_TASK: preserve my format. {text}", isBuiltin: false)
    }

    private static let editorTarget = TargetApplicationContext(
        processIdentifier: 3101, bundleIdentifier: "com.example.editor", displayName: "Editor"
    )
    private static let editorSnapshot = IntelliSenseContextSnapshot(
        bundleIdentifier: "com.example.editor", appName: "Editor", appCategory: .document,
        controlCategory: .multiLine, contextBeforeCursor: "NEARBY_PROJECT_TERM", contextAfterCursor: "",
        availability: .full, wasTruncated: false
    )
}

private actor AutomaticContextCaptures {
    private(set) var count = 0

    /// Counts synthetic context requests without accessing accessibility or application data.
    func record() { count += 1 }
}

private actor AutomaticContextClient: LLMClient {
    private(set) var prompts: [String] = []
    private(set) var preparedPrompts: [LLMPreparedPrompt] = []
    private let paragraphBreaks: String
    private var polishedReplies: [String]

    init(paragraphBreaks: String = "[]", polishedReplies: [String] = []) {
        self.paragraphBreaks = paragraphBreaks
        self.polishedReplies = polishedReplies
    }

    /// Records the generated prompt and returns the provided transcript without network I/O.
    func process(text: String, prompt: String, config: LLMConfig, inputBoundary: LLMInputBoundary) async throws -> String {
        prompts.append(prompt)
        preparedPrompts.append(.make(text: text, prompt: prompt, inputBoundary: inputBoundary))
        if inputBoundary == .paragraphBreakSelection { return paragraphBreaks }
        return polishedReplies.isEmpty ? text : polishedReplies.removeFirst()
    }

    /// Implements the unused prewarming hook for this in-memory client.
    func warmUp(baseURL: String) async {}

    /// Implements the unused teardown hook for this in-memory client.
    func invalidate() async {}
}
