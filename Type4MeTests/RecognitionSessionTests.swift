import XCTest
import os
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class RecognitionSessionTests: XCTestCase {
    /// Verifies that only the current non-idle generation may emit UI events.
    func testRecognitionEventOwnershipRequiresCurrentActiveGeneration() {
        XCTAssertTrue(
            RecognitionSession.shouldEmitRecognitionEvent(
                ownerGeneration: 4,
                activeGeneration: 4,
                state: .recording
            )
        )
        XCTAssertFalse(
            RecognitionSession.shouldEmitRecognitionEvent(
                ownerGeneration: 3,
                activeGeneration: 4,
                state: .recording
            )
        )
        XCTAssertFalse(
            RecognitionSession.shouldEmitRecognitionEvent(
                ownerGeneration: 4,
                activeGeneration: 4,
                state: .idle
            )
        )
        XCTAssertFalse(
            RecognitionSession.shouldEmitRecognitionEvent(
                ownerGeneration: 4,
                activeGeneration: 4,
                state: .resetting
            )
        )
    }

    override func tearDown() {
        KeychainService.selectedASRProvider = .volcano
    }

    func testInitialStateIsIdle() async {
        let session = RecognitionSession()
        let state = await session.state
        XCTAssertEqual(state, .idle)
    }

    func testSetState() async {
        let session = RecognitionSession()
        await session.setState(.recording)
        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.setState(.idle)
    }

    func testCanStartRecordingOnlyWhenIdle() async {
        let session = RecognitionSession()
        var canStart = await session.canStartRecording
        XCTAssertTrue(canStart)

        await session.setState(.recording)
        canStart = await session.canStartRecording
        XCTAssertFalse(canStart)

        await session.setState(.recovering)
        canStart = await session.canStartRecording
        XCTAssertFalse(canStart)

        await session.setState(.resetting)
        canStart = await session.canStartRecording
        XCTAssertFalse(canStart)
        await session.setState(.idle)
    }

    func testASRConnectFailureIsReportedOnlyForCurrentRecordingSession() {
        XCTAssertTrue(RecognitionSession.shouldReportASRConnectFailure(
            expectedGeneration: 3,
            currentGeneration: 3,
            state: .recording
        ))
        XCTAssertFalse(RecognitionSession.shouldReportASRConnectFailure(
            expectedGeneration: 3,
            currentGeneration: 3,
            state: .finishing
        ))
        XCTAssertFalse(RecognitionSession.shouldReportASRConnectFailure(
            expectedGeneration: 3,
            currentGeneration: 4,
            state: .recording
        ))
    }

    func testRecoveryHotkeyRequiresSecondPressToInterrupt() async {
        let session = RecognitionSession()
        await session.setState(.recovering)

        let first = await session.handleRecoveryHotkeyPress()
        XCTAssertEqual(first, .prompted)
        let stateAfterFirstPress = await session.state
        XCTAssertEqual(stateAfterFirstPress, .recovering)

        let second = await session.handleRecoveryHotkeyPress()
        XCTAssertEqual(second, .interrupted)
        let stateAfterSecondPress = await session.state
        XCTAssertEqual(stateAfterSecondPress, .idle)
    }

    func testSwitchModeAppliesToDirect() async {
        KeychainService.selectedASRProvider = .volcano
        let session = RecognitionSession()

        let ownerGeneration = await session.switchMode(to: .direct)

        let mode = await session.currentModeForTesting()
        XCTAssertEqual(mode.id, ProcessingMode.directId)
        XCTAssertEqual(ownerGeneration, 0)
    }

    func testSwitchModeDirectWorksForSoniox() async {
        KeychainService.selectedASRProvider = .soniox
        let session = RecognitionSession()

        await session.switchMode(to: .direct)

        let mode = await session.currentModeForTesting()
        XCTAssertEqual(mode.id, ProcessingMode.directId)
    }

    /// Ordinary dictation learns word corrections without adding an LLM or context request.
    func testSharedCorrectionLearningKeepsEachModesExistingProcessingCost() async throws {
        for mode in [ProcessingMode.direct, .smartDirect, .formalWriting] {
            let result = await sharedLearningOutput(
                mode: mode, settings: IntelliSenseSettings(expressionLearningEnabled: true)
            )
            let output = try XCTUnwrap(result.output)
            XCTAssertTrue(output.shouldTrackLearning)
            XCTAssertTrue(output.learningPlan.correctionEnabled)
            XCTAssertFalse(output.learningPlan.expressionLearningEnabled)
            XCTAssertEqual(result.modelCalls, mode.id == ProcessingMode.directId ? 0 : 1)
            XCTAssertEqual(result.contextReads, mode.id == ProcessingMode.directId ? 0 : 1)
            XCTAssertEqual(output.text, "学习词典测试")
        }
    }

    /// Switching between raw and polished output retains the same private-app restriction.
    func testSharedLearningModeSwitchPreservesFrozenPrivacyPolicy() async throws {
        let blocked = IntelliSenseSettings(blacklistedApps: [
            BlacklistedApp(bundleIdentifier: "com.example.learning", displayName: "Learning")
        ])
        for (start, end) in [
            (ProcessingMode.direct, ProcessingMode.formalWriting),
            (ProcessingMode.formalWriting, ProcessingMode.direct)
        ] {
            let allowedResult = await sharedLearningOutput(mode: start, endingMode: end)
            let allowed = try XCTUnwrap(allowedResult.output)
            XCTAssertTrue(allowed.learningPlan.correctionEnabled)
            XCTAssertFalse(allowed.learningPlan.expressionLearningEnabled)

            let blockedResult = await sharedLearningOutput(mode: start, endingMode: end, settings: blocked)
            let denied = try XCTUnwrap(blockedResult.output)
            XCTAssertFalse(denied.shouldTrackLearning)
            XCTAssertFalse(denied.learningPlan.correctionEnabled)
            XCTAssertEqual(blockedResult.contextReads, end.id == ProcessingMode.directId ? 0 : 1)
        }
    }

    /// A policy revoked during processing overrides the policy captured at recording start.
    func testSharedLearningUsesCurrentPrivacyPolicyBeforeTracking() async throws {
        let blocked = IntelliSenseSettings(blacklistedApps: [
            BlacklistedApp(bundleIdentifier: "com.example.learning", displayName: "Learning")
        ])
        for mode in [ProcessingMode.direct, .formalWriting] {
            for currentSettings in [blocked, IntelliSenseSettings.unavailablePrivacyPolicy] {
                let result = await sharedLearningOutput(mode: mode, currentSettings: currentSettings)
                let output = try XCTUnwrap(result.output)
                XCTAssertFalse(output.shouldTrackLearning)
                XCTAssertFalse(output.learningPlan.correctionEnabled)
            }
        }
    }

    /// Shared learning remains disabled after cancellation and for unavailable or sensitive policy.
    func testSharedCorrectionLearningRetainsPrivacyAndCancellationGuards() async throws {
        for mode in [ProcessingMode.direct, .formalWriting] {
            for (settings, availability, cancelled, manual) in [
                (IntelliSenseSettings.unavailablePrivacyPolicy, ContextAvailability.appOnly, false, false),
                (IntelliSenseSettings(), ContextAvailability.sensitive, false, false),
                (IntelliSenseSettings(), ContextAvailability.blacklisted, false, false),
                (IntelliSenseSettings(), ContextAvailability.appOnly, true, false),
                (IntelliSenseSettings(), ContextAvailability.appOnly, false, true)
            ] {
                let result = await sharedLearningOutput(
                    mode: mode, settings: settings, availability: availability,
                    cancelled: cancelled, manual: manual
                )
                let output = try XCTUnwrap(result.output)
                XCTAssertFalse(output.shouldTrackLearning)
            }
        }
    }

    /// Exercises the real output decision while stopping before AX, clipboard, or history writes.
    ///
    /// Args:
    ///   mode: Starting speech processing mode.
    ///   endingMode: Optional mode selected before processing.
    ///   settings: Synthetic privacy and learning policy.
    ///   currentSettings: Optional policy installed after the recording began.
    ///   availability: Destination classification returned by the synthetic capturer.
    ///   cancelled: Whether output belongs to a cancelled recording.
    ///   manual: Whether text came from the manual editor instead of speech.
    /// Returns:
    ///   The output policy and counts of existing generation/context work.
    private func sharedLearningOutput(
        mode: ProcessingMode,
        endingMode: ProcessingMode? = nil,
        settings: IntelliSenseSettings = IntelliSenseSettings(),
        currentSettings: IntelliSenseSettings? = nil,
        availability: ContextAvailability = .appOnly,
        cancelled: Bool = false,
        manual: Bool = false
    ) async -> (output: RecognitionSession.IntelliSenseOutputForTesting?, modelCalls: Int, contextReads: Int) {
        let session = RecognitionSession()
        let client = MockLLMProcessCounter()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let target = TargetApplicationContext(
            processIdentifier: 2101, bundleIdentifier: "com.example.learning", displayName: "Learning"
        )
        var snapshot = IntelliSenseContextSnapshot.appOnly(target)
        snapshot.availability = availability
        let capturedSnapshot = snapshot
        await session.setInjectedLLMClientForTesting(client)
        let output = await session.processIntelliSenseForTesting(
            text: "学习词典测试", mode: mode, endingMode: endingMode,
            startingSnapshot: capturedSnapshot, settings: settings,
            currentLearningSettings: { currentSettings ?? settings },
            manualInput: manual, cancelled: cancelled,
            currentTarget: { target },
            capture: { _, _ in
                reads.withLock { $0 += 1 }
                return capturedSnapshot
            }
        )
        return (output, await client.processCallCount, reads.withLock { $0 })
    }

    func testStopRecordingRejectsStaleExpectedGeneration() async {
        let session = RecognitionSession()
        await session.setState(.recording)

        await session.stopRecording(expectedGeneration: 1)

        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.setState(.idle)
    }

    func testActiveRecordingGenerationIsAvailableOnlyWhileRecording() async {
        let session = RecognitionSession()
        var generation = await session.activeRecordingGenerationForStop()
        XCTAssertNil(generation)

        await session.setState(.recording)
        generation = await session.activeRecordingGenerationForStop()
        XCTAssertEqual(generation, 0)

        await session.setState(.finishing)
        generation = await session.activeRecordingGenerationForStop()
        XCTAssertNil(generation)
        await session.setState(.idle)
    }

    func testStartupAudioFallbackRequiresSpeechBeforePipelineReady() {
        XCTAssertTrue(RecognitionSession.shouldUseStartupAudioFallback(
            speechDetected: true,
            streamingPipelineReady: false
        ))
        XCTAssertFalse(RecognitionSession.shouldUseStartupAudioFallback(
            speechDetected: false,
            streamingPipelineReady: false
        ))
        XCTAssertFalse(RecognitionSession.shouldUseStartupAudioFallback(
            speechDetected: true,
            streamingPipelineReady: true
        ))
    }

    func testInterruptedConnectDoesNotResetEarlyStopOwner() {
        XCTAssertFalse(RecognitionSession.shouldResetAfterInterruptedConnect(
            ownerGeneration: 4,
            activeGeneration: 4,
            state: .finishing
        ))
        XCTAssertTrue(RecognitionSession.shouldResetAfterInterruptedConnect(
            ownerGeneration: 4,
            activeGeneration: 4,
            state: .recording
        ))
        XCTAssertFalse(RecognitionSession.shouldResetAfterInterruptedConnect(
            ownerGeneration: 3,
            activeGeneration: 4,
            state: .recording
        ))
    }

    func testStartRecordingSignalsClaimBeforeFirstSuspension() async {
        KeychainService.selectedASRProvider = .custom
        let session = RecognitionSession()
        let claimedGeneration = OSAllocatedUnfairLock<Int?>(initialState: nil)

        await session.startRecording(
            externalAudioInput: true,
            onClaimed: { generation in
                claimedGeneration.withLock { $0 = generation }
            }
        )

        XCTAssertEqual(claimedGeneration.withLock { $0 }, 1)
    }

    func testPromptContextCaptureIsDisabledForRecordingModes() {
        let customPromptMode = ProcessingMode(
            id: UUID(),
            name: "Custom Context Prompt",
            description: "",
            prompt: "Use {selected} and {clipboard}",
            isBuiltin: false
        )
        let modes: [ProcessingMode] = [
            .direct,
            .formalWriting,
            .macAction,
            customPromptMode,
        ]

        for mode in modes {
            let requirements = RecognitionSession.promptContextCaptureRequirements(
                for: mode.executionKind
            )
            XCTAssertTrue(requirements.isEmpty, "Unexpected context capture for \(mode.name)")
        }
    }

    func testPromptContextCaptureIncludesSelectionAndClipboardForSelectionAsk() {
        let requirements = RecognitionSession.promptContextCaptureRequirements(for: .selectionAsk)

        XCTAssertTrue(requirements.contains(.selected))
        XCTAssertTrue(requirements.contains(.clipboard))
    }

    func testTranslationTargetAndPromptAreFrozenForSession() async throws {
        let session = RecognitionSession()
        let english = ProcessingMode.translation(target: .english)
        try await session.freezeTranslationModeForTesting(english)

        let firstPrompt = await session.promptForCurrentModeForTesting()
        var changedSetting = ProcessingMode.translation(target: .japanese)
        changedSetting.translationTargetLanguageCode = TranslationLanguage.japanese.rawValue
        await session.replaceTranslationModeSnapshotForTesting(changedSetting)
        let secondPrompt = await session.promptForCurrentModeForTesting()

        let frozenTarget = await session.frozenTranslationTargetForTesting()
        XCTAssertEqual(frozenTarget, .english)
        XCTAssertEqual(secondPrompt, firstPrompt)
        XCTAssertTrue(secondPrompt.contains("English (en)"))
        XCTAssertFalse(secondPrompt.contains("Japanese (ja)"))
    }

    func testIntelliSensePromptUsesCurrentTranscriptWithFrozenContext() async {
        let session = RecognitionSession()
        var settings = IntelliSenseSettings()
        settings.expressionLearningEnabled = true
        await session.freezeIntelliSenseForTesting(
            snapshot: IntelliSenseContextSnapshot(
                bundleIdentifier: "company.thebrowser.dia",
                appName: "Dia",
                appCategory: .browser,
                controlCategory: .multiLine,
                contextBeforeCursor: "",
                contextAfterCursor: "",
                availability: .appOnly,
                wasTruncated: false
            ),
            settings: settings,
            expressionProfile: EffectiveExpressionProfile(
                directives: ["倾向连续自然段，减少列表。"]
            )
        )

        let speculative = await session.promptForCurrentModeForTesting(
            text: "目前报价模式分为三块。第一块是 license，第二块是 Studio。"
        )
        let final = await session.promptForCurrentModeForTesting(
            text: "目前报价模式分为三块。第一块是 license，第二块是 Studio，第三块是 FDE。"
        )

        XCTAssertTrue(speculative.contains("明确包含 2 个有顺序"))
        XCTAssertTrue(final.contains("明确包含 3 个有顺序"))
        XCTAssertFalse(final.contains("减少列表"))
        XCTAssertTrue(final.contains("company.thebrowser.dia") == false)
    }

    func testUnknownTranslationTargetCannotBeFrozen() async {
        let session = RecognitionSession()
        var mode = ProcessingMode.translation()
        mode.translationTargetLanguageCode = "x-future"

        do {
            try await session.freezeTranslationModeForTesting(mode)
            XCTFail("Expected unsupported target")
        } catch let error as TranslationError {
            XCTAssertEqual(error.errorDescription, L(
                "暂不支持目标语言：x-future",
                "Unsupported target language: x-future"
            ))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUnexpectedTranslationLanguageHasUserFacingFailureMessage() {
        let error = TranslationError.unexpectedLanguage(.japanese)

        XCTAssertEqual(error.errorDescription, L(
            "翻译结果不是目标语言（日语），已停止粘贴。",
            "The translation was not in the target language (Japanese) and was not pasted."
        ))
    }

    func testShouldAttemptBatchFallbackWhenStreamingErrorWasObserved() {
        let shouldFallback = RecognitionSession.shouldAttemptBatchFallback(
            uploadFailed: false,
            asrTeardownClean: true,
            streamingError: DeepgramASRError.closed(code: 1008, reason: "policy violation")
        )

        XCTAssertTrue(shouldFallback)
    }

    func testAutoStopThresholdUsesCalibratedNoiseThreshold() {
        let snapshot = NoiseFloorSnapshot(
            noiseFloor: 100,
            threshold: 980,
            samples: 100,
            source: "test",
            measuredAt: Date()
        )

        let threshold = RecognitionSession.resolveAutoStopEffectiveThreshold(
            noiseSnapshot: snapshot,
            fallbackThreshold: 500,
            triggerThreshold: nil
        )

        XCTAssertEqual(threshold, 980, accuracy: 0.001)
    }

    func testAutoStopThresholdPrefersFocusTriggerThreshold() {
        let snapshot = NoiseFloorSnapshot(
            noiseFloor: 100,
            threshold: 980,
            samples: 100,
            source: "test",
            measuredAt: Date()
        )

        let threshold = RecognitionSession.resolveAutoStopEffectiveThreshold(
            noiseSnapshot: snapshot,
            fallbackThreshold: 500,
            triggerThreshold: 3_204
        )

        XCTAssertEqual(threshold, 3_204, accuracy: 0.001)
    }

    func testAutoStopThresholdFallsBackBeforeCalibration() {
        let threshold = RecognitionSession.resolveAutoStopEffectiveThreshold(
            noiseSnapshot: nil,
            fallbackThreshold: 500,
            triggerThreshold: nil
        )

        XCTAssertEqual(threshold, 500, accuracy: 0.001)
    }

    func testAutoStopThresholdKeepsMinimumFloor() {
        let snapshot = NoiseFloorSnapshot(
            noiseFloor: 20,
            threshold: 60,
            samples: 100,
            source: "test",
            measuredAt: Date()
        )

        let threshold = RecognitionSession.resolveAutoStopEffectiveThreshold(
            noiseSnapshot: snapshot,
            fallbackThreshold: 500,
            triggerThreshold: nil
        )

        XCTAssertEqual(threshold, 120, accuracy: 0.001)
    }

    func testAutoStopThresholdIsPreservedAfterASRText() {
        let threshold = RecognitionSession.autoStopThresholdAfterASRText(
            currentThreshold: 2_347
        )

        XCTAssertEqual(threshold, 2_347, accuracy: 0.001)
    }

    func testRevisePurposeNeverRunsInputModeLLM() {
        let prepared = RevisePreparedTarget(
            transactionID: UUID(),
            targetID: UUID(),
            targetGeneration: 0,
            sourceRecordID: "record-1",
            currentText: "明天上午 9 点开会",
            currentFullValue: "明天上午 9 点开会",
            currentRange: NSRange(location: 0, length: 10),
            confidence: .exact,
            controlKind: .multiLine,
            sourceModeKind: .direct,
            learningResumePlan: nil,
            isDeletionTombstone: false
        )

        XCTAssertFalse(RecognitionSession.shouldRunInputModeLLM(
            recordingPurpose: .revise(prepared),
            mode: .intelliSense
        ))
        XCTAssertTrue(RecognitionSession.shouldRunInputModeLLM(
            recordingPurpose: .input(.intelliSense),
            mode: .intelliSense
        ))
        XCTAssertFalse(RecognitionSession.shouldRunInputModeLLM(
            recordingPurpose: .input(.direct),
            mode: .direct
        ))
    }

    func testInjectionTrackingIsEnabledIndependentlyForVoiceRevise() {
        XCTAssertTrue(RecognitionSession.shouldTrackInjection(
            shouldTrackLearning: false,
            isReviseActive: true,
            isReviseExcluded: false
        ))
        XCTAssertFalse(RecognitionSession.shouldTrackInjection(
            shouldTrackLearning: false,
            isReviseActive: false,
            isReviseExcluded: false
        ))
        XCTAssertFalse(RecognitionSession.shouldTrackInjection(
            shouldTrackLearning: false,
            isReviseActive: true,
            isReviseExcluded: true
        ))
        XCTAssertTrue(RecognitionSession.shouldTrackInjection(
            shouldTrackLearning: true,
            isReviseActive: true,
            isReviseExcluded: true
        ))
    }

    private func reviseSettingsExcluding(_ bundleIdentifiers: String...) -> ReviseSettings {
        ReviseSettings(
            enabled: true,
            excludedApps: bundleIdentifiers.map {
                ReviseExcludedApp(bundleIdentifier: $0, displayName: $0)
            }
        )
    }

    func testReviseOnlyTrackingRejectsExcludedFrontmostApp() {
        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: false,
            isReviseActive: true,
            reviseSettings: reviseSettingsExcluding("com.apple.Terminal")
        )
        XCTAssertFalse(authorize("com.apple.Terminal"))
        XCTAssertTrue(authorize("com.apple.Notes"))
    }

    func testLearningKeepsTrackingWhenReviseExcludesFrontmostApp() {
        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: true,
            intelliSenseSettings: IntelliSenseSettings(),
            isReviseActive: true,
            reviseSettings: reviseSettingsExcluding("com.apple.Terminal")
        )
        XCTAssertTrue(authorize("com.apple.Terminal"))
    }

    func testAppSwitchAfterDecisionStopsAXReadInExcludedApp() {
        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: false,
            isReviseActive: true,
            reviseSettings: reviseSettingsExcluding("com.apple.Terminal")
        )
        XCTAssertTrue(authorize("com.apple.Notes"))

        var didReadB = false
        let snapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: "com.apple.Terminal",
            authorize: authorize
        ) {
            didReadB = true
            return TextInjectionEngine.FocusedElementSnapshot(
                bundleIdentifier: "com.apple.Terminal",
                value: "secret draft",
                hasFocusedElement: true
            )
        }

        XCTAssertNil(snapshot)
        XCTAssertFalse(didReadB)
    }

    func testIntelliSenseBlacklistStopsAXReadEvenWhenT1DecisionWasEligible() {
        var settings = IntelliSenseSettings()
        settings.blacklistedApps = [
            BlacklistedApp(bundleIdentifier: "com.apple.Terminal", displayName: "Terminal")
        ]

        // T1 decision at App A (Notes): eligible
        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: true,
            intelliSenseSettings: settings,
            isReviseActive: false,
            reviseSettings: ReviseSettings(enabled: false)
        )
        XCTAssertTrue(authorize("com.apple.Notes"))

        // T2/T3 switch to App B (Terminal, blacklisted in IntelliSense): rejected
        XCTAssertFalse(authorize("com.apple.Terminal"))

        var didReadB = false
        let snapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: "com.apple.Terminal",
            authorize: authorize
        ) {
            didReadB = true
            return TextInjectionEngine.FocusedElementSnapshot(
                bundleIdentifier: "com.apple.Terminal",
                value: "sensitive terminal text",
                hasFocusedElement: true
            )
        }

        XCTAssertNil(snapshot)
        XCTAssertFalse(didReadB)
    }

    func testSwitchingFromBlacklistedAppToAllowedAppPermitsLearningCapture() {
        var settings = IntelliSenseSettings()
        settings.blacklistedApps = [
            BlacklistedApp(bundleIdentifier: "com.apple.Terminal", displayName: "Terminal")
        ]

        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: true,
            intelliSenseSettings: settings,
            isReviseActive: false,
            reviseSettings: ReviseSettings(enabled: false)
        )
        XCTAssertFalse(authorize("com.apple.Terminal"))
        XCTAssertTrue(authorize("com.apple.Notes"))
    }

    func testAuthorizationFailsClosedOnNilOrEmptyBundleIdentifier() {
        let authorize = RecognitionSession.trackedCaptureAuthorization(
            baseLearningEligible: true,
            intelliSenseSettings: IntelliSenseSettings(),
            isReviseActive: true,
            reviseSettings: ReviseSettings(enabled: true)
        )
        XCTAssertFalse(authorize(nil))
        XCTAssertFalse(authorize(""))
    }

    /// A stale eligibility decision cannot authorize reading when policy could not be loaded.
    func testLearningCaptureFailsClosedWithoutPrivacyPolicy() {
        for settings in [Optional<IntelliSenseSettings>.none, .some(.unavailablePrivacyPolicy)] {
            let authorize = RecognitionSession.trackedCaptureAuthorization(
                baseLearningEligible: true,
                intelliSenseSettings: settings,
                isReviseActive: false,
                reviseSettings: ReviseSettings(enabled: false)
            )
            XCTAssertFalse(authorize("com.example.learning"))
        }
    }

    func testSessionFormattingUsesTheSelectedModeAcrossOutputKinds() throws {
        let suite = "RecognitionSessionTests.Formatting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(CJKSpacingMode.off.rawValue, forKey: CJKSpacingMode.storageKey)
        defaults.set(TrailingPunctuationMode.period.rawValue, forKey: "tf_stripTrailingPunctuation")

        var quick = ProcessingMode.direct
        quick.punctuationMode = .inherit
        XCTAssertEqual(
            RecognitionSession.formattedOutputText("快速模式。", mode: quick, userDefaults: defaults),
            "快速模式"
        )

        var polished = ProcessingMode.formalWriting
        polished.punctuationMode = .removeAll
        XCTAssertEqual(
            RecognitionSession.formattedOutputText("润色：完成！", mode: polished, userDefaults: defaults),
            "润色完成"
        )

        var intelliSense = ProcessingMode.intelliSense
        intelliSense.punctuationMode = .questionsAndExclamationsOnly
        XCTAssertEqual(
            RecognitionSession.formattedOutputText("智能，完成？Yes!", mode: intelliSense, userDefaults: defaults),
            "智能完成？Yes!"
        )

        var translation = ProcessingMode.translation(target: .english)
        translation.punctuationMode = .stripTrailing
        XCTAssertEqual(
            RecognitionSession.formattedOutputText("Translation complete?!", mode: translation, userDefaults: defaults),
            "Translation complete"
        )
    }

    func testCrossModeFinishFormatsWithTheEndingMode() throws {
        let suite = "RecognitionSessionTests.CrossModeFormatting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(CJKSpacingMode.off.rawValue, forKey: CJKSpacingMode.storageKey)

        var startingMode = ProcessingMode.direct
        startingMode.punctuationMode = .preserve
        var endingMode = ProcessingMode.formalWriting
        endingMode.punctuationMode = .removeAll
        let processingMode = CrossModeFinishPreference.processingMode(
            startingMode: startingMode,
            endingMode: endingMode,
            isEnabled: true
        )

        XCTAssertEqual(processingMode.id, endingMode.id)
        XCTAssertEqual(
            RecognitionSession.formattedOutputText("跨模式，完成！", mode: processingMode, userDefaults: defaults),
            "跨模式完成"
        )
    }

    func testResolveEffectiveTranscript_batchProviderWithUnfinalizedPartial_returnsEmpty() {
        let partialTranscript = RecognitionTranscript(
            confirmedSegments: [],
            partialText: "未完成的半截识别文本",
            authoritativeText: "未完成的半截识别文本",
            isFinal: false
        )

        let result = RecognitionSession.resolveEffectiveTranscript(
            currentTranscript: partialTranscript,
            providerIsStreaming: false
        )

        XCTAssertEqual(result, .empty)
        XCTAssertTrue(result.displayText.isEmpty)
    }

    func testResolveEffectiveTranscript_batchProviderWithFinalizedTranscript_preservesText() {
        let finalTranscript = RecognitionTranscript(
            confirmedSegments: ["完整识别文本"],
            partialText: "",
            authoritativeText: "完整识别文本",
            isFinal: true
        )

        let result = RecognitionSession.resolveEffectiveTranscript(
            currentTranscript: finalTranscript,
            providerIsStreaming: false
        )

        XCTAssertEqual(result, finalTranscript)
        XCTAssertEqual(result.displayText, "完整识别文本")
    }

    func testResolveEffectiveTranscript_streamingProviderWithPartial_preservesTextForRecovery() {
        let partialTranscript = RecognitionTranscript(
            confirmedSegments: ["前半句"],
            partialText: "后半句",
            authoritativeText: "",
            isFinal: false
        )

        let result = RecognitionSession.resolveEffectiveTranscript(
            currentTranscript: partialTranscript,
            providerIsStreaming: true
        )

        XCTAssertEqual(result, partialTranscript)
        XCTAssertEqual(result.displayText, "前半句后半句")
    }

    func testRecordingTimeTranscriptUpdatesDoNotScheduleOrTriggerLLM() async throws {
        let session = RecognitionSession()
        let mockClient = MockLLMProcessCounter()
        await session.setInjectedLLMClientForTesting(mockClient)
        await session.setState(.recording)

        // Emitting multiple streaming transcript events during recording
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["今天天气"],
            partialText: "真不错",
            authoritativeText: "",
            isFinal: false
        )))
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["今天天气真不错"],
            partialText: "我们出去走走",
            authoritativeText: "",
            isFinal: false
        )))

        // Wait beyond old speculative debounce duration (800ms) to prove no background call is fired
        try await Task.sleep(for: .milliseconds(900))

        let processCalls = await mockClient.processCallCount
        XCTAssertEqual(processCalls, 0, "No LLM process call should be scheduled or triggered during recording")
        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.setState(.idle)
    }

    func testResolveEffectiveTranscriptFeedsBatchFallbackResultToFinalPipeline() {
        // Given a streaming session that failed with only a partial transcript
        let partialTranscript = RecognitionTranscript(
            confirmedSegments: [],
            partialText: "明天下午开",
            authoritativeText: "",
            isFinal: false
        )

        // And batch fallback recovers the full text
        let batchFallbackText = "明天下午开会讨论报价"
        let recoveredTranscript = RecognitionTranscript(
            confirmedSegments: [batchFallbackText],
            partialText: "",
            authoritativeText: batchFallbackText,
            isFinal: true
        )

        // resolveEffectiveTranscript preserves the authoritative recovered text
        let effective = RecognitionSession.resolveEffectiveTranscript(
            currentTranscript: recoveredTranscript,
            providerIsStreaming: true
        )

        XCTAssertEqual(effective.displayText, batchFallbackText)
        XCTAssertNotEqual(effective.displayText, partialTranscript.displayText)
    }

    func testFinalizedEventPreservesLLMFailedFlag() {
        let successEvent = RecognitionEvent.finalized(text: "输出文本", injection: .inserted, llmFailed: false)
        if case .finalized(let text, let injection, let llmFailed, _, _) = successEvent {
            XCTAssertEqual(text, "输出文本")
            XCTAssertEqual(injection, .inserted)
            XCTAssertFalse(llmFailed)
        } else {
            XCTFail("Expected .finalized event")
        }

        let failedEvent = RecognitionEvent.finalized(text: "原文文本", injection: .copiedToClipboard, llmFailed: true)
        if case .finalized(let text, let injection, let llmFailed, _, _) = failedEvent {
            XCTAssertEqual(text, "原文文本")
            XCTAssertEqual(injection, .copiedToClipboard)
            XCTAssertTrue(llmFailed)
        } else {
            XCTFail("Expected .finalized event")
        }
    }
}

private actor MockLLMProcessCounter: LLMClient {
    private(set) var processCallCount = 0
    private(set) var lastProcessedText: String?

    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        processCallCount += 1
        lastProcessedText = text
        return text
    }

    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}
