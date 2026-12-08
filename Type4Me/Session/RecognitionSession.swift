import AppKit
import os
import Type4MeIntelliSenseCore
import Type4MeReviseCore

/// Thread-safe flag for the detached sender to signal upload failure.
private final class UploadFailureFlag: Sendable {
    private let _value = OSAllocatedUnfairLock(initialState: false)
    var failed: Bool {
        get { _value.withLock { $0 } }
        set { _value.withLock { $0 = newValue } }
    }
}

enum TranslationError: LocalizedError, Sendable {
    case unsupportedTarget(String)
    case llmUnavailable
    case emptyOutput
    case unsafeOutput
    case unexpectedLanguage(TranslationLanguage)

    var errorDescription: String? {
        switch self {
        case .unsupportedTarget(let code):
            return L("暂不支持目标语言：\(code)", "Unsupported target language: \(code)")
        case .llmUnavailable:
            return L("翻译失败，请检查 LLM 设置后重试。", "Translation failed. Check your LLM settings and try again.")
        case .emptyOutput:
            return L("翻译模型没有返回有效内容，请重试。", "The translation model returned no usable text. Please try again.")
        case .unsafeOutput:
            return L("翻译结果包含异常结构，已停止粘贴。", "The translation contained an unsafe structure and was not pasted.")
        case .unexpectedLanguage(let target):
            return L(
                "翻译结果不是目标语言（\(target.displayName)），已停止粘贴。",
                "The translation was not in the target language (\(target.displayName)) and was not pasted."
            )
        }
    }
}

actor RecognitionSession {

    // MARK: - State

    enum SessionState: Equatable, Sendable {
        case idle
        case starting
        case recording
        case finishing
        case injecting
        case postProcessing  // Phase 3
        case recovering
        case resetting
    }

    enum RecoveryHotkeyAction: Equatable, Sendable {
        case notRecovering
        case prompted
        case interrupted
    }

    enum RecordingPurpose: Sendable {
        case input(ProcessingMode)
        case revise(RevisePreparedTarget)
    }

    private(set) var state: SessionState = .idle {
        didSet {
            if state == .idle || state == .resetting {
                asrRequestOptionsTask?.cancel()
                asrRequestOptionsTask = nil
                doubaoOfflineReplay?.task.cancel()
                doubaoOfflineReplay = nil
            }
            if state == .idle {
                Task { [weak self, historyStore] in
                    await historyStore.shrinkMemory()
                    await self?.drainBufferedRecordings()
                }
            }
        }
    }

    var canStartRecording: Bool { state == .idle && !hasBufferedWork }

    private let bufferedRecordings = BoundedRecordingQueue(configuration: .load())
    private var bufferedAudioEngine: AudioCaptureEngine?
    private var bufferedDurationTask: Task<Void, Never>?
    private var bufferedEndGate: BufferedRecordingEndGate?
    private var replayingRecording: BufferedRecording?
    private var drainingBufferedRecordings = false
    private var bufferedRecognizers: [Int: BufferedSpeechRecognition] = [:]
    private var bufferedAwaitingRecognitionID: Int?
    private var deliveryTarget: ConcurrentRecordingTarget?
    private var weChatHotkeyPasteTarget: WeChatHotkeyPasteTarget?
    private var requiresCapturedDeliveryTarget = false
    private enum CapturedTargetValidation: String {
        case notRequired, matched, missing, changed

        var permitsDelivery: Bool { self == .notRequired || self == .matched }
    }
    private struct DeliveryTargetValidation {
        let capturedTarget: CapturedTargetValidation
        let processingContextMatches: Bool

        var permitsDelivery: Bool { capturedTarget.permitsDelivery && processingContextMatches }
    }
    private var workerPresentationID = 0
    private var visiblePresentationID = 0
    private var recordingEndTime: Date?
    private var onPresentationEvent: (@Sendable (RecognitionEvent, Int) -> Void)?
    private var onCaptureReleased: (@Sendable (Int) -> Void)?

    /// Reports microphone release independently of ASR and polishing completion.
    ///
    /// Args:
    ///   handler: Consumer keyed by the recording whose capture has ended.
    func setOnCaptureReleased(_ handler: @escaping @Sendable (Int) -> Void) {
        onCaptureReleased = handler
    }

    /// Associates UI events with a recording so background completion cannot close a new capture.
    ///
    /// Args:
    ///   handler: Event consumer receiving the immutable presentation owner.
    func setOnPresentationEvent(_ handler: @escaping @Sendable (RecognitionEvent, Int) -> Void) {
        onPresentationEvent = handler
    }

    /// Returns whether a queued event still belongs to the recording shown in the floating bar.
    ///
    /// Args:
    ///   id: Presentation identity captured when the event was emitted.
    func isCurrentPresentation(_ id: Int) -> Bool { id == visiblePresentationID }

    /// Returns whether a start should use the independent capture buffer.
    func shouldBufferNextRecording() -> Bool { state != .idle || hasBufferedWork }

    /// Revalidates the processing worker's original destination without following the newer capture.
    ///
    /// Returns:
    ///   Content-free evidence shared by context capture, real delivery, and simulated output.
    private func validateCapturedTarget() -> CapturedTargetValidation {
        guard requiresCapturedDeliveryTarget else { return .notRequired }
        #if DEBUG
        if let validation = capturedTargetValidationForTesting {
            guard let matches = validation(workerPresentationID) else { return .missing }
            return matches ? .matched : .changed
        }
        #endif
        guard let deliveryTarget else { return .missing }
        return deliveryTarget.isCurrent() ? .matched : .changed
    }

    /// Applies the same frozen-target and processing-context checks at every final output boundary.
    ///
    /// Args:
    ///   generation: Processing worker that owns the generated result.
    /// Returns:
    ///   Target evidence without retargeting, reading field contents, or dispatching input.
    private func validateDeliveryTarget(generation: Int) -> DeliveryTargetValidation {
        let capturedTarget = validateCapturedTarget()
        return DeliveryTargetValidation(
            capturedTarget: capturedTarget,
            processingContextMatches: capturedTarget.permitsDelivery
                && inputContextDeliveryTargetMatches(generation: generation)
        )
    }

    /// Limits overlap to ordinary text input, preserving exclusive action and revise workflows.
    ///
    /// Args:
    ///   mode: Requested next recording mode.
    nonisolated static func supportsBufferedRecording(_ mode: ProcessingMode) -> Bool {
        mode.executionKind == .recording
            && mode.id != ProcessingMode.agentModeId
            && mode.id != ProcessingMode.agentRouterModeId
            && mode.id != ProcessingMode.macActionId
    }

    /// Waits until the session reaches idle state.
    ///
    /// Args:
    ///   timeout: Maximum duration to wait for the current owner to finish.
    ///
    /// Returns:
    ///   `true` when idle was reached, or `false` on timeout or cancellation.
    func awaitIdle(timeout: Duration = .seconds(3)) async -> Bool {
        guard !Task.isCancelled else { return false }
        if state == .idle && !hasBufferedWork { return true }
        let deadline = ContinuousClock.now + timeout
        while state != .idle || hasBufferedWork {
            guard !Task.isCancelled else { return false }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return false }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return false
            }
        }
        return !Task.isCancelled
    }

    /// Exposed for testing; production code should use startRecording / stopRecording.
    func setState(_ newState: SessionState) {
        state = newState
    }

    /// A connect error is actionable only while the same session still owns
    /// the recording lifecycle. Stopping or replacing the session deliberately
    /// tears down an in-flight connection.
    static func shouldReportASRConnectFailure(
        expectedGeneration: Int,
        currentGeneration: Int,
        state: SessionState
    ) -> Bool {
        expectedGeneration == currentGeneration && state == .recording
    }

    /// Exposed for testing; production code should resolve modes through startRecording / switchMode.
    func currentModeForTesting() -> ProcessingMode {
        currentMode
    }

    /// Test seam for request-freezing behavior without starting microphone I/O.
    func freezeTranslationModeForTesting(_ mode: ProcessingMode) throws {
        guard mode.id == ProcessingMode.translationModeId else {
            throw TranslationError.unsupportedTarget("")
        }
        let code = mode.translationTargetLanguageCode ?? TranslationLanguage.english.rawValue
        guard let target = TranslationLanguage(rawValue: code) else {
            throw TranslationError.unsupportedTarget(code)
        }
        sessionGeneration &+= 1
        currentMode = mode
        translationRequestContext = TranslationRequestContext(
            generation: sessionGeneration,
            target: target,
            prompt: TranslationPromptBuilder.prompt(target: target)
        )
    }

    func replaceTranslationModeSnapshotForTesting(_ mode: ProcessingMode) {
        currentMode = mode
    }

    func frozenTranslationTargetForTesting() -> TranslationLanguage? {
        translationRequestContext?.target
    }

    func freezeIntelliSenseForTesting(
        mode: ProcessingMode = .intelliSense,
        snapshot: IntelliSenseContextSnapshot,
        settings: IntelliSenseSettings,
        expressionProfile: EffectiveExpressionProfile? = nil
    ) {
        sessionGeneration &+= 1
        currentMode = mode
        intelliSenseStartedModeID = mode.id
        intelliSenseRequestContext = IntelliSenseRequestContext(
            settings: settings,
            snapshot: snapshot,
            expressionProfile: expressionProfile,
            startingModeID: mode.id,
            generation: sessionGeneration
        )
    }

    func promptForCurrentModeForTesting(text: String? = nil) async -> String {
        await promptForCurrentMode(text: text)
    }

    #if DEBUG
    /// Injects an isolated reference source without reading the user's correction table.
    ///
    /// Args:
    ///   provider: Async test provider, or nil to restore the production table loader.
    func setProperNounReferencesForTesting(
        _ provider: (@Sendable () async throws -> ProperNounPromptReferences.Snapshot)?
    ) {
        properNounReferencesForTesting = provider
    }

    /// Builds the final provider-neutral request without microphone, network or output side effects.
    ///
    /// Args:
    ///   text: Synthetic final transcript.
    /// Returns:
    ///   The frozen request, or nil if another session took ownership while it was prepared.
    func preparedModePromptForTesting(text: String) async -> LLMPreparedPrompt? {
        guard let request = await prepareModeLLMRequest(text: text, ownerGeneration: sessionGeneration) else { return nil }
        return .make(text: text, prompt: request.prompt, inputBoundary: request.inputBoundary)
    }
    #endif

    /// Pure formatting seam used to verify that every session completion path
    /// resolves punctuation from the mode selected for processing.
    static func formattedOutputText(
        _ text: String,
        mode: ProcessingMode,
        userDefaults: UserDefaults = .standard
    ) -> String {
        TextOutputFormatter.format(
            text,
            options: .current(
                userDefaults: userDefaults,
                modePunctuation: mode.punctuationMode
            )
        )
    }

    static func shouldTrackInjection(
        shouldTrackLearning: Bool,
        isReviseActive: Bool,
        isReviseExcluded: Bool
    ) -> Bool {
        shouldTrackLearning || (isReviseActive && !isReviseExcluded)
    }
    /// Tracking authorization evaluated against whichever app actually holds
    /// focus at AX-read time, not the app observed when the decision was made.
    static func trackedCaptureAuthorization(
        baseLearningEligible: Bool,
        intelliSenseSettings: IntelliSenseSettings? = nil,
        isReviseActive: Bool,
        reviseSettings: ReviseSettings
    ) -> @Sendable (String?) -> Bool {
        { bundleIdentifier in
            guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
                return false
            }

            let learningAllowed = baseLearningEligible
                && intelliSenseSettings?.privacyPolicyAvailable == true
                && intelliSenseSettings?.isBlacklisted(bundleIdentifier: bundleIdentifier) != true

            let reviseAllowed = isReviseActive
                && !reviseSettings.isExcluded(bundleIdentifier: bundleIdentifier)

            return learningAllowed || reviseAllowed
        }
    }


    // MARK: - Dependencies

    private let audioEngine = AudioCaptureEngine()
    private let injectionEngine = TextInjectionEngine()
    let historyStore = HistoryStore.shared
    private var asrClient: (any SpeechRecognizer)?
    private var asrRequestOptionsTask: Task<ASRRequestOptions, Never>?
    private var doubaoOfflineReplay: (generation: Int, task: Task<String?, Never>)?
    private var recognitionResources: ASRSessionResources {
        #if DEBUG
        if let asrResourcesForTesting { return asrResourcesForTesting }
        #endif
        return .shared
    }
    private var llmClientCache = LLMClientCache()
    private var credentialAuthorizationGeneration: Int?
    private var credentialAuthorizationFailure: PrivateCredentialAccessError?
    private var credentialAuthorizationWaitingGeneration: Int?
    private var credentialAuthorizationAudioOverflow = false
    private var pendingCredentialFailure: ProcessingFailureReason?
    #if DEBUG
    private var credentialAuthorizationForTesting: (@Sendable () async -> PrivateVaultAuthorizationResult)?
    #endif
    private(set) var recordingPurpose: RecordingPurpose = .input(.direct)

    private let logger = Logger(
        subsystem: "com.mytype.session",
        category: "RecognitionSession"
    )

    #if HAS_CLOUD_SUBSCRIPTION
    private var isCloudMode: Bool { activeProvider == .cloud }
    #endif

    /// Reads configuration on this actor and requests at most one shared authorization per session.
    ///
    /// Args:
    ///   generation: Session that still owns this read after a system prompt completes.
    ///   allowsAuthorization: False for passive connection warmup.
    ///   read: Synchronous, typed configuration read; never a network request or text delivery.
    /// Returns:
    ///   The first successful read, with one retry after successful authorization.
    /// Throws:
    ///   Original nonauthorization errors, explicit cancellation, or an exhausted recovery.
    private func readPrivateConfiguration<Value>(generation: Int, allowsAuthorization: Bool = true,
                                                read: () throws -> Value) async throws -> Value {
        guard !Task.isCancelled, generation == sessionGeneration, state != .idle else {
            throw CancellationError()
        }
        do { return try read() }
        catch {
            guard PrivateVaultController.failureKind(for: error) == .authorizationRequired,
                  allowsAuthorization else { throw error }
            if let staleClient = llmClientCache.remove() {
                await staleClient.invalidate()
                guard !Task.isCancelled, generation == sessionGeneration, state != .idle else {
                    throw CancellationError()
                }
            }
            guard credentialAuthorizationGeneration != generation else {
                throw credentialAuthorizationFailure ?? .authorizationUnavailable
            }
            credentialAuthorizationGeneration = generation
            credentialAuthorizationFailure = .authorizationUnavailable
            credentialAuthorizationWaitingGeneration = generation
            credentialAuthorizationAudioOverflow = false
            if !requiresCapturedDeliveryTarget {
                #if DEBUG
                // Configuration-only fixtures must never inspect the user's real Accessibility tree.
                deliveryTarget = credentialAuthorizationForTesting == nil ? ConcurrentRecordingTarget.capture() : nil
                #else
                deliveryTarget = ConcurrentRecordingTarget.capture()
                #endif
                // Missing evidence also closes automatic delivery; never replace it with post-prompt focus.
                requiresCapturedDeliveryTarget = true
            }
            let outcome: PrivateVaultAuthorizationResult
            #if DEBUG
            if let authorize = credentialAuthorizationForTesting { outcome = await authorize() }
            else { outcome = await PrivateVaultController.shared.authorizeForUse() }
            #else
            outcome = await PrivateVaultController.shared.authorizeForUse()
            #endif
            guard !Task.isCancelled, generation == sessionGeneration, state != .idle else {
                throw CancellationError()
            }
            credentialAuthorizationWaitingGeneration = nil
            guard !credentialAuthorizationAudioOverflow else { throw PrivateCredentialAccessError.recordingBufferLimit }
            switch outcome {
            case .cancelled:
                credentialAuthorizationFailure = .authorizationCancelled
                throw PrivateCredentialAccessError.authorizationCancelled
            case .unavailable:
                throw PrivateCredentialAccessError.authorizationUnavailable
            case .unlocked:
                let value = try read()
                credentialAuthorizationFailure = nil
                return value
            }
        }
    }

    #if DEBUG
    /// Replaces only system authorization; fixtures still exercise the production read/retry boundary.
    func setCredentialAuthorizationForTesting(_ operation: @escaping @Sendable () async -> PrivateVaultAuthorizationResult) {
        credentialAuthorizationForTesting = operation
    }

    /// Exercises typed recovery without creating clients, capturing audio or accessing real credentials.
    func readPrivateConfigurationForTesting(allowsAuthorization: Bool = true,
                                           read: @Sendable () throws -> String) async throws -> String {
        try await readPrivateConfiguration(generation: sessionGeneration,
                                           allowsAuthorization: allowsAuthorization, read: read)
    }

    /// Reports the authorization delivery barrier without reading Accessibility or any field contents.
    func requiresAuthorizationDeliveryTargetForTesting() -> Bool { requiresCapturedDeliveryTarget }
    #endif

    /// Resolves one provider without retaining an inout client cache across an authorization prompt.
    ///
    /// Args:
    ///   allowsAuthorization: Whether this is foreground work rather than passive warmup.
    /// Returns:
    ///   An authorized runtime, or nil with semantic failure metadata for the current session.
    private func resolveLLMRuntime(allowsAuthorization: Bool = true) async -> ResolvedLLMRuntime? {
        #if DEBUG
        if let client = injectedLLMClient {
            let dummyConfig = LLMConfig(apiKey: "test", model: "test-model", baseURL: "https://example.com")
            return ResolvedLLMRuntime(providerID: "mock", client: client, config: dummyConfig)
        }
        #endif
        let generation = sessionGeneration
        let resolution: ResolvedLLMRuntimeCacheEntry?
        do {
            if isCloudModeForLLM {
                resolution = try LLMRuntime.resolve(isCloudMode: true, cache: &llmClientCache)
            } else {
                let provider = KeychainService.selectedLLMProvider
                let bypassProxy = ProxyBypassMode.current.bypassLLM
                let config = try await readPrivateConfiguration(generation: generation,
                    allowsAuthorization: allowsAuthorization) {
                    try KeychainService.loadLLMProviderConfigForUse(for: provider)?.toLLMConfig()
                }
                guard !Task.isCancelled, generation == sessionGeneration, state != .idle,
                      !cancellationSkipsLLM else { return nil }
                resolution = config.map {
                    LLMRuntime.resolveConfigured(provider: provider, config: $0, bypassProxy: bypassProxy,
                                                 cache: &llmClientCache)
                }
            }
            if allowsAuthorization { pendingCredentialFailure = resolution == nil ? .credentialsMissing : nil }
        } catch {
            guard !Task.isCancelled, generation == sessionGeneration, state != .idle else { return nil }
            if allowsAuthorization {
                if error as? PrivateCredentialAccessError == .authorizationCancelled {
                    pendingCredentialFailure = .authorizationCancelled
                } else if PrivateVaultController.failureKind(for: error) == .authorizationRequired {
                    pendingCredentialFailure = .privateDataLocked
                } else { pendingCredentialFailure = .privateDataUnavailable }
            }
            if let staleClient = llmClientCache.remove() { await staleClient.invalidate() }
            return nil
        }
        guard let resolution else {
            if let staleClient = llmClientCache.remove() {
                await staleClient.invalidate()
                DebugFileLogger.log("llm client cache cleared reason=configurationUnavailable")
            }
            return nil
        }

        if let invalidated = resolution.invalidated {
            await invalidated.invalidate()
            let reasons = resolution.invalidationReasons.joined(separator: ",")
            DebugFileLogger.log("llm client cache replaced reasons=\(reasons)")
        } else if resolution.reused {
            DebugFileLogger.log("llm client cache reused provider=\(resolution.runtime.providerID)")
        } else {
            DebugFileLogger.log("llm client cache created provider=\(resolution.runtime.providerID)")
        }
        return resolution.runtime
    }

    private var isCloudModeForLLM: Bool {
        #if HAS_CLOUD_SUBSCRIPTION
        return isCloudMode
        #else
        return false
        #endif
    }

    /// Model label computed when the recording started. `currentConfig` is cleared before
    /// history is written, so the label is captured up front.
    private var sessionASRModelLabel: String?

    private func currentASRModelLabel(for provider: ASRProvider) -> String? {
        if let sessionASRModelLabel { return sessionASRModelLabel }
        let config = currentConfig.flatMap { type(of: $0).provider == provider ? $0 : nil }
            ?? KeychainService.loadASRConfig(for: provider)
        return Self.asrModelLabel(for: provider, config: config)
    }

    static func asrModelLabel(for provider: ASRProvider, config: (any ASRProviderConfig)?) -> String? {
        let providerName = provider.displayName
        let isBatch = config.map { ASRProviderRegistry.recognitionMode(of: $0) == .batch } ?? false

        if provider == .sherpa {
            return "\(providerName) · \(ModelManager.selectedStreamingModel.displayName)"
        }
        if provider == .cartesia {
            return "\(providerName) · \(CartesiaASRConfig.model)"
        }
        if provider == .stepfun {
            return "\(providerName) · \(isBatch ? StepFunASRConfig.batchModel : StepFunASRConfig.model)"
        }
        if provider == .grok {
            return "\(providerName) · \(GrokASRConfig.model)"
        }
        if provider == .azure {
            let deployment = (config as? AzureASRConfig)?.deployment ?? AzureASRConfig.streamingModel
            return "\(providerName) · \(isBatch ? AzureASRConfig.batchModel : deployment)"
        }

        guard let credentials = config?.toCredentials() else {
            return providerName
        }

        let modelKeys = (isBatch ? ["batchModel"] : []) + ["model", "resourceId", "devPid", "lmId"]
        let model = modelKeys
            .compactMap { credentials[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        guard let model else { return providerName }
        return "\(providerName) · \(model)"
    }

    private static func volcanoConfigFromEnvironment(
        _ environment: [String: String]
    ) -> VolcanoASRConfig? {
        var credentials = [
            "resourceId": environment["VOLC_RESOURCE_ID"]
                ?? VolcanoASRConfig.resourceIdSeedASR,
        ]

        if let apiKey = nonEmptyEnvironmentValue("VOLC_API_KEY", in: environment) {
            credentials["authMode"] = VolcanoASRConfig.authModeAPIKey
            credentials["apiKey"] = apiKey
        } else if let appKey = nonEmptyEnvironmentValue("VOLC_APP_KEY", in: environment),
                  let accessKey = nonEmptyEnvironmentValue("VOLC_ACCESS_KEY", in: environment) {
            credentials["authMode"] = VolcanoASRConfig.authModeLegacy
            credentials["appKey"] = appKey
            credentials["accessKey"] = accessKey
        } else {
            return nil
        }

        return VolcanoASRConfig(credentials: credentials)
    }

    private static func nonEmptyEnvironmentValue(
        _ key: String,
        in environment: [String: String]
    ) -> String? {
        guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// Pre-initialize audio subsystem so the first recording starts instantly.
    func warmUp() { audioEngine.warmUp() }

    /// Pre-warm TCP connection to the ASR endpoint so the next WebSocket
    /// connect skips the handshake. Called on app launch and after each recording.
    nonisolated func warmUpASRConnection() {
        Task.detached(priority: .utility) {
            await self.pingASREndpoint()
        }
    }

    private func pingASREndpoint() async {
        #if DEBUG
        if recordedAudioForTesting != nil { return }
        #endif
        let endpoint: String
        #if HAS_CLOUD_SUBSCRIPTION
        if KeychainService.selectedASRProvider == .cloud {
            endpoint = CloudConfig.apiEndpoint + "/health"
        } else {
            endpoint = currentASREndpoint()
        }
        #else
        endpoint = currentASREndpoint()
        #endif
        guard let url = URL(string: endpoint) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        _ = try? await URLSession.shared.data(for: req)
    }

    private func currentASREndpoint() -> String {
        let provider = KeychainService.selectedASRProvider
        switch provider {
        case .volcano:
            return "https://openspeech.bytedance.com"
        case .stepfun:
            guard let config = KeychainService.loadASRConfig(for: .stepfun) as? StepFunASRConfig else {
                return StepFunASRConfig.defaultRegion.healthEndpoint
            }
            // Batch endpoints are only served from the China site.
            return config.recognitionMode == .batch
                ? StepFunASRRegion.china.healthEndpoint
                : config.region.healthEndpoint
        case .soniox:
            return "https://stt-rt.soniox.com"
        case .deepgram:
            return "https://api.deepgram.com"
        case .gemini:
            return "https://generativelanguage.googleapis.com"
        case .metaMuse:
            return "https://api.meta.ai"
        case .azure:
            guard let config = KeychainService.loadASRConfig(for: .azure) as? AzureASRConfig else { return "" }
            let host = config.recognitionMode == .batch ? config.speechHost : config.foundryHost
            return host.map { "https://\($0)" } ?? ""
        default:
            return ""
        }
    }

    // MARK: - Mode & Timing

    private var isManualInput = false
    private var currentMode: ProcessingMode = .direct
    private var recordingAudioDeviceUID: String?
    private var recordingStartTime: Date?
    private var currentConfig: (any ASRProviderConfig)?
    /// The ASR provider for the current session, captured at start time.
    /// stopRecording reads this, not the global setting.
    private var activeProvider: ASRProvider = .volcano

    // MARK: - UI Callback

    /// Called on every ASR event so the UI layer can update.
    /// Set by AppDelegate to bridge actor → @MainActor.
    private var onASREvent: (@Sendable (RecognitionEvent) -> Void)?

    func setOnASREvent(_ handler: @escaping @Sendable (RecognitionEvent) -> Void) {
        onASREvent = handler
    }

    /// Emits a UI event only while its originating session still owns the pipeline.
    ///
    /// Args:
    ///   event: Recognition event to deliver to the application layer.
    ///   ownerGeneration: Session generation captured by the producing workflow.
    private func emitRecognitionEvent(
        _ event: RecognitionEvent,
        ownerGeneration: Int
    ) {
        guard Self.shouldEmitRecognitionEvent(
            ownerGeneration: ownerGeneration,
            activeGeneration: sessionGeneration,
            state: state
        ) else {
            DebugFileLogger.log(
                "discarding stale recognition event owner=\(ownerGeneration) "
                    + "active=\(sessionGeneration) state=\(state) event=\(event)"
            )
            return
        }
        onASREvent?(event)
        // Replaying buffered audio must not show another recording start or play its sound.
        if replayingRecording != nil, case .ready = event { return }
        onPresentationEvent?(event, workerPresentationID)
    }

    /// Decides whether an event producer still owns the active session.
    ///
    /// Args:
    ///   ownerGeneration: Generation captured by the event-producing workflow.
    ///   activeGeneration: Generation currently owning the recognition pipeline.
    ///   state: Current recognition session state.
    ///
    /// Returns:
    ///   `true` only for the current active, non-resetting generation.
    nonisolated static func shouldEmitRecognitionEvent(
        ownerGeneration: Int,
        activeGeneration: Int,
        state: SessionState
    ) -> Bool {
        ownerGeneration == activeGeneration
            && state != .idle
            && state != .resetting
    }

    #if DEBUG
    /// Test seam: feeds an event through the same path the client's receive loop
    /// uses, so how a runtime server error reaches the user is coverable without
    /// a live provider.
    func ingestASREventForTesting(_ event: RecognitionEvent) {
        handleASREvent(event, expectedGeneration: sessionGeneration)
    }

    /// Exercises the primary final-result wait without connecting ASR or starting capture.
    ///
    /// Args:
    ///   timeout: Deadline for an isolated test's terminal receipt.
    /// Returns:
    ///   Complete recognized text, or nil when completion was unproven.
    func awaitFinalTranscriptForTesting(timeout: Duration) async -> String? {
        await awaitFinalTranscript(timeout: timeout)
    }

    private var bypassBufferedHardwareForTesting = false
    private var replayUploadTimeoutForTesting: Duration?

    /// Marks a scripted ASR as a full-audio replay for upload-drain regression tests.
    ///
    /// Args:
    ///   timeout: Optional short failure deadline; nil exercises the production budget.
    ///   audioDuration: Captured speech duration, independent of upload or queue waits.
    func prepareReplayDrainForTesting(timeout: Duration? = nil, audioDuration: TimeInterval = 10) {
        replayUploadTimeoutForTesting = timeout
        let bytes = recordedAudioForTesting ?? Data()
        replayingRecording = BufferedRecording(
            id: -1, mode: .direct, startedAt: Date().addingTimeInterval(-audioDuration), endedAt: Date(),
            target: nil, audioDeviceUID: nil, chunks: [bytes], speechDetected: true, byteCount: bytes.count
        )
        recordingStartTime = replayingRecording?.startedAt
        recordingEndTime = replayingRecording?.endedAt
    }
    private var bufferedProcessorForTesting: (@Sendable (BufferedRecording) async -> Void)?
    private var bufferedResultObserverForTesting: (@Sendable (Int, BufferedASRResult?) -> Void)?
    private var bufferedRecognizerForTesting: (@Sendable () -> (any SpeechRecognizer, any ASRProviderConfig))?
    private var capturedTargetValidationForTesting: (@Sendable (Int) -> Bool?)?
    private var capturedOutputObserverForTesting: (@Sendable (Int, String, Bool) -> Void)?
    private var asrResourcesForTesting: ASRSessionResources?

    /// Supplies exact-target evidence for one worker without querying the real Accessibility tree.
    ///
    /// Args:
    ///   validation: Worker-keyed evidence; nil means no original target was captured.
    func setCapturedTargetValidationForTesting(_ validation: @escaping @Sendable (Int) -> Bool?) {
        capturedTargetValidationForTesting = validation
    }

    /// Observes the shared final delivery decision without accessing the clipboard or dispatching input.
    ///
    /// Args:
    ///   observer: Recording identity, formatted output and actual target-gate result.
    func setCapturedOutputObserverForTesting(_ observer: @escaping @Sendable (Int, String, Bool) -> Void) {
        capturedOutputObserverForTesting = observer
    }

    /// Shares an isolated ownership coordinator with scripted primary and buffered recognizers.
    ///
    /// Args:
    ///   resources: Test-only resource actor, without native engines or provider requests.
    func setASRResourcesForTesting(_ resources: ASRSessionResources) {
        asrResourcesForTesting = resources
    }

    /// Replaces only the external recognizer while retaining real buffered capture and routing.
    ///
    /// Args:
    ///   factory: Independent scripted recognizer and its frozen provider configuration.
    func setBufferedRecognizerForTesting(
        _ factory: @escaping @Sendable () -> (any SpeechRecognizer, any ASRProviderConfig)
    ) {
        bufferedRecognizerForTesting = factory
    }

    /// Installs an isolated worker for buffer ownership tests without microphone, AX or providers.
    ///
    /// Args:
    ///   recognitionObserver: Observes the real recognition/recovery decision before replacing output.
    ///   processor: Consumer held or released by the test to model asynchronous polishing.
    func prepareBufferedPipelineForTesting(
        recognitionObserver: (@Sendable (Int, BufferedASRResult?) -> Void)? = nil,
        processor: (@Sendable (BufferedRecording) async -> Void)? = nil
    ) {
        // Omitting the replacement exercises real speech processing up to the injection boundary.
        asrResourcesForTesting = ASRSessionResources()
        capturesTextOutputForTesting = processor == nil
        capturedTextOutputForTesting = nil
        bufferedResultObserverForTesting = recognitionObserver
        bypassBufferedHardwareForTesting = true
        bufferedProcessorForTesting = processor
        sessionGeneration = 1
        workerPresentationID = 1
        visiblePresentationID = 1
        state = .postProcessing
    }

    /// Feeds deterministic PCM into the same bounded capture queue used in production.
    ///
    /// Args:
    ///   data: Complete PCM16 samples for the active segment.
    func appendBufferedAudioForTesting(_ data: Data) {
        guard let id = bufferedRecordings.snapshot().activeID else { return }
        if case .accepted = bufferedRecordings.append(data, to: id, speechDetected: true) {
            bufferedRecognizers[id]?.append(data)
        } else {
            bufferedRecognizers[id]?.requireReplay()
        }
    }

    /// Returns active and pending capture ownership without accessing audio hardware.
    func bufferedSnapshotForTesting() -> BoundedRecordingQueue.Snapshot { bufferedRecordings.snapshot() }

    /// Emits an old worker completion through the production presentation filter.
    func emitWorkerCompletionForTesting() {
        emitRecognitionEvent(.finalized(text: "older result", injection: .inserted, llmFailed: false), ownerGeneration: sessionGeneration)
    }

    private var recordedAudioForTesting: Data?
    private var batchFallbackForTesting: (@Sendable () async -> String?)?
    private var offlineReplayClientForTesting: (any SpeechRecognizer)?

    /// Exercise stop/cancel with a scripted recognizer, without opening the
    /// microphone, contacting a provider, or injecting into the user's app.
    func prepareRecordingStopForTesting(
        client: any SpeechRecognizer,
        config: any ASRProviderConfig,
        provider: ASRProvider = .stepfun,
        policy: ClipboardOutputPolicy = .cancelProcessed,
        uploadFailed: Bool = false,
        focusWindowEndpoint: Bool = false,
        audioSender: Task<Void, Never>? = nil,
        recordingDuration: TimeInterval = 10,
        offlineOptions: ASRRequestOptions? = nil,
        offlineReplayClient: (any SpeechRecognizer)? = nil,
        batchFallback: (@Sendable () async -> String?)? = nil
    ) async {
        sessionGeneration &+= 1
        state = .recording
        currentMode = .direct
        recordingPurpose = .input(.direct)
        completionIntent = .normal
        clipboardOutputPolicy = policy
        activeProvider = provider
        recordingStartTime = Date().addingTimeInterval(-recordingDuration)
        currentTranscript = .empty
        hasReceivedASRText = false
        speechDetected = true // noise tripped the level-only speech heuristic
        asrClient = client
        currentConfig = config
        lastStreamingError = nil
        uploadFailureFlag = UploadFailureFlag()
        uploadFailureFlag?.failed = uploadFailed
        audioChunkSenderTask = audioSender
        // A connected session always owns a live chunk pipeline. Without one the
        // stop path treats the recording as still connecting and replays the
        // startup buffer instead of finalizing the stream under test.
        audioChunkContinuation = AsyncStream<Data>.makeStream().continuation
        if focusWindowEndpoint {
            autoStopOnSilence = true
            usesExternalAudioInput = true
            focusWindowOwner = sessionGeneration
            externalFrameBuffer = ExternalAudioFrameBuffer()
            _ = setupAudioChunkPipeline()
        }
        recordedAudioForTesting = Data(repeating: 0, count: 320_000)
        asrRequestOptionsTask = offlineOptions.map { options in Task { options } }
        batchFallbackForTesting = batchFallback
        offlineReplayClientForTesting = offlineReplayClient
        capturesTextOutputForTesting = true
        capturedTextOutputForTesting = nil
        let events = await client.events
        let generation = sessionGeneration
        eventConsumptionTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                await self?.handleASREvent(event, expectedGeneration: generation)
                if case .completed = event { break }
            }
        }
    }

    func stoppedTextForTesting() -> String? { capturedTextOutputForTesting?.text }

    /// Installs a frozen PCM end gate on an otherwise real, scripted session stop fixture.
    ///
    /// Args:
    ///   policy: Start-time stop ownership, including explicit quiet fallback.
    ///   configuration: Deterministic RMS tuning, without reading user preferences.
    func configureRecordingEndGateForTesting(
        policy: RecordingStopPolicy, configuration: BufferedRecordingEndGate.Configuration
    ) {
        autoStopOnSilence = policy.enabled
        allowsFalseStartCancellation = policy.allowsFalseStartCancellation
        recordingEndGate = policy.enabled ? BufferedRecordingEndGate(policy: policy, configuration: configuration) : nil
        speechDetected = false
    }

    /// Feeds a synthetic frame through the production owner checks and normal end path.
    ///
    /// Args:
    ///   data: PCM16 capture frame, never audio from a real device.
    ///   expectedGeneration: Explicit original owner, or the current fixture generation.
    func consumeRecordingFrameForTesting(_ data: Data, expectedGeneration: Int? = nil) async {
        await handleAutoStopAudioFrame(data, expectedGeneration: expectedGeneration ?? sessionGeneration)
    }
    #endif
    #if DEBUG
    /// Test seam: test-injected LLM client override to precisely verify invocation count and input text.
    private var injectedLLMClient: (any LLMClient)?
    private var targetForTesting: (@Sendable () -> TargetApplicationContext)?
    private var captureContextForTesting: (@Sendable (TargetApplicationContext, IntelliSenseSettings) async -> IntelliSenseContextSnapshot)?
    private var learningSettingsForTesting: (@Sendable () async -> IntelliSenseSettings)?
    private var contextBindingIsCurrentForTesting: (@Sendable () -> Bool)?
    private var applySnippetsForTesting: (@Sendable (String, String?) -> SnippetApplication)?
    private var properNounReferencesForTesting: (@Sendable () async throws -> ProperNounPromptReferences.Snapshot)?
    private var capturesTextOutputForTesting = false

    /// An output observer always retains isolation, including a queued segment after its first fixture returns.
    private var isolatesTextOutputForTesting: Bool {
        capturesTextOutputForTesting || capturedOutputObserverForTesting != nil
    }

    typealias IntelliSenseOutputForTesting = (
        text: String,
        trace: String?,
        snippets: SnippetApplication?,
        contextAvailability: ContextAvailability?,
        learningPlan: PostInjectionLearningPlan,
        shouldTrackLearning: Bool,
        deliveryAllowed: Bool
    )
    private var capturedTextOutputForTesting: IntelliSenseOutputForTesting?

    func processIntelliSenseForTesting(
        text: String,
        mode: ProcessingMode = .intelliSense,
        endingMode: ProcessingMode? = nil,
        startingSnapshot: IntelliSenseContextSnapshot,
        settings: IntelliSenseSettings,
        currentLearningSettings: (@Sendable () async -> IntelliSenseSettings)? = nil,
        isAutomation: Bool = false,
        manualInput: Bool = false,
        cancelled: Bool = false,
        shortTextExemption: Int = 0,
        applySnippets: @escaping @Sendable (String, String?) -> SnippetApplication = { text, _ in
            SnippetApplication(text: text, appliedRules: [])
        },
        contextBindingIsCurrent: @escaping @Sendable () -> Bool = { true },
        currentTarget: @escaping @Sendable () -> TargetApplicationContext,
        capture: @escaping @Sendable (TargetApplicationContext, IntelliSenseSettings) async -> IntelliSenseContextSnapshot
    ) async -> IntelliSenseOutputForTesting? {
        freezeIntelliSenseForTesting(mode: mode, snapshot: startingSnapshot, settings: settings)
        intelliSenseSettings = settings
        intelliSenseContextTask = Task { .init(snapshot: startingSnapshot, binding: nil) }
        targetBundleId = startingSnapshot.bundleIdentifier
        intelliSenseTarget = TargetApplicationContext(
            processIdentifier: nil,
            bundleIdentifier: startingSnapshot.bundleIdentifier,
            displayName: startingSnapshot.appName
        )
        historySnippetApplication = nil
        currentMode.shortTextExemption = shortTextExemption
        recordingPurpose = .input(currentMode)
        completionIntent = cancelled ? .cancelled : .normal
        clipboardOutputPolicy = .cancelRawTranscript
        isAutomationTarget = isAutomation
        isManualInput = manualInput
        targetForTesting = currentTarget
        captureContextForTesting = capture
        learningSettingsForTesting = currentLearningSettings ?? { settings }
        contextBindingIsCurrentForTesting = contextBindingIsCurrent
        applySnippetsForTesting = applySnippets
        capturesTextOutputForTesting = true
        capturedTextOutputForTesting = nil
        defer {
            targetForTesting = nil
            captureContextForTesting = nil
            learningSettingsForTesting = nil
            contextBindingIsCurrentForTesting = nil
            applySnippetsForTesting = nil
            capturesTextOutputForTesting = false
        }
        // Output only continues while its generation owns a live session, so
        // enter the state a real stop or typed submission reaches this step in.
        if let endingMode {
            await switchMode(to: endingMode)
            recordingPurpose = .input(currentMode)
        }
        state = .finishing
        await finishTextOutput(
            text, generation: sessionGeneration, stopStartedAt: .now,
            needsLLM: Self.shouldRunInputModeLLM(recordingPurpose: recordingPurpose, mode: currentMode)
        )
        return capturedTextOutputForTesting
    }

    func setInjectedLLMClientForTesting(_ client: (any LLMClient)?) {
        injectedLLMClient = client
    }
    #endif


    /// Called with normalized audio level (0..1) for UI visualization.
    private var onAudioLevel: (@Sendable (Float) -> Void)?

    func setOnAudioLevel(_ handler: @escaping @Sendable (Float) -> Void) {
        onAudioLevel = handler
    }

    /// Sets a callback fired immediately before focus auto-stop finalizes recording.
    ///
    /// Args:
    ///   handler: Callback used by the UI layer to switch from recording to processing.
    func setOnAutoStop(_ handler: @escaping @Sendable (Int) -> Void) {
        onAutoStop = handler
    }

    /// Sets a callback fired when a focus RMS start is cancelled as a false start.
    ///
    /// Args:
    ///   handler: Callback used by the UI layer to hide the recording surface.
    func setOnAutoCancel(_ handler: @escaping @Sendable (Int) -> Void) {
        onAutoCancel = handler
    }

    // MARK: - Session generation (prevents zombie tasks after forceReset)

    private var postInjectionTrackingTask: Task<Void, Never>?
    private var sessionGeneration: Int = 0 {
        didSet {
            postInjectionTrackingTask?.cancel()
            postInjectionTrackingTask = nil
        }
    }

    // MARK: - Accumulated text

    private var currentTranscript: RecognitionTranscript = .empty
    /// Keep evidence of speech even if a provider later clears its partial text.
    /// Audio levels alone cannot distinguish speech from background noise.
    private var hasReceivedASRText = false
    private var eventConsumptionTask: Task<Void, Never>?
    private var maxDurationTask: Task<Void, Never>?
    private var asrCleanupTask: Task<Void, Never>?
    private var asrCleanupGeneration: Int?
    private var finalTranscriptTimeoutTask: Task<Void, Never>?
    private var firstStreamingTextTimeoutTask: Task<Void, Never>?
    private var hasEmittedReadyForCurrentSession = false
    private var audioChunkContinuation: AsyncStream<Data>.Continuation?
    private var audioChunkSenderTask: Task<Void, Never>?
    private var uploadFailureFlag: UploadFailureFlag?
    private var lastStreamingError: Error?
    private var usesExternalAudioInput = false
    private var externalFrameBuffer: ExternalAudioFrameBuffer?
    private var externalPendingAudioBuffer: AudioChunkBuffer?
    private var recoveryTask: Task<Void, Never>?
    private var recoveryInterruptPromptShown = false
    private var recoveryRecordId: String?
    private var recoveryCreatedAt: Date?
    private var recoveryRawPartialText = ""
    private var recoveryPartialText = ""
    private var recoveryDuration: Double = 0
    private var recoveryModeName: String?
    private var recoveryProvider: ASRProvider = .volcano
    private var recoveryASRModel: String?

    /// Flipped to true when mic level exceeds threshold during recording.
    /// When false at stop time, we skip the full ASR teardown (no speech = nothing to finalize).
    private var speechDetected = false
    private static let speechLevelThreshold: Float = 0.15

    private func markSpeechDetected() {
        if !speechDetected {
            speechDetected = true
        }
    }

    // MARK: - Prompt context (selected text + clipboard captured at recording start)

    private struct PendingPromptContextCapture: Sendable {
        let id: UUID
        let generation: Int
        let requirements: PromptContext.CaptureRequirements
        let task: Task<PromptContext, Never>
    }

    private var promptContext: PromptContext = .empty
    private var capturedPromptContextRequirements: PromptContext.CaptureRequirements = []
    private var pendingPromptContextCapture: PendingPromptContextCapture?
    /// A serialization barrier that prevents temporary Command+C clipboard
    /// fallbacks from consecutive sessions from overlapping their restore work.
    private var lastPromptContextCaptureTask: Task<PromptContext, Never>?
    private var lastPromptContextCaptureID: UUID?

    /// Returns the context fields permitted for a processing behavior.
    ///
    /// Args:
    ///   executionKind: Effective mode behavior for the current recording.
    ///
    /// Returns:
    ///   Selection and clipboard requirements for Selection Ask, or no
    ///   requirements for every other recording mode.
    nonisolated static func promptContextCaptureRequirements(
        for executionKind: ProcessingMode.ExecutionKind
    ) -> PromptContext.CaptureRequirements {
        guard executionKind == .selectionAsk else { return [] }
        return [.selected, .clipboard]
    }

    /// Resets prompt context and schedules any permitted background capture.
    ///
    /// Args:
    ///   purpose: Frozen recording purpose for the new session.
    ///   generation: Session generation that owns the capture task.
    private func resetPromptContextCapture(
        for purpose: RecordingPurpose,
        generation: Int
    ) {
        promptContext = .empty
        capturedPromptContextRequirements = []
        pendingPromptContextCapture = nil
        guard case .input(let mode) = purpose else { return }
        schedulePromptContextCaptureIfNeeded(for: mode, generation: generation)
    }

    /// Schedules missing Selection Ask context without delaying audio startup.
    ///
    /// Args:
    ///   mode: Effective processing mode for the current session.
    ///   generation: Session generation that owns the capture task.
    private func schedulePromptContextCaptureIfNeeded(
        for mode: ProcessingMode,
        generation: Int
    ) {
        // Product policy: only Selection Ask may inspect selection or clipboard.
        // Prompt variables in quick, polish, Mac Action, and custom modes expand
        // from an empty context and therefore never trigger accessibility work.
        let requested = Self.promptContextCaptureRequirements(for: mode.executionKind)
        guard !requested.isEmpty else {
            promptContext = .empty
            capturedPromptContextRequirements = []
            pendingPromptContextCapture = nil
            DebugFileLogger.log(
                "prompt context capture skipped mode=\(mode.name) requirements=none"
            )
            return
        }

        let pendingRequirements = pendingPromptContextCapture?.generation == generation
            ? pendingPromptContextCapture?.requirements ?? []
            : []
        let covered = capturedPromptContextRequirements.union(pendingRequirements)
        let missing = requested.subtracting(covered)

        guard !missing.isEmpty else { return }

        let previousTask = lastPromptContextCaptureTask
        let previousPending = pendingPromptContextCapture
        let baseContext = promptContext
        let id = UUID()
        let combinedRequirements = covered.union(missing)
        DebugFileLogger.log(
            "prompt context capture scheduled mode=\(mode.name) "
                + "missing=\(missing.logDescription) "
                + "total=\(combinedRequirements.logDescription)"
        )

        let task = Task.detached {
            // Resolve before waiting for an older temporary-copy restoration so
            // that this request cannot silently follow focus into a newer field.
            guard let expectedTarget = FocusedInputResolver.resolve() else { return PromptContext.empty }
            let previousResult = await previousTask?.value
            let base: PromptContext
            if previousPending?.generation == generation, let previousResult {
                base = previousResult
            } else {
                base = baseContext
            }

            let captureStartedAt = ContinuousClock.now
            let addition = await PromptContext.capture(requirements: missing, expectedTarget: expectedTarget)
            DebugFileLogger.log(
                "prompt context capture completed requirements=\(missing.logDescription) "
                    + "duration=\(ContinuousClock.now - captureStartedAt)"
            )
            return base.merging(addition)
        }

        lastPromptContextCaptureTask = task
        lastPromptContextCaptureID = id
        pendingPromptContextCapture = PendingPromptContextCapture(
            id: id,
            generation: generation,
            requirements: combinedRequirements,
            task: task
        )
        Task { [weak self] in
            _ = await task.value
            await self?.clearPromptContextCaptureBarrier(id: id)
        }
    }

    /// Clears the cross-session capture barrier when its latest task completes.
    ///
    /// Args:
    ///   id: Identifier of the completed background capture.
    private func clearPromptContextCaptureBarrier(id: UUID) {
        guard lastPromptContextCaptureID == id else { return }
        lastPromptContextCaptureTask = nil
        lastPromptContextCaptureID = nil
    }

    /// Awaits context only at the point where Selection Ask consumes it.
    ///
    /// Args:
    ///   generation: Session generation that must still own the pending task.
    private func resolvePromptContextIfNeeded(generation: Int) async {
        while let pending = pendingPromptContextCapture,
              pending.generation == generation {
            let context = await pending.task.value
            guard sessionGeneration == generation else { return }

            // A cross-mode switch may schedule a superset while this task is
            // suspended. In that case, wait for the replacement task instead.
            guard pendingPromptContextCapture?.id == pending.id else { continue }

            promptContext = context
            capturedPromptContextRequirements.formUnion(pending.requirements)
            pendingPromptContextCapture = nil
            DebugFileLogger.log(
                "prompt context capture resolved requirements="
                    + capturedPromptContextRequirements.logDescription
            )
            return
        }
    }

    private struct IntelliSenseRequestContext: Sendable {
        let settings: IntelliSenseSettings
        let snapshot: IntelliSenseContextSnapshot
        let expressionProfile: EffectiveExpressionProfile?
        let startingModeID: UUID
        let generation: Int
    }

    private var intelliSenseContextTask: Task<CapturedIntelliSenseContext, Never>?
    /// Private input identity/revision; never serialized into prompts or history.
    private var intelliSenseInputBinding: InputContextBinding?
    private var intelliSenseRequestContext: IntelliSenseRequestContext?
    private var intelliSenseSettings: IntelliSenseSettings?
    private var intelliSenseTarget: TargetApplicationContext?
    private var intelliSenseStartedModeID: UUID?
    private var intelliSenseCrossModeFallback = false
    private var intelliSenseGuardRejected = false
    private var intelliSenseLastProcessingResult: IntelliSenseProcessingResult?

    private struct TranslationRequestContext: Sendable {
        let generation: Int
        let target: TranslationLanguage
        let prompt: String
    }

    private var translationRequestContext: TranslationRequestContext?
    /// Provider/model paired with the LLM request whose result this history row uses.
    private var historyLLMProvider: String?
    private var historyLLMModel: String?
    private var historyASRDurationSeconds: Double?
    private var historyLLMDurationSeconds: Double?
    /// The replacement pass this session's output went through, captured where the
    /// rules are applied rather than reconstructed afterwards (#300).
    private var historySnippetApplication: SnippetApplication?

    /// Bundle identifier of the frontmost app when recording started.
    /// Used to select app-specific snippet rules outside interactive Intelli Sense.
    private var targetBundleId: String?
    /// The frontmost application captured when recording starts, used to restore focus if needed.
    private var targetApplication: NSRunningApplication?
    /// Whether this recording was triggered by an automated flow (e.g. URL Scheme).
    /// Automated flows require restoring/activating their pinned target application.
    /// Ordinary user input writes to the current keyboard focus without switching apps.
    private var isAutomationTarget: Bool = false

    /// Pure, testable classification of how to treat the injection target that was
    /// captured when recording started, evaluated at paste time.
    enum InjectionTargetPlan: Equatable {
        case injectIntoCurrentFrontmost
        case activateAndConfirm
        case failSafeClipboard
    }

    static func planInjectionTarget(
        isAutomation: Bool = false,
        hasCapturedTarget: Bool = true,
        isTerminated: Bool = false
    ) -> InjectionTargetPlan {
        guard isAutomation else {
            return .injectIntoCurrentFrontmost
        }
        guard hasCapturedTarget else { return .injectIntoCurrentFrontmost }
        return isTerminated ? .failSafeClipboard : .activateAndConfirm
    }

    /// Activates `target` and waits until it actually becomes the frontmost
    /// application, up to a short timeout. Returns `true` only once the target is
    /// confirmed frontmost, so callers can fail-safe (skip pasting) instead of
    /// risking text landing in whatever application happens to be focused.
    ///
    /// `NSRunningApplication.activate()` is asynchronous and can fail (e.g. the app
    /// quit, or the system denied activation), so its return value alone is not a
    /// safe signal — we verify the real frontmost app instead.
    nonisolated static func activateAndConfirmFrontmost(_ target: NSRunningApplication) -> Bool {
        let targetPid = target.processIdentifier
        guard !target.isTerminated, let targetBundleID = target.bundleIdentifier else {
            return false
        }
        let activated = DispatchQueue.main.sync {
            target.activate()
        }
        if !activated {
            DebugFileLogger.log("stop: target.activate() returned false pid=\(targetPid)")
        }
        if !target.isTerminated,
           !isExpectedFrontmostApplication(pid: targetPid, bundleIdentifier: targetBundleID) {
            // macOS can reject delayed activation from a menu-bar app even
            // though the recording began from a global user hotkey. Type4Me is
            // already Accessibility-trusted, so use the target application's
            // explicit AXFrontmost attribute as a narrow fallback.
            let appElement = AXUIElementCreateApplication(targetPid)
            AXUIElementSetMessagingTimeout(appElement, 0.1)
            let axResult = AXUIElementSetAttributeValue(
                appElement,
                kAXFrontmostAttribute as CFString,
                true as CFTypeRef
            )
            DebugFileLogger.log(
                "stop: target AXFrontmost fallback result=\(axResult.rawValue) pid=\(targetPid)"
            )
        }
        // Switching back to an app on another macOS Space includes the desktop
        // animation, which regularly takes longer than 400 ms.
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if target.isTerminated { return false }
            if isExpectedFrontmostApplication(pid: targetPid, bundleIdentifier: targetBundleID) {
                return true
            }
            usleep(20_000)
        }
        return !target.isTerminated
            && isExpectedFrontmostApplication(pid: targetPid, bundleIdentifier: targetBundleID)
    }

    nonisolated private static func isExpectedFrontmostApplication(
        pid: pid_t,
        bundleIdentifier: String
    ) -> Bool {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return false }
        return frontmost.processIdentifier == pid
            && frontmost.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
    }

    // MARK: - Post-stop LLM

    private struct TimedLLMResult: Sendable {
        let text: String?
        let durationSeconds: Double
        // An early result can reach the output stage after provider settings have changed.
        var runtime: ResolvedLLMRuntime? = nil
    }

    /// Stores the last LLM error from the final LLM task, consumed once by stopRecording().
    private var pendingLLMError: Error?
    private var pendingSelectionAskRequestContext: SelectionAskRequestContext?
    private enum CompletionIntent: Sendable {
        case normal
        case cancelled
    }

    /// Both the clipboard policy and the completion intent are frozen per
    /// session so a Settings change cannot alter an in-flight recording.
    private var clipboardOutputPolicy = ClipboardOutputPolicy.defaultValue
    private var completionIntent: CompletionIntent = .normal
    /// Desktop-open task owned by the current recognition generation.
    private var agentRouterTask: Task<AgentRouterResult, Never>?
    /// Continuation resumed when a final (isFinal) transcript arrives during stop.
    private var finalTranscriptCont: CheckedContinuation<String?, Never>?
    /// Continuation resumed when first non-empty streaming text arrives (for short-recording wait).
    private var firstStreamingTextCont: CheckedContinuation<Bool, Never>?
    private var onAutoStop: (@Sendable (Int) -> Void)?
    private var onAutoCancel: (@Sendable (Int) -> Void)?
    private var autoStopOnSilence = false
    private var focusWindowOwner: Int?
    private var pendingFocusEnd: String?
    private var bufferedWindowOwner: Int?
    private var recordingEndGate: BufferedRecordingEndGate?
    private var allowsFalseStartCancellation = false
    private var autoStopRMSWindow: [Float] = []
    private var autoStopEffectiveThreshold: Float = 0
    private var autoStopLoggedSpeechSource = false
    private var autoStopRecordedSpeechProfile = false
    private var autoStopSpeechProfileCandidateRMS: Float = 0
    private var autoStopFalseStartTask: Task<Void, Never>?
    private static let autoStopMinRMSThreshold: Float = 120

    // MARK: - Toggle

    func toggleRecording() async {
        switch state {
        case .idle:
            await startRecording()
        case .recording:
            await stopRecording()
        case .recovering:
            _ = await handleRecoveryHotkeyPress()
        default:
            logger.warning("toggleRecording ignored in state: \(String(describing: self.state))")
        }
    }

    func handleRecoveryHotkeyPress() async -> RecoveryHotkeyAction {
        guard state == .recovering else { return .notRecovering }
        let myGeneration = sessionGeneration

        if !recoveryInterruptPromptShown {
            recoveryInterruptPromptShown = true
            emitRecognitionEvent(
                .recoveryPrompt(
                    text: recoveryPartialText,
                    message: L(
                        "正在恢复上一次识别。继续按下将打断当前恢复并重新开始录音。",
                        "Recovering the previous dictation. Press again to interrupt recovery and start a new recording."
                    )
                ),
                ownerGeneration: myGeneration
            )
            return .prompted
        }

        await interruptRecoveryForRestart(ownerGeneration: myGeneration)
        return .interrupted
    }

    /// Stops recovery while preserving generation ownership across history I/O.
    ///
    /// Args:
    ///   ownerGeneration: Recovery generation that requested the restart.
    private func interruptRecoveryForRestart(ownerGeneration: Int) async {
        DebugFileLogger.log("recovery interrupted by hotkey")
        recoveryTask?.cancel()
        recoveryTask = nil
        if !recoveryPartialText.isEmpty {
            await saveRecoveryHistory(status: "recovery_interrupted", finalText: recoveryPartialText)
        }
        guard ownerGeneration == sessionGeneration, state == .recovering else { return }
        emitRecognitionEvent(
            .recoveryInterrupted(
                text: recoveryPartialText,
                message: L("已停止恢复，开始新的录音", "Recovery stopped. Starting a new recording.")
            ),
            ownerGeneration: ownerGeneration
        )
        clearRecoveryState()
        state = .idle
        currentTranscript = .empty
        warmUpASRConnection()
    }

    // MARK: - Start

    /// Starts a recognition session.
    ///
    /// Args:
    ///   mode: Processing mode used for the current recording.
    ///   requestedAt: Time when the user requested recording, used for startup diagnostics.
    ///   autoStopOnSilence: Whether focus wakeup may end on the measured silence or face-absence fraction.
    ///   allowsFalseStartCancellation: Enables the short false-trigger timeout only for automatic wakeup.
    ///   initialAudioChunks: PCM chunks captured before an RMS focus trigger.
    ///   autoStopThresholdOverride: RMS threshold used by the trigger that started this recording.
    ///   externalAudioInput: Whether audio frames are supplied by an already-running capture stream.
    ///   selectionAskRequestContext: Frozen metadata for a Selection Ask follow-up.
    ///   onClaimed: Synchronous notification fired with the owning generation after
    ///     the session installs its external-audio buffers and before the first
    ///     suspension. The callback must not synchronously call back into this actor.
    func startRecording(
        mode: ProcessingMode = .direct,
        requestedAt: ContinuousClock.Instant? = nil,
        isAutomation: Bool = false,
        autoStopOnSilence: Bool = false,
        allowsFalseStartCancellation: Bool = false,
        initialAudioChunks: [Data] = [],
        autoStopThresholdOverride: Float? = nil,
        externalAudioInput: Bool = false,
        focusWindowEndpoint: Bool = false,
        selectionAskRequestContext: SelectionAskRequestContext? = nil,
        allowsWeChatHotkeyPaste: Bool = false,
        onClaimed: (@Sendable (Int) -> Void)? = nil
    ) async {
        await startRecording(
            purpose: .input(mode),
            requestedAt: requestedAt,
            isAutomation: isAutomation,
            autoStopOnSilence: autoStopOnSilence,
            allowsFalseStartCancellation: allowsFalseStartCancellation,
            initialAudioChunks: initialAudioChunks,
            autoStopThresholdOverride: autoStopThresholdOverride,
            externalAudioInput: externalAudioInput,
            focusWindowEndpoint: focusWindowEndpoint,
            selectionAskRequestContext: selectionAskRequestContext,
            allowsWeChatHotkeyPaste: allowsWeChatHotkeyPaste,
            onClaimed: onClaimed
        )
    }

    /// Freeze the original destination and any context needed by the offered modes,
    /// before the editor takes keyboard focus. No mode is chosen and no ASR starts.
    func startManualInput(modes: [ProcessingMode]) async -> Bool {
        guard state == .idle, modes.contains(where: \.supportsManualInput) else { return false }
        await startRecording(purpose: .input(.direct), manualInput: true)
        guard isManualInput, state == .recording else { return false }
        let generation = sessionGeneration
        for mode in modes where mode.supportsManualInput {
            schedulePromptContextCaptureIfNeeded(for: mode, generation: generation)
        }
        if modes.contains(where: { $0.usesAutomaticInputContext && $0.supportsManualInput }) {
            let settings = await IntelliSenseSettingsStore.shared.load()
            guard sessionGeneration == generation else { return false }
            let target = TargetApplicationContext(
                processIdentifier: targetApplication?.processIdentifier,
                bundleIdentifier: targetApplication?.bundleIdentifier,
                displayName: targetApplication?.localizedName)
            intelliSenseSettings = settings
            intelliSenseTarget = target
            // The editor chooses the processing mode after freezing its original destination.
            intelliSenseStartedModeID = nil
            intelliSenseContextTask = Task {
                await IntelliSenseContextCapturer.captureBound(target: target, settings: settings)
            }
        }
        await resolvePromptContextIfNeeded(generation: generation)
        _ = await intelliSenseContextTask?.value
        return sessionGeneration == generation && isManualInput && state == .recording
    }

    func submitManualInput(_ text: String, mode: ProcessingMode) async {
        guard isManualInput, state == .recording, mode.supportsManualInput,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Manual processing is independent of the selected speech provider.
        currentMode = mode
        recordingPurpose = .input(mode)
        if mode.usesAutomaticInputContext {
            intelliSenseStartedModeID = mode.id
        } else {
            clearIntelliSenseSessionContext()
        }
        clearTranslationSessionContext()
        if mode.id == ProcessingMode.translationModeId,
           let target = TranslationLanguage(rawValue: mode.translationTargetLanguageCode ?? TranslationLanguage.english.rawValue) {
            translationRequestContext = TranslationRequestContext(
                generation: sessionGeneration, target: target, prompt: TranslationPromptBuilder.prompt(target: target))
            emitRecognitionEvent(
                .processingLabelOverride(L(
                    "正在翻译为\(target.displayName)…",
                    "Translating to \(target.displayName)…"
                )),
                ownerGeneration: sessionGeneration
            )
        }
        state = .finishing
        await finishTextOutput(text, generation: sessionGeneration, stopStartedAt: .now,
                               needsLLM: Self.shouldRunInputModeLLM(recordingPurpose: recordingPurpose, mode: mode))
    }

    /// Starts a Voice Revise recording for a prepared target.
    ///
    /// Args:
    ///   target: Frozen target and transaction metadata for the revision.
    func startReviseRecording(_ target: RevisePreparedTarget) async {
        await startRecording(purpose: .revise(target))
    }

    /// Cancels the active Voice Revise transaction before its edit commits.
    ///
    /// Returns:
    ///   `true` when cancellation won the race, or `false` once commit began.
    @discardableResult
    func cancelReviseRecording() async -> Bool {
        guard case .revise(let prepared) = recordingPurpose,
              state != .idle else {
            DebugFileLogger.log("cancelReviseRecording: ignored because no revise session is active")
            return false
        }
        let myGeneration = sessionGeneration
        let cancellation = await ReviseCoordinator.shared.cancel(
            transactionID: prepared.transactionID
        )
        guard cancellation == .cancelled,
              sessionGeneration == myGeneration,
              state != .idle,
              case .revise(let currentPrepared) = recordingPurpose,
              currentPrepared.transactionID == prepared.transactionID else {
            DebugFileLogger.log("cancelReviseRecording: rejected outcome=\(cancellation)")
            return false
        }
        emitRecognitionEvent(.reviseCancelled, ownerGeneration: myGeneration)
        await forceReset()
        return true
    }

    /// Releases a claimed start that cannot reach a usable recording state.
    ///
    /// Args:
    ///   purpose: Recording purpose whose request must be abandoned.
    ///   ownerGeneration: Session generation that claimed the failed start.
    private func failClaimedRecordingStart(
        purpose: RecordingPurpose,
        ownerGeneration: Int
    ) async {
        if case .revise(let prepared) = purpose {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
        }
        guard sessionGeneration == ownerGeneration,
              state == .starting || state == .recording else {
            return
        }
        await forceReset()
    }

    /// Starts the shared ASR pipeline for an input or Voice Revise purpose.
    ///
    /// Args:
    ///   purpose: Frozen behavior and mode for this recording session.
    ///   recognitionSetup: Frozen ASR settings for an already captured segment or its recovery.
    ///   preparedRecognition: Completed speech recognition that must not be uploaded again.
    ///   requestedAt: Time when the user requested recording, used for startup diagnostics.
    ///   autoStopOnSilence: Whether focus wakeup may end on the measured silence or face-absence fraction.
    ///   allowsFalseStartCancellation: Enables the short false-trigger timeout only for automatic wakeup.
    ///   initialAudioChunks: PCM chunks captured before an RMS focus trigger.
    ///   autoStopThresholdOverride: RMS threshold used by the trigger that started this recording.
    ///   externalAudioInput: Whether audio frames are supplied by an already-running capture stream.
    ///   selectionAskRequestContext: Frozen metadata for a Selection Ask follow-up.
    ///   onClaimed: Synchronous notification fired with the owning generation after
    ///     external-audio ownership is installed and before the first suspension.
    func startRecording(
        purpose: RecordingPurpose,
        recognitionSetup: BufferedASRSetup? = nil,
        preparedRecognition: BufferedASRResult? = nil,
        requestedAt: ContinuousClock.Instant? = nil,
        isAutomation: Bool = false,
        manualInput: Bool = false,
        autoStopOnSilence: Bool = false,
        allowsFalseStartCancellation: Bool = false,
        initialAudioChunks: [Data] = [],
        autoStopThresholdOverride: Float? = nil,
        externalAudioInput: Bool = false,
        focusWindowEndpoint: Bool = false,
        selectionAskRequestContext: SelectionAskRequestContext? = nil,
        allowsWeChatHotkeyPaste: Bool = false,
        onClaimed: (@Sendable (Int) -> Void)? = nil
    ) async {
        guard !Task.isCancelled else {
            if case .revise(let prepared) = purpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            }
            return
        }

        let recordingRequestStartedAt = requestedAt ?? ContinuousClock.now
        if state == .finishing || state == .injecting || state == .postProcessing || state == .recovering {
            NSLog("[Session] startRecording: blocked, current session still processing (state=%@)", String(describing: state))
            DebugFileLogger.log("startRecording blocked: still processing state=\(state)")
            if case .revise(let prepared) = purpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            }
            return
        }
        if state != .idle {
            NSLog("[Session] startRecording: forcing reset from state=%@", String(describing: state))
            DebugFileLogger.log("session forcing reset from state=\(state)")
            await forceReset()
        }

        guard !Task.isCancelled, state == .idle else {
            if case .revise(let prepared) = purpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            }
            return
        }

        // Claim the pipeline before the first suspension. Any producer from an
        // earlier session now fails its generation check, while cancellation can
        // reliably observe `.starting` and tear this attempt down.
        sessionGeneration &+= 1
        let myGeneration = sessionGeneration
        credentialAuthorizationGeneration = nil
        credentialAuthorizationFailure = nil
        credentialAuthorizationWaitingGeneration = nil
        credentialAuthorizationAudioOverflow = false
        pendingCredentialFailure = nil
        workerPresentationID = replayingRecording?.id ?? myGeneration
        if replayingRecording == nil { visiblePresentationID = workerPresentationID }
        deliveryTarget = replayingRecording?.target
        weChatHotkeyPasteTarget = nil
        requiresCapturedDeliveryTarget = replayingRecording != nil
        recordingAudioDeviceUID = replayingRecording == nil
            ? AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid : replayingRecording?.audioDeviceUID
        recordingEndTime = replayingRecording?.endedAt
        state = .starting
        hasReceivedASRText = false

        // Focus wakeup already owns a live capture stream. Install its pending
        // buffers before the first suspension so every frame after the trigger,
        // including speech during Keychain/config work, is retained.
        let audioBuffer = externalAudioInput
            ? (externalPendingAudioBuffer ?? AudioChunkBuffer())
            : AudioChunkBuffer()
        if externalAudioInput {
            usesExternalAudioInput = true
            externalFrameBuffer = ExternalAudioFrameBuffer()
            externalPendingAudioBuffer = audioBuffer
        } else {
            clearExternalAudioInputState()
        }
        var queuedInitialBytes = 0
        for chunk in initialAudioChunks {
            audioBuffer.append(chunk)
            externalFrameBuffer?.appendRecordedChunk(chunk)
            queuedInitialBytes += chunk.count
        }
        if !initialAudioChunks.isEmpty {
            DebugFileLogger.log(
                "focus wakeup: queued pre-roll chunks=\(initialAudioChunks.count) bytes=\(queuedInitialBytes)"
            )
        }
        speechDetected = externalAudioInput && !initialAudioChunks.isEmpty
        self.autoStopOnSilence = autoStopOnSilence
        self.allowsFalseStartCancellation = allowsFalseStartCancellation
        focusWindowOwner = externalAudioInput && focusWindowEndpoint && autoStopOnSilence ? myGeneration : nil
        pendingFocusEnd = nil
        recordingEndGate = autoStopOnSilence && focusWindowOwner == nil ? BufferedRecordingEndGate(
            policy: .freeze(autoStopEnabled: autoStopOnSilence, isAutomaticTrigger: externalAudioInput),
            configuration: Self.recordingEndGateConfiguration(triggerThreshold: autoStopThresholdOverride),
            hadSpeech: externalAudioInput && !initialAudioChunks.isEmpty
        ) : nil
        autoStopRMSWindow = []
        autoStopEffectiveThreshold = Self.autoStopEffectiveThreshold(
            triggerThreshold: autoStopThresholdOverride
        )
        autoStopLoggedSpeechSource = false
        autoStopRecordedSpeechProfile = false
        autoStopSpeechProfileCandidateRMS = 0

        // This is deliberately synchronous. Focus handoff may enqueue work onto
        // another executor, but it must not await this actor from inside the
        // callback because the claim has not reached its first suspension yet.
        onClaimed?(myGeneration)

        // Bind this dictation before correction learning or credential reads can suspend the actor.
        let asrContextTarget: ConcurrentRecordingTarget?
        let requestedProvider = recognitionSetup?.provider ?? KeychainService.selectedASRProvider
        if !manualInput, replayingRecording == nil, case .input(let mode) = purpose,
           mode.supportsOutputFormatting, ProperNounPromptReferences.needsASRContext(for: requestedProvider) {
            asrContextTarget = ConcurrentRecordingTarget.capture()
        } else {
            asrContextTarget = nil
        }
        guard !Task.isCancelled,
              sessionGeneration == myGeneration,
              state == .starting else {
            if case .revise(let prepared) = purpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            }
            if sessionGeneration == myGeneration, state != .idle {
                await forceReset()
            }
            return
        }

        self.isManualInput = manualInput
        self.recordingPurpose = purpose
        self.isAutomationTarget = isAutomation
        clipboardOutputPolicy = ClipboardOutputPolicy.current()
        completionIntent = .normal
        stoppedByMaxDuration = false
        // Determine the injection target fresh for every recording. Never inherit
        // the previous session's target: if Type4Me itself is frontmost (e.g. a URL
        // Scheme command activated the app), we deliberately clear the target rather
        // than reusing a stale one, so we can never re-activate and paste into the
        // wrong application. In that case the natural frontmost app at paste time
        // receives the text, guarded by the frontmost confirmation below.
        let frontmostApplication = replayingRecording?.target?.application
            ?? asrContextTarget?.application ?? FocusedInputResolver.currentApplication()
        if allowsWeChatHotkeyPaste, !requiresCapturedDeliveryTarget {
            weChatHotkeyPasteTarget = WeChatHotkeyPasteTarget.capture(in: frontmostApplication)
        }
        let isSelf = frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
        if isSelf {
            targetApplication = nil
            targetBundleId = nil
        } else {
            targetApplication = frontmostApplication
            targetBundleId = frontmostApplication?.bundleIdentifier
        }
        let provider: ASRProvider
        do {
            if let recognitionSetup {
                provider = recognitionSetup.provider
            } else {
                provider = manualInput
                    ? KeychainService.selectedASRProvider
                    : try KeychainService.validatedSelectedASRProvider()
            }
        } catch {
            emitRecognitionEvent(.error(error), ownerGeneration: myGeneration)
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            await failClaimedRecordingStart(purpose: purpose, ownerGeneration: myGeneration)
            return
        }
        activeProvider = provider
        sessionASRModelLabel = nil

        #if HAS_CLOUD_SUBSCRIPTION
        if provider == .cloud && !manualInput {
            let canUse = await CloudQuotaManager.shared.canUse()
            guard !Task.isCancelled,
                  sessionGeneration == myGeneration,
                  state == .starting else {
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
            if !canUse {
                SoundFeedback.playError()
                emitRecognitionEvent(.error(NSError(
                    domain: "mytype", code: -10,
                    userInfo: [NSLocalizedDescriptionKey: L("免费额度已用完", "Free quota exhausted")]
                )), ownerGeneration: myGeneration)
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
        }
        #endif

        historyLLMProvider = nil
        historyLLMModel = nil
        historyASRDurationSeconds = nil
        historyLLMDurationSeconds = nil
        historySnippetApplication = nil
        clearIntelliSenseSessionContext()
        clearTranslationSessionContext()
        intelliSenseGuardRejected = false

        switch purpose {
        case .input(let mode):
            let effectiveMode = manualInput ? mode : ASRProviderRegistry.resolvedMode(for: mode, provider: provider)
            if effectiveMode.executionKind != .selectionAsk {
                pendingSelectionAskRequestContext = nil
            } else if let selectionAskRequestContext {
                pendingSelectionAskRequestContext = selectionAskRequestContext
            } else if pendingSelectionAskRequestContext == nil {
                pendingSelectionAskRequestContext = SelectionAskRequestContext(
                    requestID: UUID(),
                    sessionID: nil,
                    turnID: nil,
                    selectedText: "",
                    overridesSelectedText: false,
                    conversationContext: "",
                    contextWasTruncated: false
                )
            }
            self.currentMode = effectiveMode

            if effectiveMode.id == ProcessingMode.translationModeId {
                let code = effectiveMode.translationTargetLanguageCode
                    ?? TranslationLanguage.english.rawValue
                guard let target = TranslationLanguage(rawValue: code) else {
                    SoundFeedback.playError()
                    emitRecognitionEvent(
                        .error(TranslationError.unsupportedTarget(code)),
                        ownerGeneration: myGeneration
                    )
                    emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                    await failClaimedRecordingStart(
                        purpose: purpose,
                        ownerGeneration: myGeneration
                    )
                    return
                }
                translationRequestContext = TranslationRequestContext(
                    generation: myGeneration,
                    target: target,
                    prompt: TranslationPromptBuilder.prompt(target: target)
                )
                DebugFileLogger.log(
                    "translation start target=\(target.rawValue) generation=\(myGeneration)"
                )
            }
            if effectiveMode.usesAutomaticInputContext
                || PostInjectionLearningCoordinator.supports(modeID: effectiveMode.id) {
                let settings = await IntelliSenseSettingsStore.shared.load()
                guard !Task.isCancelled,
                      sessionGeneration == myGeneration,
                      state == .starting else {
                    await failClaimedRecordingStart(
                        purpose: purpose,
                        ownerGeneration: myGeneration
                    )
                    return
                }
                let target = TargetApplicationContext(
                    processIdentifier: frontmostApplication?.processIdentifier,
                    bundleIdentifier: frontmostApplication?.bundleIdentifier,
                    displayName: frontmostApplication?.localizedName
                )
                intelliSenseSettings = settings
                intelliSenseTarget = target
                intelliSenseStartedModeID = effectiveMode.id
                // Interactive speech chooses its environment after ASR finishes.
                // Automation retains the context of its pinned destination.
                if isAutomation && effectiveMode.usesAutomaticInputContext {
                    intelliSenseContextTask = Task {
                        await IntelliSenseContextCapturer.captureBound(target: target, settings: settings)
                    }
                }
            }

        case .revise:
            pendingSelectionAskRequestContext = nil
        }

        guard !Task.isCancelled,
              sessionGeneration == myGeneration,
              state == .starting else {
            await failClaimedRecordingStart(
                purpose: purpose,
                ownerGeneration: myGeneration
            )
            return
        }

        // Capture prompt context beside credential loading and audio startup.
        // It is resolved only when a prompt or selection-aware action needs it.
        resetPromptContextCapture(for: purpose, generation: myGeneration)

        self.recordingStartTime = nil
        hasEmittedReadyForCurrentSession = false
        pendingLLMError = nil
        lastStreamingError = nil
        if manualInput {
            // Capture selection/clipboard while the original app still owns keyboard focus.
            currentTranscript = .empty
            currentConfig = nil
            uploadFailureFlag = nil
            await resolvePromptContextIfNeeded(generation: myGeneration)
            _ = await intelliSenseContextTask?.value
            guard sessionGeneration == myGeneration, state == .starting else { return }
            state = .recording
            return
        }

        if let preparedRecognition, let recognitionSetup, let recording = replayingRecording {
            // This remains speech input: snippets, correction learning, usage and history
            // must follow the same policies as the ordinary recording pipeline.
            currentTranscript = preparedRecognition.transcript
            currentConfig = nil
            uploadFailureFlag = nil
            recordingStartTime = recording.startedAt
            recordingEndTime = recording.endedAt
            speechDetected = recording.speechDetected
            hasReceivedASRText = !currentTranscript.displayText.isEmpty
            historyASRDurationSeconds = preparedRecognition.finishingSeconds
            sessionASRModelLabel = Self.asrModelLabel(for: provider, config: recognitionSetup.config)
            state = .finishing
            return
        }

        // A failed concurrent stream reuses its original provider and request settings.
        let config: any ASRProviderConfig

        if let recognitionSetup {
            config = recognitionSetup.config
        } else if provider == .sherpa {
            // Local providers: use default model directory if no saved config
            if let savedConfig = KeychainService.loadASRConfig(for: provider) {
                config = savedConfig
                NSLog("[Session] Loaded %@ config from file store", provider.rawValue)
            } else if let defaultConfig = SherpaASRConfig(credentials: ["modelDir": ModelManager.defaultModelsDir]) {
                config = defaultConfig
                NSLog("[Session] Using default model directory for %@", provider.rawValue)
            } else {
                NSLog("[Session] Failed to create default config for %@!", provider.rawValue)
                SoundFeedback.playError()
                emitRecognitionEvent(
                    .error(NSError(
                        domain: "mytype",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: L("本地模型未配置", "Local model not configured")]
                    )),
                    ownerGeneration: myGeneration
                )
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
            // Verify required models are downloaded
            if !ModelManager.shared.areRequiredModelsAvailable() {
                NSLog("[Session] Required local models not downloaded for %@", provider.rawValue)
                SoundFeedback.playError()
                emitRecognitionEvent(
                    .error(NSError(
                        domain: "mytype",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: L("请先下载识别模型", "Please download ASR models first")]
                    )),
                    ownerGeneration: myGeneration
                )
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
        } else {
            do {
                let savedConfig = try await readPrivateConfiguration(generation: myGeneration) {
                    try KeychainService.loadASRConfigForUse(for: provider)
                }
                guard !Task.isCancelled, sessionGeneration == myGeneration, state == .starting else { return }
                if let savedConfig {
                    config = savedConfig
                    NSLog("[Session] Loaded %@ credentials from secure store", provider.rawValue)
                } else if provider == .volcano,
                          let volcConfig = Self.volcanoConfigFromEnvironment(
                              ProcessInfo.processInfo.environment
                          ) {
                    // Env var fallback (volcano only, for dev convenience)
                    do {
                        try KeychainService.saveASRCredentials(
                            for: .volcano,
                            values: volcConfig.toCredentials()
                        )
                        NSLog("[Session] Loaded credentials from env vars and persisted to secure store")
                    } catch {
                        NSLog("[Session] WARNING: env var credentials loaded but failed to persist: %@", String(describing: error))
                    }
                    config = volcConfig
                } else {
                    NSLog("[Session] No ASR credentials found for provider=%@!", provider.rawValue)
                    SoundFeedback.playError()
                    emitRecognitionEvent(
                        .error(NSError(
                            domain: "mytype",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: L("未配置 API 凭证", "API credentials not configured")]
                        )),
                        ownerGeneration: myGeneration
                    )
                    emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                    await failClaimedRecordingStart(
                        purpose: purpose,
                        ownerGeneration: myGeneration
                    )
                    return
                }
            } catch let error as KeychainReadError {
                guard !Task.isCancelled, sessionGeneration == myGeneration, state == .starting else { return }
                NSLog(
                    "[Session] ASR credentials unavailable provider=%@: %@",
                    provider.rawValue,
                    String(describing: error)
                )
                SoundFeedback.playError()
                emitRecognitionEvent(.error(NSError(
                    domain: "mytype",
                    code: -4,
                    userInfo: [
                        NSLocalizedDescriptionKey: error.errorDescription
                            ?? L("无法读取 API 凭证", "Unable to read API credentials"),
                    ]
                )), ownerGeneration: myGeneration)
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            } catch {
                guard !Task.isCancelled, sessionGeneration == myGeneration, state == .starting else { return }
                NSLog(
                    "[Session] Unexpected credential read failure provider=%@: %@",
                    provider.rawValue,
                    String(describing: error)
                )
                SoundFeedback.playError()
                emitRecognitionEvent(.error(NSError(
                    domain: "mytype",
                    code: -5,
                    userInfo: [
                        NSLocalizedDescriptionKey: (error as? PrivateCredentialAccessError)?.errorDescription
                            ?? L("无法读取 API 凭证", "Unable to read API credentials"),
                    ]
                )), ownerGeneration: myGeneration)
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
        }

        guard !Task.isCancelled, sessionGeneration == myGeneration, state == .starting else { return }
        self.currentConfig = config
        sessionASRModelLabel = Self.asrModelLabel(for: provider, config: config)

        guard let client = ASRProviderRegistry.createSessionClient(
            for: provider, config: config, resources: recognitionResources
        ) else {
            NSLog("[Session] No client implementation for provider=%@", provider.rawValue)
            SoundFeedback.playError()
            emitRecognitionEvent(
                .error(NSError(
                    domain: "mytype",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: L("\(provider.displayName) 暂不支持", "\(provider.displayName) not yet supported")]
                )),
                ownerGeneration: myGeneration
            )
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            await failClaimedRecordingStart(
                purpose: purpose,
                ownerGeneration: myGeneration
            )
            return
        }
        self.asrClient = client

        // Load hotwords
        let hotwords = HotwordStorage.loadEffective()
        let biasSettings = ASRBiasSettingsStorage.load()
        let requestOptions = recognitionSetup?.options ?? ASRRequestOptions(
            enablePunc: true,
            hotwords: hotwords,
            boostingTableID: biasSettings.boostingTableID,
            bypassProxy: ProxyBypassMode.current.bypassASR
        )

        // Freeze contextual hotwords once so live recognition and recovery use the same evidence.
        let localOptionsTask: Task<ASRRequestOptions, Never>?
        if requestOptions.doubaoOfflineContext == nil, currentMode.supportsOutputFormatting, let asrContextTarget {
            localOptionsTask = Task { await asrContextTarget.asrOptions(from: requestOptions, provider: provider) }
        } else if provider == .doubaoOffline || recognitionSetup != nil {
            localOptionsTask = Task { requestOptions }
        } else {
            localOptionsTask = nil
        }
        asrRequestOptionsTask = localOptionsTask

        // Reset text state and clean up previous pipeline
        currentTranscript = .empty
        await finishAudioChunkPipeline(timeout: .milliseconds(100))
        guard !Task.isCancelled,
              sessionGeneration == myGeneration,
              state == .starting else {
            DebugFileLogger.log("startRecording: zombie detected after pipeline cleanup, bailing")
            if sessionGeneration == myGeneration, state != .idle {
                await forceReset()
            }
            return
        }

        // ── Phase 1: Start recording immediately (before ASR connects) ──
        // Audio chunks are buffered while WebSocket handshake is in progress.
        // This eliminates the ~1s perceived latency from connect().

        if externalAudioInput {
            DebugFileLogger.log(
                "audio engine external input attached "
                    + "requestToReady=\(ContinuousClock.now - recordingRequestStartedAt)"
            )
        } else {
            let levelHandler = self.onAudioLevel
            let speechGraceMs = SoundFeedback.startSoundDurationMs()
            let speechGraceEnd = ContinuousClock.now + .milliseconds(speechGraceMs)
            audioEngine.onAudioLevel = { [weak self] level in
                if level > RecognitionSession.speechLevelThreshold,
                   ContinuousClock.now >= speechGraceEnd {
                    Task { await self?.markSpeechDetected() }
                }
                levelHandler?(level)
            }

            audioEngine.onAudioChunk = { [weak self] data in
                guard self != nil else { return }
                audioBuffer.append(data)
            }
            audioEngine.onAudioFrame = { [weak self] data in
                Task { await self?.handleAutoStopAudioFrame(data, expectedGeneration: myGeneration) }
            }
            audioEngine.onCaptureFailure = { [weak self] error in
                Task { await self?.captureInputDidFail(error, expectedGeneration: myGeneration) }
            }

            do {
                guard !Task.isCancelled,
                      sessionGeneration == myGeneration,
                      state == .starting else {
                    await forceReset()
                    return
                }
                let captureResolution = AudioInputDevicePreferenceStore.cachedCaptureResolution()
                let selectedDeviceUID: String?
                switch captureResolution {
                case .explicitDevice(let uid):
                    selectedDeviceUID = uid
                case .systemDefault:
                    selectedDeviceUID = nil
                case .unavailable:
                    throw AudioCaptureError.preferredInputDeviceUnavailable
                }
                if replayingRecording == nil {
                    recordingAudioDeviceUID = selectedDeviceUID ?? AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
                }
                let preferenceMode = AudioInputDevicePreferenceStore.mode().rawValue
                let priorityUIDs = AudioInputDevicePreferenceStore.priorityEntries().map(\.uid).joined(separator: ",")
                audioEngine.selectedDeviceUID = selectedDeviceUID
                DebugFileLogger.log(
                    "audio input selected uid=\(selectedDeviceUID ?? "system-default") " +
                    "mode=\(preferenceMode) priority=[\(priorityUIDs)]"
                )
                let audioEngineStartAt = ContinuousClock.now
                try audioEngine.start()
                NSLog("[Session] Audio engine started OK")
                let audioReadyAt = ContinuousClock.now
                DebugFileLogger.log(
                    "audio engine started OK "
                        + "requestToReady=\(audioReadyAt - recordingRequestStartedAt) "
                        + "engineStart=\(audioReadyAt - audioEngineStartAt)"
                )
            } catch {
                NSLog("[Session] Audio engine start FAILED: %@", String(describing: error))
                DebugFileLogger.log("audio engine start failed: \(String(describing: error))")
                SoundFeedback.playError()
                emitRecognitionEvent(.error(error), ownerGeneration: myGeneration)
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
                await failClaimedRecordingStart(
                    purpose: purpose,
                    ownerGeneration: myGeneration
                )
                return
            }
        }

        state = .recording
        markReadyIfNeeded(ownerGeneration: myGeneration)
        DebugFileLogger.log("session entered recording state (buffering, ASR connecting)")

        // Volume lowered in the app .ready handler

        // ── Phase 2: Connect ASR (audio is already recording) ──

        do {
            var options = requestOptions
            if let localOptionsTask {
                options = await localOptionsTask.value
                try Task.checkCancellation()
                guard sessionGeneration == myGeneration, state == .recording else { return }
            }
            DebugFileLogger.log("ASR connecting provider=\(provider.rawValue)")
            try await client.connect(config: config, options: options)
            NSLog(
                "[Session] ASR connected OK (streaming, hotwords=%d, history=%d)",
                hotwords.count,
                requestOptions.contextHistoryLength
            )
            DebugFileLogger.log("ASR connected OK provider=\(provider.rawValue)")
        } catch {
            // stopRecording() may intentionally disconnect the recognizer while
            // connect() is suspended. That cancellation belongs to the stopped
            // (or superseded) session and must not surface as an ASR failure.
            guard !Task.isCancelled,
                  Self.shouldReportASRConnectFailure(
                      expectedGeneration: myGeneration,
                      currentGeneration: sessionGeneration,
                      state: state
                  ) else {
                DebugFileLogger.log(
                    "ASR connect ended after session stopped "
                        + "provider=\(provider.rawValue) gen=\(myGeneration) "
                        + "current=\(sessionGeneration) state=\(state) "
                        + "error=\(String(describing: error))"
                )
                await client.disconnect()
                // `.finishing` means an early stop has taken ownership and may
                // be retrying the startup buffer through batch fallback. Do not
                // invalidate that stop merely because disconnect interrupted
                // this still-pending connect().
                if Self.shouldResetAfterInterruptedConnect(
                    ownerGeneration: myGeneration,
                    activeGeneration: sessionGeneration,
                    state: state
                ) {
                    await forceReset()
                }
                return
            }
            NSLog("[Session] ASR connect FAILED provider=%@ error=%@", provider.rawValue, String(describing: error))
            DebugFileLogger.log("ASR connect failed provider=\(provider.rawValue): \(String(describing: error))")
            SoundFeedback.playError()
            if !usesExternalAudioInput {
                audioEngine.stop()
            }
            audioEngine.onAudioChunk = nil
            audioEngine.onAudioFrame = nil
            audioEngine.onAudioLevel = nil
            clearExternalAudioInputState()
            hasEmittedReadyForCurrentSession = false
            emitRecognitionEvent(.error(error), ownerGeneration: myGeneration)
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            restoreVolumeUnlessBufferedCapture()
            await failClaimedRecordingStart(
                purpose: purpose,
                ownerGeneration: myGeneration
            )
            return
        }

        // Bail out if session was superseded or user stopped while we were connecting
        guard !Task.isCancelled,
              sessionGeneration == myGeneration,
              state == .recording else {
            DebugFileLogger.log("startRecording: zombie or state change after connect (gen=\(myGeneration) current=\(sessionGeneration) state=\(state)), bailing")
            await client.disconnect()
            return
        }

        // ── Phase 3: Flush buffer → switch to live pipeline ──

        let events = await client.events
        guard !Task.isCancelled,
              sessionGeneration == myGeneration,
              state == .recording else {
            await client.disconnect()
            return
        }
        let expectedGeneration = myGeneration
        eventConsumptionTask = Task { [weak self] in
            for await event in events {
                guard let self else { break }
                await self.handleASREvent(event, expectedGeneration: expectedGeneration)
                if case .completed = event { break }
            }
        }

        let chunkContinuation = setupAudioChunkPipeline()

        // Flush all chunks buffered during connect
        let bufferedChunks = audioBuffer.drain()
        for chunk in bufferedChunks {
            chunkContinuation.yield(chunk)
        }

        // Switch callback from buffer to live pipeline
        var chunkCount = bufferedChunks.count
        let failureFlag = self.uploadFailureFlag
        if usesExternalAudioInput {
            externalPendingAudioBuffer = nil
        } else {
            audioEngine.onAudioChunk = { data in
                if failureFlag?.failed == true { return }
                chunkCount += 1
                chunkContinuation.yield(data)
            }
        }

        // Catch any chunks that arrived between drain and callback switch
        for chunk in audioBuffer.drain() {
            chunkContinuation.yield(chunk)
        }

        DebugFileLogger.log("ASR pipeline live, flushed \(bufferedChunks.count) buffered chunks")

        if let reason = pendingFocusEnd, focusWindowOwner == myGeneration {
            pendingFocusEnd = nil
            await finishFocusWindow(expectedGeneration: myGeneration, reason: reason)
            return
        }

        // Pre-warm LLM connection for modes with post-processing
        if !currentMode.prompt.isEmpty {
            let runtime = await resolveLLMRuntime(allowsAuthorization: false)
            guard !Task.isCancelled,
                  sessionGeneration == myGeneration,
                  state == .recording else {
                return
            }
            if let runtime {
                Task { await runtime.client.warmUp(baseURL: runtime.config.baseURL) }
            }
        }

        // Safety: auto-stop after maxRecordingDuration to prevent unbounded memory use
        maxDurationTask?.cancel()
        asrCleanupTask?.cancel()
        asrCleanupTask = nil
        asrCleanupGeneration = nil
        let recordingLimit = ASRProviderRegistry.recordingDurationLimit(for: activeProvider, config: currentConfig)
        let stopDelay = ASRProviderRegistry.recordingStopDelay(
            for: activeProvider, config: currentConfig,
            elapsed: recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
        )
        maxDurationTask = Task { [weak self, recordingLimit, stopDelay, expectedGeneration] in
            try? await Task.sleep(for: .seconds(stopDelay))
            guard let self, !Task.isCancelled else { return }
            await self.autoStopIfRecording(
                limit: recordingLimit,
                expectedGeneration: expectedGeneration
            )
        }
        if autoStopOnSilence && allowsFalseStartCancellation {
            scheduleAutoStopFalseStart(expectedGeneration: expectedGeneration)
        }

    }

    /// Auto-stop triggered by max recording duration timer.
    /// Stops only the session that installed the maximum-duration timer.
    ///
    /// Args:
    ///   limit: Duration limit that elapsed, used for diagnostics.
    ///   expectedGeneration: Session generation captured when the timer started.
    private func autoStopIfRecording(limit: TimeInterval, expectedGeneration: Int) async {
        guard sessionGeneration == expectedGeneration, state == .recording else { return }
        DebugFileLogger.log("max recording duration reached (\(limit)s), auto-stopping")
        stoppedByMaxDuration = true
        await stopRecording(expectedGeneration: expectedGeneration)
    }


    private func clearASRCleanupTask(generation: Int) {
        if asrCleanupGeneration == generation {
            asrCleanupTask = nil
            asrCleanupGeneration = nil
        }
    }

    /// Whether the current session was auto-stopped by max duration limit.
    private(set) var stoppedByMaxDuration = false

    /// Switches the processing mode while preserving ownership for a later stop.
    ///
    /// Args:
    ///   mode: Processing mode that should own the current session result.
    ///
    /// Returns:
    ///   The generation captured before any suspension. Pass this value to
    ///   `stopRecording(expectedGeneration:)` so a delayed cross-mode task cannot
    ///   stop a newer recording.
    @discardableResult
    func switchMode(to mode: ProcessingMode) async -> Int {
        if let id = bufferedRecordings.snapshot().activeID {
            if Self.supportsBufferedRecording(mode) { bufferedRecordings.switchActiveMode(to: mode) }
            return id
        }
        let ownerGeneration = sessionGeneration
        let resolved = ASRProviderRegistry.resolvedMode(for: mode, provider: activeProvider)
        let previousModeID = currentMode.id
        let contextStartedModeID = intelliSenseStartedModeID ?? previousModeID
        let previousSettings = intelliSenseSettings
        if !resolved.usesAutomaticInputContext {
            clearIntelliSenseSessionContext()
            if PostInjectionLearningCoordinator.supports(modeID: resolved.id) {
                let settings: IntelliSenseSettings
                if let previousSettings {
                    settings = previousSettings
                } else {
                    settings = await IntelliSenseSettingsStore.shared.load()
                    guard sessionGeneration == ownerGeneration else { return ownerGeneration }
                }
                // Raw dictation shares the privacy/learning policy without retaining
                // a generation-time field snapshot or initiating a context read.
                intelliSenseSettings = settings
                intelliSenseStartedModeID = resolved.id
                intelliSenseTarget = TargetApplicationContext(
                    processIdentifier: targetApplication?.processIdentifier,
                    bundleIdentifier: targetApplication?.bundleIdentifier,
                    displayName: targetApplication?.localizedName
                )
            }
        } else if !currentMode.usesAutomaticInputContext {
            let settings: IntelliSenseSettings
            if let previousSettings {
                settings = previousSettings
            } else {
                settings = await IntelliSenseSettingsStore.shared.load()
            }
            guard sessionGeneration == ownerGeneration else {
                DebugFileLogger.log(
                    "switchMode: stale owner ignored owner=\(ownerGeneration) active=\(sessionGeneration)"
                )
                return ownerGeneration
            }
            intelliSenseSettings = settings
            intelliSenseTarget = TargetApplicationContext(
                processIdentifier: targetApplication?.processIdentifier,
                bundleIdentifier: targetApplication?.bundleIdentifier,
                displayName: targetApplication?.localizedName
            )
            if isAutomationTarget, let target = intelliSenseTarget {
                intelliSenseContextTask = Task {
                    await IntelliSenseContextCapturer.captureBound(target: target, settings: settings)
                }
            }
        }
        if resolved.usesAutomaticInputContext {
            intelliSenseStartedModeID = contextStartedModeID
            // Crossing into Intelli Sense still cannot start expression learning,
            // but all text-generation modes share the same automatic context capture.
            intelliSenseCrossModeFallback = resolved.id == ProcessingMode.intelliSenseId
                && contextStartedModeID != ProcessingMode.intelliSenseId
            if previousModeID != resolved.id {
                intelliSenseRequestContext = nil
                intelliSenseInputBinding = nil
                intelliSenseLastProcessingResult = nil
                intelliSenseGuardRejected = false
            }
        }
        if previousModeID != ProcessingMode.translationModeId,
           resolved.id == ProcessingMode.translationModeId {
            let code = resolved.translationTargetLanguageCode ?? TranslationLanguage.english.rawValue
            if let target = TranslationLanguage(rawValue: code) {
                translationRequestContext = TranslationRequestContext(
                    generation: ownerGeneration,
                    target: target,
                    prompt: TranslationPromptBuilder.prompt(target: target)
                )
            } else {
                translationRequestContext = nil
            }
        } else if previousModeID == ProcessingMode.translationModeId,
                  resolved.id != ProcessingMode.translationModeId {
            clearTranslationSessionContext()
        }
        currentMode = resolved
        schedulePromptContextCaptureIfNeeded(
            for: resolved,
            generation: ownerGeneration
        )
        return ownerGeneration
    }

    /// Feeds one externally captured PCM frame into the active recognition session.
    ///
    /// Args:
    ///   data: PCM16 little-endian audio bytes captured by an external monitor stream.
    ///   expectedGeneration: Session generation that claimed this external stream.
    func acceptExternalAudioFrame(
        _ data: Data,
        expectedGeneration: Int
    ) async {
        if bufferedRecordings.snapshot().activeID == expectedGeneration {
            let rms = Self.rms16(data)
            let outcome = bufferedRecordings.append(data, to: expectedGeneration, speechDetected: rms >= Self.autoStopMinRMSThreshold)
            if case .accepted = outcome { bufferedRecognizers[expectedGeneration]?.append(data) }
            if case .stopRequired = outcome { bufferedRecognizers[expectedGeneration]?.requireReplay() }
            let decibels = 20 * log10(max(rms / Float(Int16.max), 1e-7))
            onAudioLevel?(max(0, min(1, (decibels + 50) / 50)))
            if case .stopRequired = outcome {
                autoStopBufferedCapture(id: expectedGeneration)
            } else {
                evaluateBufferedEnd(data, id: expectedGeneration)
            }
            return
        }
        guard expectedGeneration == sessionGeneration,
              usesExternalAudioInput,
              state == .starting || state == .recording,
              let frameBuffer = externalFrameBuffer else {
            return
        }

        if credentialAuthorizationWaitingGeneration == expectedGeneration {
            let maximum = bufferedRecordings.configuration.maximumSegmentBytes
            let buffered = frameBuffer.recordedAudio().count
            guard buffered <= maximum, data.count <= maximum - buffered else {
                credentialAuthorizationAudioOverflow = true
                return
            }
        }
        let chunks = frameBuffer.appendFrame(data)
        if Self.rms16(data) >= max(autoStopEffectiveThreshold, Self.autoStopMinRMSThreshold) {
            markSpeechDetected()
        }

        if !chunks.isEmpty {
            if let continuation = audioChunkContinuation {
                for chunk in chunks {
                    continuation.yield(chunk)
                }
            } else {
                let buffer = externalPendingAudioBuffer ?? AudioChunkBuffer()
                for chunk in chunks {
                    buffer.append(chunk)
                }
                externalPendingAudioBuffer = buffer
            }
        }

        guard state == .recording else { return }
        await handleAutoStopAudioFrame(data, expectedGeneration: sessionGeneration)
    }

    // MARK: - Stop

    /// Rejects a failed external microphone only for the segment that claimed its stream.
    ///
    /// Args:
    ///   error: Terminal failure reported by the Focus capture owner.
    ///   expectedGeneration: Session generation or buffered capture ID that owns this audio.
    func externalAudioInputDidFail(_ error: AudioCaptureError, expectedGeneration: Int) async {
        if bufferedRecordings.snapshot().activeID == expectedGeneration {
            bufferedCaptureInputDidFail(error, id: expectedGeneration)
            return
        }
        guard usesExternalAudioInput else { return }
        await captureInputDidFail(error, expectedGeneration: expectedGeneration)
    }

    /// Cancels the failed recording without allowing a delayed failure to cancel its replacement.
    ///
    /// Args:
    ///   error: Terminal failure from the capture graph owned by this generation.
    ///   expectedGeneration: Session owner frozen when capture callbacks were installed.
    private func captureInputDidFail(_ error: AudioCaptureError, expectedGeneration: Int) async {
        guard sessionGeneration == expectedGeneration, state == .starting || state == .recording else { return }
        DebugFileLogger.log("companion capture unavailable; cancelling owner=\(expectedGeneration)")
        emitRecognitionEvent(.error(error), ownerGeneration: expectedGeneration)
        emitRecognitionEvent(.completed, ownerGeneration: expectedGeneration)
        await failClaimedRecordingStart(purpose: recordingPurpose, ownerGeneration: expectedGeneration)
    }

    /// Releases only live microphone ownership before the app changes its physical input.
    /// Previously sealed audio, replay, typed input, and ongoing processing retain their owners.
    ///
    /// Returns:
    ///   True when an active hardware or external capture was cancelled.
    func cancelLiveCaptureForInputChange() async -> Bool {
        guard !Task.isCancelled else { return false }
        if let id = bufferedRecordings.snapshot().activeID {
            return cancelLiveBufferedCapture(id: id)
        }
        guard !isManualInput, replayingRecording == nil,
              state == .starting || state == .recording else { return false }
        let owner = sessionGeneration
        await failClaimedRecordingStart(purpose: recordingPurpose, ownerGeneration: owner)
        return true
    }

    /// Cancel an in-progress recording: tear down all resources without injecting any text.
    func cancelRecording() async {
        if cancelVisibleBufferedRecording() { return }
        guard state == .recording || state == .starting else {
            logger.warning("cancelRecording called but state is \(String(describing: self.state))")
            return
        }
        DebugFileLogger.log("cancelRecording: discarding session from state=\(state)")
        restoreVolumeUnlessBufferedCapture()
        await forceReset()
    }

    /// Cancels the current session from any non-idle pipeline phase.
    ///
    /// Use this for user-initiated hard cancellation, such as Escape, where the
    /// intended behavior is to discard the session rather than finish ASR,
    /// clipboard injection, or LLM post-processing.
    func cancelCurrentSession() async {
        if cancelVisibleBufferedRecording() { return }
        guard state != .idle else {
            DebugFileLogger.log("cancelCurrentSession: ignored because state is idle")
            return
        }
        DebugFileLogger.log("cancelCurrentSession: discarding session from state=\(state)")
        completionIntent = .cancelled
        restoreVolumeUnlessBufferedCapture()
        await forceReset()
    }

    /// Marks the result as cancelled and stops any pending desktop-agent opening.
    ///
    /// Recognition and history still proceed according to the frozen clipboard policy.
    ///
    /// Returns:
    ///   Nothing. Records the cancellation intent and cancels the owned routing task.
    func abortInjection() {
        if cancelVisibleBufferedRecording() { return }
        completionIntent = .cancelled
        agentRouterTask?.cancel()
        DebugFileLogger.log(
            "abortInjection: policy=\(clipboardOutputPolicy.rawValue) "
                + "processesCancelled=\(clipboardOutputPolicy.processesCancelledResult)"
        )
    }

    /// Cancels the visible input and stops its capture as one actor-owned operation.
    ///
    /// Buffered cancellation never falls through to stopping the older replay worker.
    func abortAndStopRecording() async {
        if cancelVisibleBufferedRecording() { return }
        let owner = sessionGeneration
        abortInjection()
        await stopRecording(expectedGeneration: owner)
    }

    /// Raw transcript and never-copy cancellation still wait for final ASR,
    /// but they have no LLM phase. The UI can hide the processing indicator
    /// while that non-interactive finalization completes.
    func cancellationHidesProcessingUI() -> Bool {
        if visiblePresentationID != workerPresentationID { return true }
        return usesClipboardOutputPolicy && !clipboardOutputPolicy.processesCancelledResult
    }

    /// Parse a Mac Action LLM reply for a `<tool_call>{...}</tool_call>`, dispatch
    /// the action via `ActionRegistry`, and return both the user-facing message
    /// and a status. The floating bar uses the status to pick an icon/color
    /// (✓ green / ✗ red / ? amber).
    private func dispatchMacAction(llmReply: String) async -> (message: String, status: MacActionResultStatus) {
        guard let toolCall = ToolCallParser.parse(llmReply) else {
            DebugFileLogger.log("macAction: no tool_call in LLM reply: \(llmReply.prefix(120))")
            return (L("未匹配到操作", "No matching action"), .unsure)
        }
        DebugFileLogger.log("macAction: dispatching \(toolCall.name) args=\(toolCall.arguments)")
        let actionContext = MacActionContext(selectedText: promptContext.selectedText)
        guard let result = await ActionRegistry.dispatch(
            name: toolCall.name,
            args: toolCall.arguments,
            context: actionContext
        ) else {
            DebugFileLogger.log("macAction: unknown action name \(toolCall.name)")
            return (L("未知操作：\(toolCall.name)", "Unknown action: \(toolCall.name)"), .failure)
        }
        if result.success {
            DebugFileLogger.log("macAction: success \(toolCall.name): \(result.displayMessage)")
            return (result.displayMessage, .success)
        } else {
            DebugFileLogger.log("macAction: failed \(toolCall.name): \(result.errorMessage ?? "")")
            return (result.errorMessage ?? L("操作失败", "Action failed"), .failure)
        }
    }

    /// Persist history, emit floating-bar event + `.completed`, and reset
    /// session state — the post-LLM finishing path used when Mac Action mode
    /// dispatched (or attempted to dispatch) an action. This deliberately skips
    /// the text-injection block that the normal post-LLM path runs.
    private func completeMacAction(
        message: String,
        status: MacActionResultStatus,
        rawText: String,
        recordingStartTime: Date?,
        activeProvider: ASRProvider,
        myGeneration: Int
    ) async {
        let recordId = UUID().uuidString
        let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
        let historyStatus: String = {
            switch status {
            case .success: return "action_success"
            case .failure: return "action_failed"
            case .unsure:  return "action_unmatched"
            }
        }()
        await historyStore.insert(HistoryRecord(
            id: recordId,
            createdAt: Date(),
            durationSeconds: duration,
            rawText: rawText,
            processingMode: currentMode.name,
            processedText: message,
            finalText: message,
            status: historyStatus,
            characterCount: message.count,
            asrProvider: isManualInput ? "manual" : activeProvider.displayName,
            asrModel: isManualInput ? nil : currentASRModelLabel(for: activeProvider),
            llmProvider: historyLLMProvider,
            llmModel: historyLLMModel,
            asrDurationSeconds: historyASRDurationSeconds,
            llmDurationSeconds: historyLLMDurationSeconds,
            postSnippetText: historySnippetApplication?.text,
            appliedSnippets: historySnippetApplication?.appliedRules
        ))

        guard sessionGeneration == myGeneration, state != .idle else { return }
        emitRecognitionEvent(
            .macActionResult(message: message, status: status),
            ownerGeneration: myGeneration
        )
        emitRecognitionEvent(.completed, ownerGeneration: myGeneration)

        if sessionGeneration == myGeneration, state != .idle {
            state = .idle
            hasEmittedReadyForCurrentSession = false
            currentTranscript = .empty
            if !isManualInput { warmUpASRConnection() }
        }
        resetSessionLLMState()
        restoreVolumeUnlessBufferedCapture()
    }

    private func completeSelectionAsk(
        questionText: String,
        recordingStartTime: Date?,
        activeProvider: ASRProvider,
        myGeneration: Int
    ) async {
        await resolvePromptContextIfNeeded(generation: myGeneration)
        guard sessionGeneration == myGeneration else { return }

        let question = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestContext = pendingSelectionAskRequestContext ?? SelectionAskRequestContext(
            requestID: UUID(),
            sessionID: nil,
            turnID: nil,
            selectedText: "",
            overridesSelectedText: false,
            conversationContext: "",
            contextWasTruncated: false
        )
        pendingSelectionAskRequestContext = nil
        let capturedContextText = SelectionAskPromptBuilder.contextText(from: promptContext)
        let contextText = requestContext.overridesSelectedText
            ? requestContext.selectedText
            : capturedContextText
        let contextSource: SelectionAskPromptBuilder.ContextSource = contextText.isEmpty ? .none : .selection
        let conversationContext = requestContext.conversationContext
        let requestID = requestContext.requestID

        guard !question.isEmpty else {
            emitRecognitionEvent(
                .selectionAskStarted(
                    requestID: requestID,
                    question: "",
                    selectedText: contextText,
                    contextWasTruncated: false
                ),
                ownerGeneration: myGeneration
            )
            emitRecognitionEvent(
                .selectionAskAnswerFailed(
                    requestID: requestID,
                    message: L("没有识别到问题，请重试。", "No question was recognized. Please try again.")
                ),
                ownerGeneration: myGeneration
            )
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            finishSelectionAskSession(myGeneration: myGeneration)
            return
        }

        let resolvedRuntime = await resolveLLMRuntime()
        guard sessionGeneration == myGeneration, state != .idle else { return }
        guard let runtime = resolvedRuntime else {
            emitRecognitionEvent(
                .selectionAskStarted(
                    requestID: requestID,
                    question: question,
                    selectedText: contextText,
                    contextWasTruncated: false
                ),
                ownerGeneration: myGeneration
            )
            emitRecognitionEvent(
                .selectionAskAnswerFailed(
                    requestID: requestID,
                    message: L("请先在设置中配置 LLM。", "Please configure an LLM provider in Settings first.")
                ),
                ownerGeneration: myGeneration
            )
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            finishSelectionAskSession(myGeneration: myGeneration)
            return
        }

        let fittedRequest = AskAnythingContextBuilder.fitRequest(
            selectedText: contextText,
            conversationText: conversationContext,
            currentQuestion: question,
            promptTemplateCharacters: currentMode.prompt.count
        )
        state = .postProcessing
        emitRecognitionEvent(
            .selectionAskStarted(
                requestID: requestID,
                question: question,
                selectedText: contextText,
                contextWasTruncated: requestContext.contextWasTruncated || fittedRequest.wasTruncated
            ),
            ownerGeneration: myGeneration
        )

        let llmConfig = runtime.config
        let client = runtime.client
        let effectiveContext = PromptContext(selectedText: fittedRequest.selectedText, clipboardText: "")
        let prompt = SelectionAskPromptBuilder.requestText(
            mode: currentMode,
            context: effectiveContext,
            question: question,
            conversationContext: fittedRequest.conversationText
        )
        DebugFileLogger.log(
            "selectionAsk LLM request requestID=\(requestID.uuidString) "
                + "provider=\(KeychainService.selectedLLMProvider.rawValue) "
                + "model=\(llmConfig.model) contextSource=\(contextSource.rawValue) "
                + "questionChars=\(question.count) contextChars=\(fittedRequest.selectedText.count) "
                + "conversationChars=\(fittedRequest.conversationText.count) "
                + "contextTruncated=\(requestContext.contextWasTruncated || fittedRequest.wasTruncated)"
        )
        do {
            _ = try await client.processStreaming(
                text: prompt,
                prompt: "{text}",
                config: llmConfig,
                inputBoundary: .inline,
                invocationContext: LLMInvocationContext(featureSource: .askAnything)
            ) { [weak self] delta in
                await self?.emitSelectionAskDelta(
                    delta,
                    requestID: requestID,
                    ownerGeneration: myGeneration
                )
            }
            guard sessionGeneration == myGeneration, state != .idle else { return }
            emitRecognitionEvent(
                .selectionAskAnswerCompleted(requestID: requestID),
                ownerGeneration: myGeneration
            )
        } catch {
            guard sessionGeneration == myGeneration, state != .idle else { return }
            emitRecognitionEvent(
                .selectionAskAnswerFailed(
                    requestID: requestID,
                    message: userFacingLLMError(error)
                ),
                ownerGeneration: myGeneration
            )
        }

        emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
        finishSelectionAskSession(myGeneration: myGeneration)
    }

    /// Emits one Selection Ask delta for the session that owns its LLM stream.
    ///
    /// Args:
    ///   delta: Incremental answer text.
    ///   requestID: Selection Ask request receiving the delta.
    ///   ownerGeneration: Session generation that started the LLM stream.
    private func emitSelectionAskDelta(
        _ delta: String,
        requestID: UUID,
        ownerGeneration: Int
    ) {
        guard !delta.isEmpty else { return }
        emitRecognitionEvent(
            .selectionAskAnswerDelta(requestID: requestID, delta: delta),
            ownerGeneration: ownerGeneration
        )
    }

    private func finishSelectionAskSession(myGeneration: Int) {
        if sessionGeneration == myGeneration, state != .idle {
            state = .idle
            hasEmittedReadyForCurrentSession = false
            currentTranscript = .empty
            if !isManualInput { warmUpASRConnection() }
        }
        resetSessionLLMState()
        restoreVolumeUnlessBufferedCapture()
    }

    private func userFacingLLMError(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return error.localizedDescription
    }

    /// Captures the generation that currently owns a stoppable recording.
    ///
    /// Returns:
    ///   The active recording generation, or `nil` once the session has moved to
    ///   startup, finishing, processing, recovery, reset, or idle.
    func activeRecordingGenerationForStop() -> Int? {
        if let id = bufferedRecordings.snapshot().activeID { return id }
        guard state == .recording else { return nil }
        return sessionGeneration
    }

    /// Stops the active recording only when the caller still owns its generation.
    ///
    /// Args:
    ///   expectedGeneration: Optional generation captured by a delayed producer.
    ///     Passing `nil` preserves the direct user-action behavior.
    func stopRecording(expectedGeneration: Int? = nil) async {
        if let id = bufferedRecordings.snapshot().activeID,
           expectedGeneration == nil || expectedGeneration == id {
            finishBufferedCapture(id: id)
            return
        }
        guard !isManualInput else { return }
        let myGeneration = sessionGeneration
        guard expectedGeneration == nil || expectedGeneration == myGeneration else {
            DebugFileLogger.log(
                "stopRecording: stale owner ignored expected=\(expectedGeneration ?? -1) "
                    + "active=\(myGeneration)"
            )
            return
        }
        guard state == .recording else {
            logger.warning("stopRecording called but state is \(String(describing: self.state))")
            return
        }

        // Set state BEFORE any await to prevent a second stop from
        // slipping through the guard during the suspension point.
        state = .finishing
        recordingEndTime = replayingRecording?.endedAt ?? Date()
        if let translationContext = translationRequestContext,
           currentMode.id == ProcessingMode.translationModeId {
            emitRecognitionEvent(
                .processingLabelOverride(L(
                    "正在翻译为\(translationContext.target.displayName)…",
                    "Translating to \(translationContext.target.displayName)…"
                )),
                ownerGeneration: myGeneration
            )
        }
        maxDurationTask?.cancel()
        maxDurationTask = nil

        let stopT0 = ContinuousClock.now
        let asrFinishingStartedAt = Date()
        restoreVolumeUnlessBufferedCapture()
        if replayingRecording == nil {
            #if DEBUG
            // Scripted stop fixtures never own a real audio device or audible feedback.
            if recordedAudioForTesting == nil, !bypassBufferedHardwareForTesting { SoundFeedback.playStop() }
            #else
            SoundFeedback.playStop()
            #endif
        }

        // Stop only the capture stream owned by this session. Focus wakeup feeds
        // external frames from its long-lived monitor, so stopping here would
        // recreate the Bluetooth/CoreAudio start-stop race.
        let shouldUseStartupAudioFallback = Self.shouldUseStartupAudioFallback(
            speechDetected: speechDetected,
            streamingPipelineReady: audioChunkContinuation != nil
        )
        if usesExternalAudioInput {
            if let tailChunk = externalFrameBuffer?.flushPartialChunk() {
                audioChunkContinuation?.yield(tailChunk)
                DebugFileLogger.log("stop: external audio tail flushed \(tailChunk.count)B")
            }
        } else {
            audioEngine.stop()
            audioEngine.onAudioChunk = nil
        }
        if replayingRecording == nil, !requiresCapturedDeliveryTarget {
            #if DEBUG
            if recordedAudioForTesting == nil && !bypassBufferedHardwareForTesting {
                deliveryTarget = ConcurrentRecordingTarget.capture()
            }
            #else
            deliveryTarget = ConcurrentRecordingTarget.capture()
            #endif
        }
        let weChatPasteAtStop = weChatHotkeyPasteTarget?.bindAtStop()
        weChatHotkeyPasteTarget = nil
        if replayingRecording == nil, Self.supportsBufferedRecording(currentMode),
           case .input = recordingPurpose {
            onCaptureReleased?(workerPresentationID)
        }
        var uploadTimeout: Duration = .seconds(1)
        if let replayingRecording {
            uploadTimeout = bufferedRecordings.configuration.replayUploadTimeout(audioDuration: replayingRecording.duration)
        }
        #if DEBUG
        if let replayUploadTimeoutForTesting { uploadTimeout = replayUploadTimeoutForTesting }
        #endif
        let audioUploadDrained = await finishAudioChunkPipeline(timeout: uploadTimeout)
        DebugFileLogger.log("stop: audio stopped +\(ContinuousClock.now - stopT0)")
        guard sessionGeneration == myGeneration else {
            DebugFileLogger.log("stopRecording: zombie after audio pipeline, bailing")
            return
        }

        // Quick bail: if mic level never exceeded speech threshold, skip the
        // full ASR teardown (no speech = nothing to finalize). Saves 2-7s of waiting.
        if !speechDetected {
            let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
            DebugFileLogger.log("stop: no speech detected (duration=\(String(format: "%.1f", duration))s), fast exit")
            if let client = asrClient {
                await client.disconnect()
                guard ownsSession(myGeneration) else { return }
                self.asrClient = nil
            }
            eventConsumptionTask?.cancel()
            eventConsumptionTask = nil
            if case .revise(let prepared) = recordingPurpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                guard ownsSession(myGeneration) else { return }
                emitRecognitionEvent(
                    .reviseFailed(.instructionEmpty),
                    ownerGeneration: myGeneration
                )
                cleanupSessionAfterRevise(myGeneration: myGeneration)
                return
            }
            emitRecognitionEvent(.processingResult(text: ""), ownerGeneration: myGeneration)
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
            if sessionGeneration == myGeneration, state != .idle {
                state = .idle
                hasEmittedReadyForCurrentSession = false
                currentTranscript = .empty
                warmUpASRConnection()
            }
            resetSessionLLMState()
            resetAutoStopState()
            clearExternalAudioInputState()
            restoreVolumeUnlessBufferedCapture()
            return
        }

        if shouldUseStartupAudioFallback {
            // The start task still owns a connect() await and therefore cannot
            // flush its local buffer after this method changes state to
            // `.finishing`. Detach that half-open client and retry from the full
            // recording below instead of treating the missing partial as silence.
            let connectingClient = asrClient
            asrClient = nil
            eventConsumptionTask?.cancel()
            eventConsumptionTask = nil
            if let connectingClient {
                // Managed clients retain any shared lease until their real cleanup returns.
                Task.detached { await connectingClient.disconnect() }
            }
            DebugFileLogger.log(
                "stop: streaming pipeline not ready; preserving full audio for startup fallback"
            )
        }

        // Ending input, rather than absence of interim text, establishes whether speech
        // was recognized. Some realtime adapters emit their first words only during endAudio.
        let provider = activeProvider
        let providerIsStreaming = ASRProviderRegistry.capabilities(for: provider, config: currentConfig).isStreaming

        var needsLLM = Self.shouldRunInputModeLLM(
            recordingPurpose: recordingPurpose,
            mode: currentMode
        )
        if cancellationSkipsLLM {
            needsLLM = false
            clearHistoryLLMMetadata()
            DebugFileLogger.log("stop: cancelled output skips LLM")
        }

        // Early label override for short text exemption (语音润色 only).
        // Use streaming transcript to update UI immediately, before ASR teardown,
        // so the floating bar doesn't flash "润色中" → "校准中".
        if needsLLM, currentMode.shortOutput(
            for: currentTranscript.composedText.trimmingCharacters(in: .whitespacesAndNewlines)
        ) != nil {
            emitRecognitionEvent(
                .processingLabelOverride(L("校准中", "Calibrating")),
                ownerGeneration: myGeneration
            )
        }

        // ASR teardown: send endAudio, then wait for the final transcript.
        // For streaming providers we wait for the precise isFinal signal rather than
        // draining the entire event stream, so we can fire LLM sooner.
        var asrTeardownClean = !shouldUseStartupAudioFallback
        var endAudioSucceeded = false
        if let client = asrClient {
            // Batch clients upload the whole recording here; their HTTP timeout is 120s.
            let endAudioTimeout = ASRProviderRegistry.capabilities(
                for: provider, config: currentConfig
            ).sessionPolicy.finalizationTimeout
            let endAudioOK = await withTimeout(endAudioTimeout) {
                try await client.endAudio()
            }
            guard ownsSession(myGeneration) else { return }
            endAudioSucceeded = endAudioOK
            if !endAudioOK {
                DebugFileLogger.log("endAudio timeout or failed")
                asrTeardownClean = false
            }

            let receivedFinalTranscript: Bool
            if providerIsStreaming {
                receivedFinalTranscript = await awaitFinalTranscript(timeout: .seconds(2)) != nil
                guard ownsSession(myGeneration) else { return }
            } else {
                receivedFinalTranscript = false
            }

            if receivedFinalTranscript {
                // Fast path: isFinal arrived, text is confirmed complete.
                // Run drain + disconnect in background so LLM can start immediately.
                DebugFileLogger.log("stop: isFinal received +\(ContinuousClock.now - stopT0)")
                let evtTask = eventConsumptionTask
                asrCleanupTask?.cancel()
                asrCleanupGeneration = myGeneration
                asrCleanupTask = Task { [weak self, myGeneration] in
                    if let evtTask {
                        _ = await self?.withTimeout(.seconds(3)) { await evtTask.value }
                    }
                    // A new recording may cancel this wait, but it must not
                    // cancel ownership cleanup for the previous ASR client.
                    await client.disconnect()
                    DebugFileLogger.log("stop: ASR background cleanup done")
                    await self?.clearASRCleanupTask(generation: myGeneration)
                }
            } else {
                // Non-streaming or isFinal timeout: fall back to full drain.
                if providerIsStreaming {
                    DebugFileLogger.log("stop: isFinal timeout, full drain +\(ContinuousClock.now - stopT0)")
                }
                if let evtTask = eventConsumptionTask {
                    let drainTimeout: Duration = providerIsStreaming ? .seconds(5) : .seconds(5)
                    let drained = await withTimeout(drainTimeout) {
                        await evtTask.value
                    }
                    guard ownsSession(myGeneration) else { return }
                    if !drained {
                        DebugFileLogger.log("event stream drain timeout")
                        asrTeardownClean = false
                    }
                }
                await client.disconnect()
                guard ownsSession(myGeneration) else { return }
                eventConsumptionTask?.cancel()
                DebugFileLogger.log("stop: ASR teardown complete (clean=\(asrTeardownClean)) +\(ContinuousClock.now - stopT0)")
            }
        }
        historyASRDurationSeconds = max(0, Date().timeIntervalSince(asrFinishingStartedAt))

        eventConsumptionTask = nil
        asrClient = nil
        hasEmittedReadyForCurrentSession = false
        guard sessionGeneration == myGeneration else {
            DebugFileLogger.log("stopRecording: zombie after ASR teardown, bailing")
            return
        }

        // Preserve recovery for interrupted uploads, explicit errors and missing
        // results. A cancelled stream that never produced text is the exception:
        // after the normal finalization grace, don't replay it solely because the
        // provider omitted its final event. This is not a general silence detector.
        let incompleteReplayUpload = replayingRecording != nil && !audioUploadDrained
        let uploadFailed = uploadFailureFlag?.failed == true || incompleteReplayUpload
        var replayUploadRecovered = !incompleteReplayUpload
        let capabilities = ASRProviderRegistry.capabilities(for: provider, config: currentConfig)
        let missingWholeSessionReceipt = capabilities.supportsRealtimeRecognition
            && !capabilities.acceptsCompletedTranscript(currentTranscript)
        var wholeSessionRecovered = !missingWholeSessionReceipt
        let hasUsableStreamingResult = !currentTranscript.confirmedSegments.isEmpty
        let streamingFailed = missingWholeSessionReceipt || Self.shouldAttemptBatchFallback(
            uploadFailed: uploadFailed,
            asrTeardownClean: asrTeardownClean,
            streamingError: lastStreamingError
        )
        let skipCancelledEmptyRetry = Self.shouldSkipCancelledEmptyRetry(
            isCancelled: completionIntent == .cancelled,
            providerIsStreaming: providerIsStreaming,
            hasReceivedASRText: hasReceivedASRText,
            audioUploadDrained: audioUploadDrained,
            endAudioSucceeded: endAudioSucceeded,
            uploadFailed: uploadFailed,
            streamingError: lastStreamingError
        )
        let needsBatchFallback = streamingFailed
            && (missingWholeSessionReceipt || uploadFailed || lastStreamingError != nil || !hasUsableStreamingResult)
            && !skipCancelledEmptyRetry
        if streamingFailed && skipCancelledEmptyRetry {
            DebugFileLogger.log("stop: cancelled stream stayed empty through finalization; skipping batch fallback")
            // Whitespace-only provider updates must use the empty-result cleanup
            // too, without sending blank text to the LLM, clipboard or history.
            currentTranscript = .empty
        } else if streamingFailed && !needsBatchFallback {
            DebugFileLogger.log("stop: drain timeout but streaming has confirmed text, skipping batch fallback")
        }
        if needsBatchFallback {
            let partialText = currentTranscript.composedText
            DebugFileLogger.log(
                "stop: streaming failed (partial=\(partialText.count) chars, uploadFailed=\(uploadFailed), hasStreamingError=\(lastStreamingError != nil)), attempting batch fallback"
            )
            let fullAudio = audioForReplay()
            if !fullAudio.isEmpty, let config = currentConfig {
                emitRecognitionEvent(
                    .processingResult(
                        text: partialText.isEmpty
                            ? L("重新识别中...", "Retrying recognition...")
                            : partialText
                    ),
                    ownerGeneration: myGeneration
                )
                if let batchText = await attemptBatchFallback(
                    audio: fullAudio, config: config, provider: activeProvider, generation: myGeneration
                ) {
                    guard ownsSession(myGeneration) else { return }
                    currentTranscript = RecognitionTranscript(
                        confirmedSegments: [batchText],
                        partialText: "",
                        authoritativeText: batchText,
                        isFinal: true
                    ).completingSession()
                    replayUploadRecovered = true
                    wholeSessionRecovered = true
                    DebugFileLogger.log("stop: batch fallback succeeded, \(batchText.count) chars")
                } else {
                    guard ownsSession(myGeneration) else { return }
                    DebugFileLogger.log("stop: batch fallback failed, using partial text")
                }
            }
            historyASRDurationSeconds = max(0, Date().timeIntervalSince(asrFinishingStartedAt))
        }
        if !replayUploadRecovered || (!wholeSessionRecovered && !skipCancelledEmptyRetry) {
            await finishIncompleteReplay(generation: myGeneration)
            return
        }
        uploadFailureFlag = nil
        lastStreamingError = nil

        currentTranscript = Self.resolveEffectiveTranscript(
            currentTranscript: currentTranscript,
            providerIsStreaming: providerIsStreaming
        )

        // Combine confirmed segments + any trailing unconfirmed partial.
        let effectiveText = currentTranscript.displayText
        currentConfig = nil

        // The final transcript is available after teardown and any batch fallback.
        let canFireLLMAtStop = providerIsStreaming && !refreshesInputContextAtProcessing
        var finalLLMTask: Task<TimedLLMResult, Never>?
        if needsLLM && canFireLLMAtStop {
            var finalASRText = effectiveText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            finalASRText = SnippetStorage.applyEffective(to: finalASRText, bundleId: targetBundleId)

            // The shared output path delivers any locally cleaned short result.
            let runEarly = !finalASRText.isEmpty && currentMode.shortOutput(for: finalASRText) == nil
            let runtime = runEarly ? await resolveLLMRuntime() : nil
            guard ownsSession(myGeneration) else { return }
            if let runtime, !cancellationSkipsLLM {
                rememberHistoryLLM(runtime)
                let llmConfig = runtime.config
                guard let request = await prepareModeLLMRequest(
                    text: finalASRText,
                    ownerGeneration: myGeneration
                ) else { return }
                guard ownsSession(myGeneration) else { return }
                let prompt = request.prompt
                let inputBoundary = request.inputBoundary
                let client = runtime.client
                state = .postProcessing
                DebugFileLogger.log("stop: final LLM firing mode=\(currentMode.name) model=\(llmConfig.model) with \(finalASRText.count) chars +\(ContinuousClock.now - stopT0)")
                finalLLMTask = Task {
                    let requestStartedAt = Date()
                    guard !Task.isCancelled, !self.cancellationSkipsLLM, self.ownsSession(myGeneration) else {
                        return TimedLLMResult(text: nil, durationSeconds: 0)
                    }
                    do {
                        let result = try await client.process(
                            text: finalASRText,
                            prompt: prompt,
                            config: llmConfig,
                            inputBoundary: inputBoundary,
                            invocationContext: self.currentMode.id == ProcessingMode.macActionId
                                ? LLMInvocationContext(featureSource: .macAction, modeName: self.currentMode.name)
                                : .dictation(modeName: self.currentMode.name)
                        )
                        DebugFileLogger.log("stop: final LLM done \(result.count) chars +\(ContinuousClock.now - stopT0)")
                        return TimedLLMResult(
                            text: result,
                            durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt)),
                            runtime: runtime
                        )
                    } catch {
                        DebugFileLogger.log("stop: final LLM FAILED +\(ContinuousClock.now - stopT0) error=\(error)")
                        self.setPendingLLMError(error)
                        return TimedLLMResult(
                            text: nil,
                            durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt))
                        )
                    }
                }
            }
        }

        await finishTextOutput(
            effectiveText, generation: myGeneration, stopStartedAt: stopT0,
            needsLLM: needsLLM, finalLLMTask: finalLLMTask, needsBatchFallback: needsBatchFallback,
            weChatPasteTarget: weChatPasteAtStop
        )
    }

    /// Shared by finalized speech and typed input: prompt expansion, LLM, guarded output and history.
    private func finishTextOutput(
        _ effectiveText: String,
        generation myGeneration: Int,
        stopStartedAt stopT0: ContinuousClock.Instant,
        needsLLM initialNeedsLLM: Bool,
        finalLLMTask initialFinalLLMTask: Task<TimedLLMResult, Never>? = nil,
        needsBatchFallback: Bool = false,
        weChatPasteTarget: WeChatHotkeyPasteTarget? = nil
    ) async {
        var needsLLM = initialNeedsLLM
        var finalLLMTask = initialFinalLLMTask
        if !effectiveText.isEmpty {
            let rawText = effectiveText
            var finalText = effectiveText
            var processedText: String? = nil
            var llmFailed = false

            if case .revise(let prepared) = recordingPurpose {
                let asrDuration = recordingStartTime.map { Date().timeIntervalSince($0) }
                await completeRevise(
                    prepared: prepared,
                    rawInstruction: rawText,
                    asrDuration: asrDuration,
                    myGeneration: myGeneration
                )
                return
            }

            if currentMode.executionKind == .selectionAsk {
                await completeSelectionAsk(
                    questionText: rawText,
                    recordingStartTime: recordingStartTime,
                    activeProvider: activeProvider,
                    myGeneration: myGeneration
                )
                return
            }

            if refreshesInputContextAtProcessing, !cancellationSkipsLLM {
                intelliSenseTarget = currentInputContextTarget()
            }

            // Apply snippet replacements before LLM (e.g. "我的邮箱" → actual email).
            // The rules that fired are kept with the history record: once text has been
            // rewritten nothing downstream can tell a replacement from a misrecognition,
            // and re-running rules later would describe whatever rules exist by then.
            // Typed input skips the rules, which is itself a known fact: none fired.
            // Agent requests carry the spoken intent, not expanded personal snippets.
            let snippetApplication = isManualInput || currentMode.id == ProcessingMode.agentRouterModeId
                ? SnippetApplication(text: finalText, appliedRules: [])
                : applyOutputSnippets(
                    to: finalText,
                    bundleId: refreshesInputContextAtProcessing
                        ? intelliSenseTarget?.bundleIdentifier : targetBundleId
                )
            finalText = snippetApplication.text
            historySnippetApplication = snippetApplication
            var intelliSenseGuardInput = finalText

            if currentMode.id == ProcessingMode.agentRouterModeId {
                guard ownsSession(myGeneration) else { return }
                state = .postProcessing
                let routerInput = finalText
                let cancellationRequested = completionIntent == .cancelled || Task.isCancelled
                let routerTask = Task { () -> AgentRouterResult in
                    guard !cancellationRequested, !Task.isCancelled, completionIntent == .normal else {
                        return AgentRouterResult(outcome: .cancelled)
                    }
                    return await AgentCommandService.shared.handle(routerInput)
                }
                agentRouterTask = routerTask
                let routerResult = await routerTask.value
                guard ownsSession(myGeneration) else { return }
                agentRouterTask = nil
                let routeCancelled = cancellationRequested || completionIntent == .cancelled || routerTask.isCancelled
                let effectiveResult = routeCancelled ? AgentRouterResult(outcome: .cancelled) : routerResult
                let routerText = effectiveResult.message
                emitRecognitionEvent(
                    .agentRoutingResult(effectiveResult),
                    ownerGeneration: myGeneration
                )
                emitRecognitionEvent(.completed, ownerGeneration: myGeneration)

                let recordId = UUID().uuidString
                let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
                await historyStore.insert(HistoryRecord(
                    id: recordId,
                    createdAt: Date(),
                    durationSeconds: duration,
                    rawText: rawText,
                    processingMode: currentMode.name,
                    processedText: nil,
                    finalText: routerText,
                    status: routeCancelled ? "discarded" : routerResult.historyStatus,
                    characterCount: routerText.count,
                    asrProvider: activeProvider.displayName
                ))

                guard ownsSession(myGeneration) else { return }

                resetSessionLLMState()
                resetAutoStopState()
                clearExternalAudioInputState()
                restoreVolumeUnlessBufferedCapture()
                state = .idle
                hasEmittedReadyForCurrentSession = false
                currentTranscript = .empty
                warmUpASRConnection()
                logger.info("Session complete, routed agent text \(finalText.count) chars")
                return
            }

            if cancellationSkipsLLM {
                // A cancellation may arrive while ASR teardown is awaiting.
                // Discard the in-flight LLM result and retain the final ASR text.
                needsLLM = false
                finalLLMTask?.cancel()
                finalLLMTask = nil
                clearHistoryLLMMetadata()
                finalText = rawText
                DebugFileLogger.log("stop: cancellation received before LLM completion, using raw ASR")
            }

            // Short text exemption (for non-streaming providers, per-mode threshold)
            if !isManualInput, needsLLM, finalLLMTask == nil, let short = currentMode.shortOutput(for: finalText) {
                DebugFileLogger.log("stop: short text exemption (\(finalText.count) < \(currentMode.shortTextExemption) chars), skipping LLM (sync path)")
                if short != finalText {
                    processedText = short
                    finalText = short
                }
                needsLLM = false
                clearHistoryLLMMetadata()
                emitRecognitionEvent(
                    .processingLabelOverride(L("校准中", "Calibrating")),
                    ownerGeneration: myGeneration
                )
            }

            // LLM post-processing: prefer the task fired at stop time, fall back to a
            // synchronous call for very short recordings where no streaming text was available yet.
            if let finalTask = finalLLMTask {
                state = .postProcessing
                DebugFileLogger.log("stop: awaiting final LLM result +\(ContinuousClock.now - stopT0)")

                // Timeout: don't wait more than 15s for LLM
                let finalOutcome: TimedLLMResult = await withCheckedContinuation { continuation in
                    let finished = OSAllocatedUnfairLock(initialState: false)
                    Task {
                        let result = await finalTask.value
                        if finished.withLock({ let old = $0; $0 = true; return !old }) {
                            continuation.resume(returning: result)
                        }
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(15))
                        if finished.withLock({ let old = $0; $0 = true; return !old }) {
                            finalTask.cancel()
                            DebugFileLogger.log("stop: final LLM timeout after 15s, falling back to raw text")
                            continuation.resume(returning: TimedLLMResult(text: nil, durationSeconds: 15))
                        }
                    }
                }
                guard ownsSession(myGeneration) else { return }
                historyLLMDurationSeconds = finalOutcome.durationSeconds
                let finalResult = finalOutcome.text

                if let result = finalResult, !result.isEmpty {
                    DebugFileLogger.log("stop: final LLM result received \(result.count) chars +\(ContinuousClock.now - stopT0)")
                    let cleaned = result
                    if currentMode.id == ProcessingMode.macActionId {
                        let action = await dispatchMacAction(llmReply: cleaned)
                        guard ownsSession(myGeneration) else { return }
                        await completeMacAction(
                            message: action.message,
                            status: action.status,
                            rawText: rawText,
                            recordingStartTime: recordingStartTime,
                            activeProvider: activeProvider,
                            myGeneration: myGeneration
                        )
                        return
                    }
                    if currentMode.id == ProcessingMode.translationModeId {
                        do {
                            let translated = try await resolveTranslationOutputWithRetry(
                                cleaned,
                                sourceText: finalText
                            )
                            guard ownsSession(myGeneration) else { return }
                            processedText = translated
                            finalText = translated
                            emitRecognitionEvent(
                                .processingResult(text: translated),
                                ownerGeneration: myGeneration
                            )
                        } catch {
                            if cancellationSkipsLLM {
                                DebugFileLogger.log(
                                    "stop: cancelled raw output ignores translation failure"
                                )
                            } else {
                                await failTranslation(error, rawText: rawText, myGeneration: myGeneration)
                                return
                            }
                        }
                    } else {
                        let guarded = await finalizePolishedOutput(
                            output: cleaned, input: intelliSenseGuardInput,
                            runtime: finalOutcome.runtime, ownerGeneration: myGeneration
                        )
                        guard ownsSession(myGeneration) else { return }
                        processedText = guarded.rejected ? nil : guarded.text
                        finalText = guarded.text
                        emitRecognitionEvent(
                            .processingResult(text: guarded.text),
                            ownerGeneration: myGeneration
                        )
                    }
                } else {
                    let err = pendingLLMError ?? LLMError.emptyResponse(nil)
                    DebugFileLogger.log("stop: final LLM failed: \(err)")
                    pendingLLMError = nil
                    if currentMode.id == ProcessingMode.translationModeId {
                        if cancellationSkipsLLM {
                            DebugFileLogger.log(
                                "stop: cancelled raw output ignores unavailable translation LLM"
                            )
                        } else {
                            await failTranslation(
                                TranslationError.llmUnavailable,
                                rawText: rawText,
                                myGeneration: myGeneration
                            )
                            return
                        }
                    }
                    llmFailed = true
                    emitRecognitionEvent(
                        .processingResult(text: rawText),
                        ownerGeneration: myGeneration
                    )
                }
            } else if needsLLM {
                guard ownsSession(myGeneration) else { return }
                state = .postProcessing
                let runtime = await resolveLLMRuntime()
                guard ownsSession(myGeneration) else { return }
                if let runtime {
                    if refreshesInputContextAtProcessing, !cancellationSkipsLLM {
                        await refreshInputProcessingContext(generation: myGeneration)
                        guard ownsSession(myGeneration) else { return }
                        // Recompute from the raw transcript for the final processing target.
                        // Replace the text and its provenance together, even when no rule fires.
                        let snippetApplication = applyOutputSnippets(
                            to: effectiveText, bundleId: intelliSenseTarget?.bundleIdentifier
                        )
                        finalText = snippetApplication.text
                        historySnippetApplication = snippetApplication
                        intelliSenseGuardInput = finalText
                    }
                    rememberHistoryLLM(runtime)
                    let llmConfig = runtime.config
                    DebugFileLogger.log("stop: sync LLM firing mode=\(currentMode.name) model=\(llmConfig.model) with \(finalText.count) chars")
                    let client = runtime.client
                    guard let request = await prepareModeLLMRequest(
                        text: finalText,
                        ownerGeneration: myGeneration
                    ) else { return }
                    let prompt = request.prompt
                    let inputBoundary = request.inputBoundary
                    guard ownsSession(myGeneration) else { return }
                    let textForLLM = finalText
                    let skipsCancelledRequest = cancellationSkipsLLM

                    let requestStartedAt = Date()
                    let llmOutcome: TimedLLMResult = await withCheckedContinuation { continuation in
                        let finished = OSAllocatedUnfairLock(initialState: false)
                        let llmTask = Task {
                            if skipsCancelledRequest || Task.isCancelled || self.cancellationSkipsLLM
                                || !self.ownsSession(myGeneration) {
                                return TimedLLMResult(text: nil, durationSeconds: 0)
                            }
                            do {
                                let result = try await client.process(
                                    text: textForLLM,
                                    prompt: prompt,
                                    config: llmConfig,
                                    inputBoundary: inputBoundary,
                                    invocationContext: self.currentMode.id == ProcessingMode.macActionId
                                        ? LLMInvocationContext(featureSource: .macAction, modeName: self.currentMode.name)
                                        : .dictation(modeName: self.currentMode.name)
                                )
                                return TimedLLMResult(
                                    text: result.isEmpty ? nil : result,
                                    durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt))
                                )
                            } catch {
                                DebugFileLogger.log("stop: sync LLM FAILED: \(error)")
                                return TimedLLMResult(
                                    text: nil,
                                    durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt))
                                )
                            }
                        }
                        Task {
                            let result = await llmTask.value
                            if finished.withLock({ let old = $0; $0 = true; return !old }) {
                                continuation.resume(returning: result)
                            }
                        }
                        Task {
                            try? await Task.sleep(for: .seconds(15))
                            if finished.withLock({ let old = $0; $0 = true; return !old }) {
                                llmTask.cancel()
                                DebugFileLogger.log("stop: sync LLM timeout after 15s, falling back to raw text")
                                continuation.resume(returning: TimedLLMResult(text: nil, durationSeconds: 15))
                            }
                        }
                    }
                    guard ownsSession(myGeneration) else { return }
                    historyLLMDurationSeconds = llmOutcome.durationSeconds
                    let llmResult = llmOutcome.text

                    if let result = llmResult {
                        let cleaned = result
                        if currentMode.id == ProcessingMode.macActionId {
                            let action = await dispatchMacAction(llmReply: cleaned)
                            guard ownsSession(myGeneration) else { return }
                            await completeMacAction(
                                message: action.message,
                                status: action.status,
                                rawText: rawText,
                                recordingStartTime: recordingStartTime,
                                activeProvider: activeProvider,
                                myGeneration: myGeneration
                            )
                            return
                        }
                        if currentMode.id == ProcessingMode.translationModeId {
                            do {
                                let translated = try await resolveTranslationOutputWithRetry(
                                    cleaned,
                                    sourceText: finalText
                                )
                                guard ownsSession(myGeneration) else { return }
                                processedText = translated
                                finalText = translated
                                emitRecognitionEvent(
                                    .processingResult(text: translated),
                                    ownerGeneration: myGeneration
                                )
                            } catch {
                                if cancellationSkipsLLM {
                                    DebugFileLogger.log(
                                        "stop: cancelled raw output ignores translation failure"
                                    )
                                } else {
                                    await failTranslation(error, rawText: rawText, myGeneration: myGeneration)
                                    return
                                }
                            }
                        } else {
                            let guarded = await finalizePolishedOutput(
                                output: cleaned, input: intelliSenseGuardInput,
                                runtime: runtime, ownerGeneration: myGeneration
                            )
                            guard ownsSession(myGeneration) else { return }
                            processedText = guarded.rejected ? nil : guarded.text
                            finalText = guarded.text
                            emitRecognitionEvent(
                                .processingResult(text: guarded.text),
                                ownerGeneration: myGeneration
                            )
                        }
                    } else {
                        if currentMode.id == ProcessingMode.translationModeId {
                            if cancellationSkipsLLM {
                                DebugFileLogger.log(
                                    "stop: cancelled raw output ignores unavailable translation LLM"
                                )
                            } else {
                                await failTranslation(
                                    TranslationError.llmUnavailable,
                                    rawText: rawText,
                                    myGeneration: myGeneration
                                )
                                return
                            }
                        }
                        llmFailed = true
                        emitRecognitionEvent(
                            .processingResult(text: rawText),
                            ownerGeneration: myGeneration
                        )
                    }
                } else {
                    DebugFileLogger.log("stop: no LLM credentials")
                    if currentMode.id == ProcessingMode.translationModeId {
                        if cancellationSkipsLLM {
                            DebugFileLogger.log(
                                "stop: cancelled raw output ignores unavailable translation LLM"
                            )
                        } else {
                            await failTranslation(
                                TranslationError.llmUnavailable,
                                rawText: rawText,
                                myGeneration: myGeneration
                            )
                            return
                        }
                    }
                    llmFailed = true
                    emitRecognitionEvent(
                        .processingResult(text: rawText),
                        ownerGeneration: myGeneration
                    )
                }
            }

            if cancellationSkipsLLM {
                // A pre-existing LLM request can finish while the user cancels.
                // Its result is intentionally ignored for raw/never policies.
                finalText = rawText
                processedText = nil
                llmFailed = false
                clearHistoryLLMMetadata()
            }

            guard sessionGeneration == myGeneration else { return }
            finalText = formattedOutputText(finalText)

            guard ownsSession(myGeneration) else {
                DebugFileLogger.log("stop: stale session blocked before injection")
                return
            }
            let voiceStandardSample = completionIntent == .cancelled ? nil : focusVoiceStandardSample()
            let sessionSettings: IntelliSenseSettings?
            if voiceStandardSample != nil || intelliSenseSettings != nil
                || PostInjectionLearningCoordinator.supports(modeID: currentMode.id) {
                sessionSettings = await latestLearningSettings()
                guard ownsSession(myGeneration) else { return }
            } else {
                sessionSettings = nil
            }
            state = .injecting
            let wasCancelled = completionIntent == .cancelled
            let retainsClipboardResult = clipboardOutputPolicy.retainsResult(
                forCancellation: wasCancelled
            )
            injectionEngine.clipboardRetention = retainsClipboardResult
                ? .retainResult
                : .restoreOriginal

            // Keep injection actor-serialized. This operation intentionally blocks
            // session transitions until the input is dispatched. Clipboard restoration
            // continues on the shared delivery lane before another result can use it.
            let engine = injectionEngine
            let recordId = UUID().uuidString
            let modeID = currentMode.id
            let contextAvailability = intelliSenseRequestContext?.snapshot.availability
            let isAutomation = isAutomationTarget
            let currentFrontmostBundleId = currentInputContextTarget().bundleIdentifier
            let effectiveTargetBundleId = (!isAutomation && currentFrontmostBundleId != nil)
                ? currentFrontmostBundleId
                : targetBundleId
            let effectiveContextAvailability: ContextAvailability? = {
                // The snapshot belongs to the processing target, not the recording start.
                // Dropping a known sensitive snapshot here would permit tracked AX reads.
                if !isAutomation, let currentFrontmostBundleId,
                   currentFrontmostBundleId != intelliSenseTarget?.bundleIdentifier {
                    if sessionSettings?.isBlacklisted(bundleIdentifier: currentFrontmostBundleId) == true {
                        return .blacklisted
                    }
                    return nil
                }
                return contextAvailability
            }()
            let learningPlan = PostInjectionLearningPlan.resolve(
                settings: sessionSettings,
                modeID: modeID,
                startedModeID: intelliSenseStartedModeID,
                isCrossModeFallback: intelliSenseCrossModeFallback,
                aborted: wasCancelled,
                guardRejected: intelliSenseGuardRejected,
                contextAvailability: effectiveContextAvailability,
                targetBundleIdentifier: effectiveTargetBundleId
            )
            let baseLearningEligible = !isManualInput && PostInjectionLearningPlan.isBaseEligible(
                settings: sessionSettings,
                modeID: modeID,
                startedModeID: intelliSenseStartedModeID,
                isCrossModeFallback: intelliSenseCrossModeFallback,
                aborted: wasCancelled,
                guardRejected: intelliSenseGuardRejected,
                contextAvailability: effectiveContextAvailability
            )
            let shouldTrackLearning = !isManualInput && learningPlan.shouldTrackInjection
            let reviseSettings = ReviseSettingsStore.shared.load()
            // The receipt is resolved after history writes. Refresh this same
            // policy cell before that deferred AX read, rather than letting its
            // closure retain permission from recording or delivery time.
            let trackingPolicy = OSAllocatedUnfairLock(initialState: sessionSettings)
            let isReviseActive = reviseSettings.enabled && ReviseSettingsStore.isRuntimeEnabled
            let authorizeTrackedCapture: @Sendable (String?) -> Bool = { bundleIdentifier in
                Self.trackedCaptureAuthorization(
                    baseLearningEligible: baseLearningEligible || voiceStandardSample != nil,
                    intelliSenseSettings: trackingPolicy.withLock { $0 },
                    isReviseActive: isReviseActive,
                    reviseSettings: reviseSettings
                )(bundleIdentifier)
            }
            let shouldTrackInjection = authorizeTrackedCapture(effectiveTargetBundleId)
            DebugFileLogger.log(
                "correction tracking planned: record=\(recordId) bundle=\(effectiveTargetBundleId ?? "unknown") "
                    + "learning=\(shouldTrackLearning) capture=\(shouldTrackInjection) baseEligible=\(baseLearningEligible)"
            )

            #if DEBUG
            if isolatesTextOutputForTesting {
                // Exercise the actual pre-injection decision without touching AX,
                // the clipboard, or the shared history/learning stores.
                let targetValidation = validateDeliveryTarget(generation: myGeneration)
                capturedTextOutputForTesting = (
                    finalText,
                    await makeIntelliSenseHistoryTraceJSON(input: rawText, finalText: finalText, processingFailed: llmFailed),
                    historySnippetApplication,
                    effectiveContextAvailability,
                    learningPlan,
                    shouldTrackLearning,
                    !wasCancelled && targetValidation.permitsDelivery
                        && (intelliSenseRequestContext == nil || contextBindingIsCurrentForTesting?() != false)
                )
                capturedOutputObserverForTesting?(
                    workerPresentationID, finalText, capturedTextOutputForTesting?.deliveryAllowed == true
                )
                return
            }
            #endif

            let targetApp = targetApplication
            let manualInputHasNoTarget = isManualInput && targetApp == nil
            let injectLog = "stop: injecting method=\(TextDeliveryCoordinator.requiresPaste(finalText) ? "clipboard" : "text-events") len=\(finalText.count) +\(ContinuousClock.now - stopT0)"
            let injectionResult: TrackedInjectionResult
            if wasCancelled, retainsClipboardResult {
                let copied = engine.copyToClipboard(finalText)
                DebugFileLogger.log("stop: cancelled result retained in clipboard & history")
                injectionResult = TrackedInjectionResult(
                    outcome: TextInjectionEngine.deliveryOutcome(copied ? .clipboardOnly : .clipboardWriteFailed),
                    observationContext: nil
                )
            } else if wasCancelled {
                DebugFileLogger.log("stop: cancelled result not retained in clipboard")
                injectionResult = TrackedInjectionResult(
                    outcome: .discarded,
                    observationContext: nil
                )
            } else {
                let plan = manualInputHasNoTarget
                    ? InjectionTargetPlan.failSafeClipboard
                    : RecognitionSession.planInjectionTarget(
                        isAutomation: isAutomation,
                        hasCapturedTarget: targetApp != nil,
                        isTerminated: targetApp?.isTerminated ?? false
                    )
                let allowInjection: Bool
                switch plan {
                case .injectIntoCurrentFrontmost:
                    allowInjection = true
                case .activateAndConfirm:
                    allowInjection = requiresCapturedDeliveryTarget
                        ? validateCapturedTarget().permitsDelivery
                        : targetApp.map(RecognitionSession.activateAndConfirmFrontmost) ?? false
                case .failSafeClipboard:
                    allowInjection = false
                }
                let targetValidation = validateDeliveryTarget(generation: myGeneration)
                let contextStillCurrent = allowInjection && targetValidation.permitsDelivery
                let expectedContextTarget = intelliSenseRequestContext?.generation == myGeneration
                    ? intelliSenseTarget : nil
                if contextStillCurrent {
                    DebugFileLogger.log(injectLog)
                    if shouldTrackInjection {
                        injectionResult = engine.injectTracked(
                            finalText,
                            sourceText: rawText,
                            sourceRecordID: recordId,
                            modeID: modeID,
                            shouldCaptureApp: authorizeTrackedCapture,
                            contextBinding: intelliSenseInputBinding,
                            expectedTarget: expectedContextTarget,
                            weChatPasteTarget: weChatPasteTarget
                        )
                    } else {
                        injectionResult = TrackedInjectionResult(
                            outcome: engine.inject(
                                finalText, contextBinding: intelliSenseInputBinding,
                                expectedTarget: expectedContextTarget, weChatPasteTarget: weChatPasteTarget
                            ),
                            observationContext: nil
                        )
                    }
                } else {
                    // A failed input keeps the complete result ready for the user's manual paste.
                    let reason = plan == .failSafeClipboard ? "target terminated" : "target or context changed"
                    DebugFileLogger.log(
                        "stop: \(reason); input skipped, preparing manual-paste fallback "
                            + "capturedTarget=\(targetValidation.capturedTarget.rawValue) contextMatches=\(targetValidation.processingContextMatches)"
                    )
                    let deliveryReason: InputDeliveryDiagnostics.DeliveryReason
                    if plan == .failSafeClipboard, targetApp == nil {
                        deliveryReason = .noFocus
                    } else if !allowInjection || !targetValidation.capturedTarget.permitsDelivery {
                        deliveryReason = .targetChanged
                    } else {
                        deliveryReason = .contextChanged
                    }
                    injectionResult = TrackedInjectionResult(
                        outcome: engine.copyForManualPaste(finalText, reason: deliveryReason),
                        observationContext: nil
                    )
                }
            }

            guard sessionGeneration == myGeneration, state != .idle else {
                DebugFileLogger.log("stop: stale injection result discarded after session reset")
                return
            }
            emitRecognitionEvent(
                .finalized(text: finalText, injection: injectionResult.outcome, llmFailed: llmFailed,
                           failureReason: llmFailed ? pendingCredentialFailure : nil, wasCancelled: wasCancelled),
                ownerGeneration: myGeneration
            )
            DebugFileLogger.log("stop: finalized emitted after generation check (llmFailed=\(llmFailed))")

            #if HAS_CLOUD_SUBSCRIPTION
            if isCloudMode {
                Task { await CloudQuotaManager.shared.refresh(force: true) }
            }
            #endif

            // Save to history
            let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
            let status: String
            if wasCancelled {
                status = clipboardOutputPolicy.cancelledHistoryStatus
            }
            else if llmFailed { status = "llm_error" }
            else if needsBatchFallback { status = "stream_recovered" }
            else { status = "completed" }
            let intelliSenseTraceJSON = await makeIntelliSenseHistoryTraceJSON(
                input: rawText,
                finalText: finalText,
                processingFailed: llmFailed
            )
            guard ownsSession(myGeneration) else { return }
            await historyStore.insert(HistoryRecord(
                id: recordId,
                createdAt: Date(),
                durationSeconds: duration,
                rawText: rawText,
                processingMode: currentMode == .direct ? nil : currentMode.name,
                processedText: processedText,
                finalText: finalText,
                status: status,
                characterCount: finalText.count,
                asrProvider: isManualInput ? "manual" : activeProvider.displayName,
                asrModel: isManualInput ? nil : currentASRModelLabel(for: activeProvider),
                llmProvider: historyLLMProvider,
                llmModel: historyLLMModel,
                asrDurationSeconds: historyASRDurationSeconds,
                llmDurationSeconds: historyLLMDurationSeconds,
                intelliSenseTraceJSON: intelliSenseTraceJSON,
                postSnippetText: historySnippetApplication?.text,
                appliedSnippets: historySnippetApplication?.appliedRules
            ))
            guard ownsSession(myGeneration) else { return }
            // Invalidate the previous target before releasing this session. Verification runs
            // independently so an already-completed send never blocks the next recording.
            await ReviseCoordinator.shared.clearTarget()
            guard ownsSession(myGeneration) else { return }
            postInjectionTrackingTask?.cancel()
            postInjectionTrackingTask = Task { [self, intelliSenseTarget,
                intelliSenseStartedModeID, intelliSenseCrossModeFallback, intelliSenseGuardRejected,
                intelliSenseRequestContext, currentMode, isManualInput, finalText] in
                guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                let receiptSettings = await latestLearningSettings()
                guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                trackingPolicy.withLock { $0 = receiptSettings }
                guard authorizeTrackedCapture(currentInputContextTarget().bundleIdentifier) else {
                    DebugFileLogger.log("correction tracking skipped: record=\(recordId) reason=currentTargetNotAuthorized")
                    return
                }
                guard let context = await injectionResult.resolveObservationContext() else {
                    guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                    DebugFileLogger.log("correction tracking skipped: record=\(recordId) reason=unverifiedInsertion")
                    if shouldTrackLearning {
                        _ = await historyStore.updateUserEditObservation(
                            recordID: recordId, text: nil, status: .unavailable, observedAt: nil
                        )
                    }
                    return
                }
                guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                guard context.modeID == modeID, context.sourceRecordID == recordId,
                      context.injectedText == finalText else {
                    DebugFileLogger.log("correction tracking skipped: record=\(recordId) reason=receiptIdentityMismatch")
                    return
                }
                let actualBundleID = context.bundleIdentifier
                let actualAvailability: ContextAvailability? = {
                    if receiptSettings.isBlacklisted(bundleIdentifier: actualBundleID) {
                        return .blacklisted
                    }
                    if actualBundleID == intelliSenseTarget?.bundleIdentifier {
                        return contextAvailability
                    }
                    return nil
                }()
                let effectiveLearningPlan = PostInjectionLearningPlan.resolve(
                    settings: receiptSettings,
                    modeID: currentMode.id,
                    startedModeID: intelliSenseStartedModeID,
                    isCrossModeFallback: intelliSenseCrossModeFallback,
                    aborted: wasCancelled,
                    guardRejected: intelliSenseGuardRejected,
                    contextAvailability: actualAvailability,
                    targetBundleIdentifier: actualBundleID
                )
                let actualCategory = {
                    if actualBundleID == intelliSenseTarget?.bundleIdentifier,
                       let startCategory = intelliSenseRequestContext?.snapshot.appCategory {
                        return startCategory
                    }
                    return AppContextClassifier.classify(
                        bundleIdentifier: actualBundleID,
                        appName: nil
                    )
                }()
                let effectiveShouldTrackLearning = !isManualInput && effectiveLearningPlan.shouldTrackInjection
                if let voiceStandardSample, receiptSettings.privacyPolicyAvailable,
                   !receiptSettings.isBlacklisted(bundleIdentifier: actualBundleID) {
                    await FocusVoiceSubmissionMonitor.shared.observe(voiceStandardSample, in: context)
                    guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                }
                guard Self.trackedCaptureAuthorization(
                    baseLearningEligible: baseLearningEligible, intelliSenseSettings: receiptSettings,
                    isReviseActive: isReviseActive, reviseSettings: reviseSettings
                )(actualBundleID) else { return }
                if !effectiveShouldTrackLearning {
                    DebugFileLogger.log("correction tracking skipped: record=\(recordId) reason=learningPlanUnavailable bundle=\(actualBundleID)")
                }

                let sourceKind: ReviseSourceModeKind
                if currentMode.id == ProcessingMode.intelliSenseId {
                    sourceKind = .intelliSense
                } else if currentMode.id == ProcessingMode.translationModeId {
                    sourceKind = .translation
                } else if currentMode == .direct {
                    sourceKind = .direct
                } else {
                    sourceKind = .customText
                }
                await ReviseCoordinator.shared.registerTarget(
                    context: context,
                    sourceModeKind: sourceKind,
                    learningResumePlan: ReviseLearningResumePlan(
                        modeID: currentMode.id,
                        correctionEnabled: effectiveShouldTrackLearning && effectiveLearningPlan.correctionEnabled,
                        expressionLearningEnabled: effectiveShouldTrackLearning && effectiveLearningPlan.expressionLearningEnabled
                    )
                )
                guard !Task.isCancelled, sessionGeneration == myGeneration else { return }

                if effectiveShouldTrackLearning {
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        PostInjectionLearningCoordinator.shared.begin(
                            context,
                            options: PostInjectionLearningOptions(
                                correctionEnabled: effectiveLearningPlan.correctionEnabled,
                                expressionLearningEnabled: effectiveLearningPlan.expressionLearningEnabled,
                                appCategory: actualCategory
                            )
                        )
                    }
                    guard !Task.isCancelled, sessionGeneration == myGeneration else { return }
                }
            }
            if !isManualInput { KeychainService.addASRUsage(seconds: duration) }

            // Note: cancellation details are conveyed through InjectionOutcome / completionMessage,
            // while LLM-failure is conveyed through the .finalized event's llmFailed flag
            // with a distinct warning presentation instead of a green→red error flash.
        } else {
            // No text recognized: skip history entry (don't save empty records)
            let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
            DebugFileLogger.log("stop: no text recognized (duration=\(duration)s), skipping history entry")
            if case .revise(let prepared) = recordingPurpose {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                guard ownsSession(myGeneration) else { return }
                emitRecognitionEvent(
                    .reviseFailed(.instructionEmpty),
                    ownerGeneration: myGeneration
                )
                cleanupSessionAfterRevise(myGeneration: myGeneration)
                return
            }
            emitRecognitionEvent(.processingResult(text: ""), ownerGeneration: myGeneration)
            emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
        }

        guard ownsSession(myGeneration) else { return }
        resetSessionLLMState()
        resetAutoStopState()
        clearExternalAudioInputState()
        restoreVolumeUnlessBufferedCapture()
        state = .idle
        hasEmittedReadyForCurrentSession = false
        currentTranscript = .empty
        // Pre-warm connection for next recording. Typed input does not need one.
        if !isManualInput { warmUpASRConnection() }
        logger.info("Session complete, injected \(effectiveText.count) chars")
    }

    // MARK: - Stream interruption recovery

    /// Ends the session and hands the server's own message to the UI.
    ///
    /// Args:
    ///   error: Terminal verdict reported by the ASR provider.
    ///   expectedGeneration: Session generation that received the error.
    private func failWithTerminalServerError(
        _ error: Error,
        expectedGeneration: Int
    ) async {
        // Once a stop owns the session it must finish: the text recognized before
        // the verdict is still the user's, and tearing down here would discard it.
        guard isRecordingGeneration(expectedGeneration) else { return }
        // Hand the reason over first: the teardown below is unrelated to why the
        // session ended, and the message is the only actionable part.
        emitRecognitionEvent(.error(error), ownerGeneration: expectedGeneration)
        SoundFeedback.playError()
        emitRecognitionEvent(.completed, ownerGeneration: expectedGeneration)
        // forceReset releases session-owned capture (or detaches Focus-owned
        // audio), the client and every per-session resource in one teardown.
        await forceReset()
    }

    private func beginStreamRecovery(
        trigger: String,
        expectedGeneration: Int? = nil
    ) async {
        guard expectedGeneration == nil || expectedGeneration == sessionGeneration,
              state == .recording else {
            DebugFileLogger.log("recovery ignored: state=\(state) trigger=\(trigger)")
            return
        }

        let myGeneration = sessionGeneration
        let provider = activeProvider
        let config = currentConfig
        let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
        let rawPartialText = currentTranscript.displayText
        let partialText = normalizedRecoveryText(rawPartialText)
        let asrModel = currentASRModelLabel(for: provider)

        DebugFileLogger.log("recovery started trigger=\(trigger) partial=\(partialText.count) chars")
        state = .recovering
        recoveryInterruptPromptShown = false
        recoveryRecordId = UUID().uuidString
        recoveryCreatedAt = Date()
        recoveryRawPartialText = rawPartialText
        recoveryPartialText = partialText
        recoveryDuration = duration
        recoveryModeName = currentMode == .direct ? nil : currentMode.name
        recoveryProvider = provider
        recoveryASRModel = asrModel

        maxDurationTask?.cancel()
        maxDurationTask = nil
        restoreVolumeUnlessBufferedCapture()

        if !usesExternalAudioInput { audioEngine.stop() }
        audioEngine.onAudioChunk = nil
        audioEngine.onAudioLevel = nil
        await finishAudioChunkPipeline(timeout: .milliseconds(250))
        guard sessionGeneration == myGeneration, state == .recovering else { return }
        let fullAudio = audioForReplay()

        eventConsumptionTask?.cancel()
        eventConsumptionTask = nil
        if let client = asrClient {
            Task.detached { await client.disconnect() }
        }
        asrClient = nil
        uploadFailureFlag = nil
        lastStreamingError = nil

        if !recoveryPartialText.isEmpty {
            await saveRecoveryHistory(status: "stream_partial_saved", finalText: recoveryPartialText)
            guard sessionGeneration == myGeneration, state == .recovering else { return }
            injectRecoveryPartial(
                recoveryPartialText,
                ownerGeneration: myGeneration
            )
        }

        emitRecognitionEvent(
            .recoveryStarted(
                text: partialText,
                message: L(
                    "连接中断，已保留当前文字，正在用整段录音重试",
                    "Connection interrupted. Current text was saved; retrying with the full recording."
                )
            ),
            ownerGeneration: myGeneration
        )

        guard sessionGeneration == myGeneration, state == .recovering else { return }
        guard !fullAudio.isEmpty, let config else {
            await finishRecovery(
                recoveredText: nil,
                generation: myGeneration,
                failureMessage: L(
                    "连接中断，已保留部分识别结果",
                    "Connection interrupted. Partial recognition was saved."
                )
            )
            return
        }

        recoveryTask?.cancel()
        recoveryTask = Task {
            let recovered = await self.attemptBatchFallback(
                audio: fullAudio,
                config: config,
                provider: provider,
                generation: myGeneration
            )
            await self.finishRecovery(
                recoveredText: recovered,
                generation: myGeneration,
                failureMessage: L(
                    "连接中断，已保留部分识别结果",
                    "Connection interrupted. Partial recognition was saved."
                )
            )
        }
    }

    private func finishRecovery(
        recoveredText: String?,
        generation: Int,
        failureMessage: String
    ) async {
        guard state == .recovering, generation == sessionGeneration, !Task.isCancelled else {
            return
        }

        let recovered = recoveredText.map(normalizedRecoveryText)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let recovered, !recovered.isEmpty {
            if clipboardOutputPolicy.retainsNormalResult {
                injectionEngine.copyToClipboard(recovered)
            }
            currentTranscript = RecognitionTranscript(
                confirmedSegments: [recovered],
                partialText: "",
                authoritativeText: recovered,
                isFinal: true
            )
            await saveRecoveryHistory(status: "stream_recovered", finalText: recovered)
            guard generation == sessionGeneration, state == .recovering else { return }
            KeychainService.addASRUsage(seconds: recoveryDuration)
            emitRecognitionEvent(
                .recoverySucceeded(
                    text: recovered,
                    message: L("已恢复完整识别", "Full recognition recovered")
                ),
                ownerGeneration: generation
            )
            DebugFileLogger.log("recovery succeeded \(recovered.count) chars")
        } else {
            if !recoveryPartialText.isEmpty {
                await saveRecoveryHistory(status: "stream_partial_saved", finalText: recoveryPartialText)
                guard generation == sessionGeneration, state == .recovering else { return }
                KeychainService.addASRUsage(seconds: recoveryDuration)
            }
            emitRecognitionEvent(
                .recoveryFailed(text: recoveryPartialText, message: failureMessage),
                ownerGeneration: generation
            )
            DebugFileLogger.log("recovery failed, partial=\(recoveryPartialText.count) chars")
        }

        clearRecoveryState()
        state = .idle
        currentTranscript = .empty
        resetSessionLLMState()
        restoreVolumeUnlessBufferedCapture()
        warmUpASRConnection()
    }

    private func normalizedRecoveryText(_ text: String) -> String {
        formattedOutputText(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func formattedOutputText(_ text: String) -> String {
        Self.formattedOutputText(text, mode: currentMode)
    }

    /// Injects a saved recovery partial as one actor-serialized side effect.
    ///
    /// Args:
    ///   text: Normalized partial transcript retained after stream failure.
    ///   ownerGeneration: Recovery generation that owns the paste operation.
    private func injectRecoveryPartial(
        _ text: String,
        ownerGeneration: Int
    ) {
        guard sessionGeneration == ownerGeneration, state == .recovering else {
            DebugFileLogger.log(
                "recovery partial injection skipped for stale owner=\(ownerGeneration)"
            )
            return
        }
        guard validateCapturedTarget().permitsDelivery else { return }
        let engine = injectionEngine
        let retainsClipboardResult = clipboardOutputPolicy.retainsNormalResult
        engine.clipboardRetention = retainsClipboardResult
            ? .retainResult
            : .restoreOriginal
        _ = engine.inject(text)
    }

    private func saveRecoveryHistory(status: String, finalText: String) async {
        let recordId = recoveryRecordId ?? UUID().uuidString
        recoveryRecordId = recordId
        await historyStore.insert(HistoryRecord(
            id: recordId,
            createdAt: recoveryCreatedAt ?? Date(),
            durationSeconds: recoveryDuration,
            rawText: recoveryRawPartialText,
            processingMode: recoveryModeName,
            processedText: nil,
            finalText: finalText,
            status: status,
            characterCount: finalText.count,
            asrProvider: recoveryProvider.displayName,
            asrModel: recoveryASRModel
        ))
    }

    private func clearRecoveryState() {
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryInterruptPromptShown = false
        recoveryRecordId = nil
        recoveryCreatedAt = nil
        recoveryRawPartialText = ""
        recoveryPartialText = ""
        recoveryDuration = 0
        recoveryModeName = nil
        recoveryProvider = .volcano
        recoveryASRModel = nil
        currentConfig = nil
    }

    // MARK: - ASR Events

    /// Checks whether a delayed producer still owns the active recording.
    ///
    /// Args:
    ///   expectedGeneration: Session generation captured by the producer.
    ///
    /// Returns:
    ///   `true` only for the matching recording generation.
    private func isRecordingGeneration(_ expectedGeneration: Int) -> Bool {
        expectedGeneration == sessionGeneration && state == .recording
    }

    /// Checks whether an asynchronous continuation still owns this session.
    ///
    /// Args:
    ///   expectedGeneration: Session generation captured before suspension.
    ///
    /// Returns:
    ///   `true` while the generation remains active and is not resetting.
    private func ownsSession(_ expectedGeneration: Int) -> Bool {
        expectedGeneration == sessionGeneration
            && state != .idle
            && state != .resetting
    }

    private func handleASREvent(_ event: RecognitionEvent, expectedGeneration: Int) {
        guard expectedGeneration == sessionGeneration, state != .idle else {
            DebugFileLogger.log("ignoring stale ASR event for gen=\(expectedGeneration), active=\(sessionGeneration)")
            return
        }
        switch event {
        case .ready:
            // Deduplicate: ASR clients may emit .ready, but we also emit it
            // on first audio chunk via markReadyIfNeeded(). Route both through
            // the same guard to avoid double-firing the start sound.
            markReadyIfNeeded(ownerGeneration: expectedGeneration)
            return

        default:
            break
        }

        // Notify UI layer for all non-ready events. Streaming errors during
        // recording become recoverable interruptions, not red error toasts.
        if case .error = event, state == .recording {
            // beginStreamRecovery surfaces the user-facing state.
        } else {
            emitRecognitionEvent(event, ownerGeneration: expectedGeneration)
        }

        switch event {
        case .ready:
            break  // handled above

        case .transcript(let transcript):
            let previousText = currentTranscript.displayText
            currentTranscript = transcript
            if !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               transcript.displayText != previousText {
                recordingEndGate?.markSpeech()
            }
            if !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !transcript.composedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hasReceivedASRText = true
            }
            if !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                speechDetected = true
                if let cont = firstStreamingTextCont {
                    firstStreamingTextCont = nil
                    firstStreamingTextTimeoutTask?.cancel()
                    firstStreamingTextTimeoutTask = nil
                    cont.resume(returning: true)
                }
            }
            if let cont = finalTranscriptCont, isTranscriptEffectivelyFinal {
                finalTranscriptCont = nil
                finalTranscriptTimeoutTask?.cancel()
                finalTranscriptTimeoutTask = nil
                cont.resume(returning: transcript.displayText)
            }
            logger.info("Transcript updated: \(transcript.displayText)")

        case .error(let error):
            lastStreamingError = error
            logger.error("ASR error: \(error)")
            if state == .recording, (error as? TerminalASRError)?.isTerminalServerError == true {
                // Quota, billing, auth and rate limiting are verdicts about the
                // account, not a dropped connection. Recovery would retry the
                // same provider until it gives up and would replace the server's
                // wording with a generic interruption notice, which is exactly
                // how an exhausted quota looked like a recording that stopped by
                // itself (issue #290).
                DebugFileLogger.log("terminal ASR server error, skipping recovery: \(error)")
                Task {
                    await self.failWithTerminalServerError(
                        error,
                        expectedGeneration: expectedGeneration
                    )
                }
            } else if state == .recording {
                    Task {
                        await self.beginStreamRecovery(
                            trigger: "ASR error: \(error)",
                            expectedGeneration: expectedGeneration
                        )
                    }
            }

        case .completed:
            logger.info("ASR stream completed")
            // A closed lifecycle is not a successful transcript receipt. Wake failure
            // recovery promptly rather than approving a sentence-final or partial result.
            if let cont = finalTranscriptCont {
                finalTranscriptCont = nil
                finalTranscriptTimeoutTask?.cancel()
                finalTranscriptTimeoutTask = nil
                let text = currentTranscript.displayText
                DebugFileLogger.log("stop: .completed resumed finalTranscriptCont (\(text.count) chars)")
                cont.resume(returning: isTranscriptEffectivelyFinal && !text.isEmpty ? text : nil)
            }
            if state == .recording {
                if lastStreamingError != nil || uploadFailureFlag?.failed == true || !isTranscriptEffectivelyFinal {
                    NSLog("[Session] Server closed ASR after interruption, initiating recovery")
                    DebugFileLogger.log("server completed after streaming interruption")
                    Task {
                        await self.beginStreamRecovery(
                            trigger: "ASR completed after interruption",
                            expectedGeneration: expectedGeneration
                        )
                    }
                } else {
                    NSLog("[Session] Server closed ASR while recording, initiating stop")
                    DebugFileLogger.log("server-initiated stop from recording state")
                    Task {
                        guard self.isRecordingGeneration(expectedGeneration) else { return }
                        await self.stopRecording(expectedGeneration: expectedGeneration)
                    }
                }
            }

        case .processingResult, .processingLabelOverride, .recoveryStarted,
             .recoveryPrompt, .recoverySucceeded, .recoveryFailed,
             .recoveryInterrupted, .finalized, .macActionResult, .agentRoutingResult,
             .selectionAskStarted, .selectionAskAnswerDelta,
             .selectionAskAnswerCompleted, .selectionAskAnswerFailed,
             .reviseProcessing, .reviseCompleted, .reviseFailed,
             .reviseCancelled, .reviseUndone:
            break
        }
    }

    // MARK: - Soniox punctuation helpers

    private static let sonioxPunctuationPrompt = """
    为以下语音识别文本添加标点符号并修正空格。规则:
    1. 根据语义添加合适的标点
    2. 去掉中文之间不必要的空格，中英文之间保留一个空格
    3. 不改任何文字内容
    4. 直接返回结果
    {text}
    """

    private static let chinesePunctuationSet: Set<Character> = [
        "\u{3002}", "\u{FF0C}", "\u{3001}", "\u{FF1B}", "\u{FF1A}",  // 。，、；：
        "\u{FF01}", "\u{FF1F}", "\u{2026}", "\u{2014}", "\u{00B7}",  // ！？…—·
        "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}",              // ""''
        "\u{FF08}", "\u{FF09}", "\u{3010}", "\u{3011}",              // （）【】
        "\u{300A}", "\u{300B}",                                       // 《》
    ]

    private static func stripChinesePunctuation(_ text: String) -> String {
        var result = ""
        var skipSpaces = false
        for char in text {
            if chinesePunctuationSet.contains(char) {
                skipSpaces = true
                continue
            }
            if skipSpaces && char == " " {
                continue
            }
            skipSpaces = false
            result.append(char)
        }
        return result
    }

    // MARK: - Internal helpers

    private func setupAudioChunkPipeline() -> AsyncStream<Data>.Continuation {
        audioChunkContinuation?.finish()
        audioChunkSenderTask?.cancel()

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        audioChunkContinuation = continuation

        // Capture everything needed for sending so the Task body
        // does NOT hop back to the actor.  This prevents a blocking
        // WebSocket send from starving stopRecording().
        let client = asrClient
        let audioInput = ASRProviderRegistry.capabilities(for: activeProvider, config: currentConfig).audioInput
        let expectedGeneration = sessionGeneration

        let failureFlag = UploadFailureFlag()
        self.uploadFailureFlag = failureFlag

        audioChunkSenderTask = Task.detached {
            var chunkCount = 0
            var lastLogTime: ContinuousClock.Instant?
            for await data in stream {
                guard let client else { break }
                let t0 = ContinuousClock.now
                do {
                    switch audioInput {
                    case .pcmData:
                        try await client.sendAudio(data)
                    case .pcmBuffer:
                        guard let buffer = AudioCaptureEngine.makePCMBuffer(from: data) else { continue }
                        try await client.sendAudioBuffer(buffer)
                    }
                } catch {
                    DebugFileLogger.log("audio chunk send failed: \(error)")
                    failureFlag.failed = true
                    Task {
                        await self.beginStreamRecovery(
                            trigger: "audio chunk send failed: \(error)",
                            expectedGeneration: expectedGeneration
                        )
                    }
                    // If send fails, stop pumping — connection is dead.
                    break
                }
                let elapsed = ContinuousClock.now - t0
                chunkCount += 1
                let shouldLog = chunkCount % 50 == 0
                    || elapsed > .milliseconds(200)
                    || lastLogTime == nil
                if shouldLog {
                    DebugFileLogger.log("audio chunk #\(chunkCount) sent \(data.count)B in \(elapsed)")
                    lastLogTime = ContinuousClock.now
                }
            }
        }
        return continuation
    }

    @discardableResult
    private func finishAudioChunkPipeline(timeout: Duration = .seconds(1)) async -> Bool {
        // Detach the owned pipeline before suspending. A newer reset/start may
        // install another pipeline while the drain is in flight; the old drain
        // must never clear or cancel that newer sender.
        let continuation = audioChunkContinuation
        audioChunkContinuation = nil
        continuation?.finish()
        let senderTask = audioChunkSenderTask
        audioChunkSenderTask = nil

        // Give the detached sender a brief window to drain remaining chunks
        // (especially the tail audio from flushRemaining). Since it's detached,
        // this wait does NOT block the actor.
        guard let senderTask else { return true }
        let drained = await withTimeout(timeout) {
            await senderTask.value
        }
        if !drained {
            senderTask.cancel()
            DebugFileLogger.log("audio chunk pipeline drain timeout; sender cancelled")
        }
        return drained
    }

    /// Clears external audio input state without touching the owner capture stream.
    private func clearExternalAudioInputState() {
        focusWindowOwner = nil
        pendingFocusEnd = nil
        usesExternalAudioInput = false
        externalFrameBuffer?.reset()
        externalFrameBuffer = nil
        externalPendingAudioBuffer = nil
    }

    /// Emits the ready event once for the session that owns audio capture.
    ///
    /// Args:
    ///   ownerGeneration: Session generation that started the audio engine.
    private func markReadyIfNeeded(ownerGeneration: Int) {
        guard !hasEmittedReadyForCurrentSession else { return }
        hasEmittedReadyForCurrentSession = true
        recordingStartTime = replayingRecording?.startedAt ?? Date()
        DebugFileLogger.log("session emitting ready")
        emitRecognitionEvent(.ready, ownerGeneration: ownerGeneration)
        logger.info("Recording started")
    }



    private func rememberHistoryLLM(_ runtime: ResolvedLLMRuntime) {
        let provider = runtime.providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = runtime.config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        historyLLMProvider = provider.isEmpty ? nil : String(provider.prefix(80))
        historyLLMModel = model.isEmpty ? nil : String(model.prefix(160))
    }


    /// The clipboard policy applies only to text modes that ultimately target
    /// another application. Ask Anything, Revise and Mac Action keep their
    /// own cancellation semantics.
    private var usesClipboardOutputPolicy: Bool {
        guard case .input = recordingPurpose else { return false }
        return currentMode.supportsOutputFormatting
    }

    private var cancellationSkipsLLM: Bool {
        usesClipboardOutputPolicy
            && completionIntent == .cancelled
            && !clipboardOutputPolicy.processesCancelledResult
    }


    private func clearHistoryLLMMetadata() {
        historyLLMProvider = nil
        historyLLMModel = nil
        historyLLMDurationSeconds = nil
    }

    private func setPendingLLMError(_ error: Error) {
        pendingLLMError = error
    }

    private func finalizePolishedOutput(
        output: String,
        input: String,
        runtime: ResolvedLLMRuntime?,
        ownerGeneration: Int
    ) async -> (text: String, rejected: Bool) {
        if currentMode.id == ProcessingMode.formalWritingId {
            return await finalizeVoicePolish(
                output: output, input: input, runtime: runtime, ownerGeneration: ownerGeneration
            )
        }
        guard currentMode.id == ProcessingMode.intelliSenseId else {
            return (output, false)
        }
        let result = IntelliSenseOutputValidator.process(
            input: input,
            candidate: output,
            context: intelliSenseRequestContext?.snapshot
        )
        intelliSenseLastProcessingResult = result
        DebugFileLogger.log(
            "intelli sense validation candidateLength=\(output.count) finalLength=\(result.finalText.count) correction=\(result.correctionAnalysis.containsExplicitCorrection)"
        )
        switch result.decision {
        case .accept:
            return (result.finalText, false)
        case .acceptWithWarnings(let warnings):
            DebugFileLogger.log(
                "intelli sense guard warnings=\(warnings.map(\.rawValue).joined(separator: ","))"
            )
            return (result.finalText, false)
        case .reject(let reason):
            intelliSenseGuardRejected = true
            DebugFileLogger.log("intelli sense guard rejected reason=\(reason.rawValue)")
            return (result.finalText, true)
        }
    }

    /// Checks the built-in mode against the transcript before any layout-only pass.
    private func finalizeVoicePolish(
        output: String,
        input: String,
        runtime: ResolvedLLMRuntime?,
        ownerGeneration: Int
    ) async -> (text: String, rejected: Bool) {
        guard currentMode.prompt == ProcessingMode.formalWritingPromptTemplate,
              ownsSession(ownerGeneration), !cancellationSkipsLLM else { return (output, false) }

        let validation = VoicePolishValidation(transcript: input)
        let sourceOutline = VoicePolishLayout.spokenOutline(in: validation.source)
        let fallback = sourceOutline?.text ?? validation.source
        let expectedItems = sourceOutline?.itemCount ?? ListStructureIntentAnalyzer.listItemCount(in: input)

        func render(_ candidate: String) -> String {
            let cleaned = SpokenTranscriptRepair.clean(candidate, supportedBy: input)
            return VoicePolishLayout.spokenOutline(in: cleaned)?.text ?? cleaned
        }

        func issue(in candidate: String) -> String? {
            if let issue = validation.issue(in: candidate) { return issue.rawValue }
            guard expectedItems < 2 || ListStructureIntentAnalyzer.listItemCount(in: candidate) >= expectedItems else {
                return "missingItems"
            }
            return nil
        }

        let polished = render(output)
        if let reason = issue(in: polished) {
            DebugFileLogger.log("voice polish initial draft failed review reason=\(reason)")
            guard let runtime else { return (fallback, true) }
            let redo = """
            逐句核对整段口述后再出稿。保留原文中每件独立事项以及它的条件、理由、例子和补充。优先保留原词和原句。只删除明确废弃的说法、无意义的口水词和结巴。核对每一次改口，保留最后确认的说法。将并列独立事项按原顺序编号换段，只返回完整正文。
            """
            let result = await performFormattingRetry(
                text: input, prompt: redo, runtime: runtime,
                inputBoundary: .isolatedTranscript(.empty), timeoutSeconds: 8, operation: "voice polish redo"
            )
            guard ownsSession(ownerGeneration), !cancellationSkipsLLM else { return (fallback, true) }
            historyLLMDurationSeconds = (historyLLMDurationSeconds ?? 0) + result.durationSeconds
            if let text = result.text {
                let revised = render(text)
                if issue(in: revised) == nil { return (revised, false) }
            }
            DebugFileLogger.log("voice polish used transcript after failed review")
            return (fallback, true)
        }

        guard let runtime, let layout = VoicePolishLayout(collapsed: polished) else { return (polished, false) }
        let result = await performFormattingRetry(
            text: layout.numberedSentences, prompt: VoicePolishLayout.instructions,
            runtime: runtime, inputBoundary: .paragraphBreakSelection,
            timeoutSeconds: 4, operation: "voice polish paragraph layout"
        )
        guard ownsSession(ownerGeneration), !cancellationSkipsLLM else { return (polished, false) }
        historyLLMDurationSeconds = (historyLLMDurationSeconds ?? 0) + result.durationSeconds
        return (result.text.flatMap(layout.applying) ?? polished, false)
    }

    /// Keeps learned reference data outside processing instructions for every supported mode.
    ///
    /// Args:
    ///   properNounReferenceData: Bounded, escaped data selected for this transcript only.
    /// Returns:
    ///   The existing input boundary, with reference data attached only when available.
    private func llmInputBoundaryForCurrentMode(properNounReferenceData: String? = nil) -> LLMInputBoundary {
        guard currentMode.id == ProcessingMode.formalWritingId else {
            if let properNounReferenceData, !properNounReferenceData.isEmpty {
                return .inlineWithReferences(properNounReferenceData)
            }
            return .inline
        }
        let contextData = intelliSenseRequestContext.map {
            IntelliSensePromptBuilder.contextData($0.snapshot, settings: $0.settings)
        } ?? ""
        return .isolatedTranscript(LLMInputContext(
            prompt: currentMode.prompt,
            selectedText: promptContext.selectedText,
            clipboardText: promptContext.clipboardText,
            automaticInputContext: contextData.isEmpty ? nil : contextData,
            properNounReferenceData: properNounReferenceData
        ))
    }

    /// Freezes spelling evidence alongside the existing request without adding model or AX calls.
    ///
    /// Args:
    ///   text: The final transcript used by this request, after explicit snippet application.
    ///   ownerGeneration: Recording that owns the destination context and model invocation.
    /// Returns:
    ///   Immutable prompt and boundary values, or nil after cancellation or a generation change.
    private func prepareModeLLMRequest(
        text: String, ownerGeneration: Int
    ) async -> (prompt: String, inputBoundary: LLMInputBoundary)? {
        let prompt = await promptForCurrentMode(text: text, ownerGeneration: ownerGeneration)
        guard sessionGeneration == ownerGeneration, !Task.isCancelled else { return nil }
        let originalBoundary = llmInputBoundaryForCurrentMode()
        guard ProperNounPromptReferences.supports(modeID: currentMode.id),
              let context = intelliSenseRequestContext, context.generation == ownerGeneration,
              context.settings.privacyPolicyAvailable,
              context.snapshot.availability != .sensitive,
              context.snapshot.availability != .blacklisted,
              !context.settings.blacklistedApps.contains(where: {
                  $0.bundleIdentifier == context.snapshot.bundleIdentifier
              }) else { return (prompt, originalBoundary) }

        let vocabulary: ProperNounPromptReferences.Snapshot
        do {
            #if DEBUG
            if let properNounReferencesForTesting {
                vocabulary = try await properNounReferencesForTesting()
            } else {
                vocabulary = try ProperNounPromptReferences.loadSnapshot()
            }
            #else
            vocabulary = try ProperNounPromptReferences.loadSnapshot()
            #endif
        } catch {
            DebugFileLogger.log("proper noun references unavailable; retaining original polishing request")
            guard sessionGeneration == ownerGeneration, !Task.isCancelled else { return nil }
            return (prompt, originalBoundary)
        }
        guard sessionGeneration == ownerGeneration, !Task.isCancelled else { return nil }
        let nearbyText = context.snapshot.availability == .full ? ProperNounPromptReferences.nearbyText(
            before: context.snapshot.contextBeforeCursor, after: context.snapshot.contextAfterCursor
        ) : ""
        let data = ProperNounPromptReferences.data(
            text: text, snapshot: vocabulary, bundleIdentifier: context.snapshot.bundleIdentifier, nearbyText: nearbyText
        )
        return (prompt, llmInputBoundaryForCurrentMode(properNounReferenceData: data))
    }

    /// Adds destination context to the selected mode without replacing its processing task.
    ///
    /// Args:
    ///   text: Current transcript, used by Intelli Sense's transcript-aware rules.
    ///   ownerGeneration: Session that owns this prompt and its captured destination.
    /// Returns:
    ///   The mode prompt with bounded context data when available.
    private func promptForCurrentMode(
        text: String? = nil,
        ownerGeneration: Int? = nil
    ) async -> String {
        let generation = ownerGeneration ?? sessionGeneration
        let mode = currentMode
        await resolvePromptContextIfNeeded(generation: generation)
        guard generation == sessionGeneration else { return mode.prompt }

        let basePrompt: String
        if mode.id == ProcessingMode.translationModeId,
           let context = translationRequestContext,
           context.generation == generation {
            basePrompt = context.prompt
        } else if mode.id == ProcessingMode.formalWritingId {
            basePrompt = promptContext.expandTrustedContextVariables(mode.prompt)
        } else {
            basePrompt = promptContext.expandContextVariables(mode.prompt)
        }
        guard mode.usesAutomaticInputContext else { return basePrompt }
        if let context = intelliSenseRequestContext, context.generation == generation {
            return contextualPrompt(basePrompt, mode: mode, text: text, context: context)
        }

        // A prompt alone must not trigger reads; the recording/manual-input lifecycle
        // establishes the destination and captures the context before generation.
        guard intelliSenseSettings != nil || intelliSenseContextTask != nil else { return basePrompt }
        let settings: IntelliSenseSettings
        if let intelliSenseSettings {
            settings = intelliSenseSettings
        } else {
            settings = await IntelliSenseSettingsStore.shared.load()
            guard generation == sessionGeneration else { return mode.prompt }
        }
        let snapshot: IntelliSenseContextSnapshot
        if let task = intelliSenseContextTask {
            let captured = await task.value
            guard generation == sessionGeneration else { return mode.prompt }
            snapshot = captured.snapshot
            intelliSenseInputBinding = captured.binding
        } else if let target = intelliSenseTarget {
            snapshot = .appOnly(target)
        } else {
            snapshot = .appOnly(TargetApplicationContext(
                processIdentifier: nil,
                bundleIdentifier: targetBundleId,
                displayName: nil
            ))
        }
        let expressionProfile: EffectiveExpressionProfile?
        if mode.id == ProcessingMode.intelliSenseId,
           !intelliSenseCrossModeFallback,
           settings.privacyPolicyAvailable,
           settings.expressionLearningEnabled,
           snapshot.availability != .blacklisted,
           snapshot.availability != .sensitive {
            expressionProfile = await ExpressionProfileStore.shared.effectiveProfile(
                bundleIdentifier: snapshot.bundleIdentifier,
                category: snapshot.appCategory
            )
            guard generation == sessionGeneration else { return mode.prompt }
        } else {
            expressionProfile = nil
        }
        DebugFileLogger.log(
            "automatic input context app=\(snapshot.appCategory.rawValue) control=\(snapshot.controlCategory.rawValue) availability=\(snapshot.availability.rawValue) beforeLength=\(snapshot.contextBeforeCursor.count) afterLength=\(snapshot.contextAfterCursor.count) truncated=\(snapshot.wasTruncated) expression=\(settings.expressionLearningEnabled) correction=\(settings.correctionDetectionEnabled) profileScope=\(expressionProfile?.sourceScope ?? "none") profileDirectives=\(expressionProfile?.directives.count ?? 0)"
        )
        let context = IntelliSenseRequestContext(
            settings: settings,
            snapshot: snapshot,
            expressionProfile: expressionProfile,
            startingModeID: intelliSenseStartedModeID ?? mode.id,
            generation: generation
        )
        intelliSenseRequestContext = context
        return contextualPrompt(basePrompt, mode: mode, text: text, context: context)
    }

    /// Reuses bounded context data while keeping each mode's own task and output contract.
    ///
    /// Args:
    ///   basePrompt: Prompt after explicit context placeholders have been resolved.
    ///   mode: Selected processing mode; only Intelli Sense applies its scene/style rules.
    ///   text: Current transcript for Intelli Sense's content-aware formatting.
    ///   context: Frozen context and policy for this request.
    /// Returns:
    ///   A single prompt for the existing model call; this never creates another call.
    private func contextualPrompt(
        _ basePrompt: String, mode: ProcessingMode, text: String?,
        context: IntelliSenseRequestContext
    ) -> String {
        if mode.id == ProcessingMode.intelliSenseId {
            return IntelliSensePromptBuilder.build(request: IntelliSenseRequest(
                text: text ?? "", context: context.snapshot, settings: context.settings,
                expressionProfile: context.expressionProfile
            ))
        }
        let supplement = IntelliSensePromptBuilder.contextInstructions(
            context.snapshot, settings: context.settings
        )
        guard !supplement.isEmpty else { return basePrompt }
        // Voice Polish keeps every external text field in the lower-priority data
        // message. Only the normative rules accompany its system prompt.
        let instructions = mode.id == ProcessingMode.formalWritingId
            ? IntelliSensePromptBuilder.contextRules : supplement
        return instructions + "\n\n# 当前处理任务\n" + basePrompt
    }

    private func applyOutputSnippets(to text: String, bundleId: String?) -> SnippetApplication {
        #if DEBUG
        if let applySnippetsForTesting { return applySnippetsForTesting(text, bundleId) }
        #endif
        return SnippetStorage.applyEffectiveTracking(to: text, bundleId: bundleId)
    }

    /// Reads the current learning policy independently of the frozen generation prompt.
    ///
    /// Returns:
    ///   Current privacy restrictions, or the store's fail-closed unavailable policy.
    private func latestLearningSettings() async -> IntelliSenseSettings {
        #if DEBUG
        if let learningSettingsForTesting { return await learningSettingsForTesting() }
        #endif
        return await IntelliSenseSettingsStore.shared.load()
    }

    private var refreshesInputContextAtProcessing: Bool {
        currentMode.usesAutomaticInputContext && !isAutomationTarget && !isManualInput
    }

    private func currentInputContextTarget() -> TargetApplicationContext {
        #if DEBUG
        if let targetForTesting { return targetForTesting() }
        #endif
        let app = requiresCapturedDeliveryTarget
            ? deliveryTarget?.application : FocusedInputResolver.currentApplication()
        return TargetApplicationContext(
            processIdentifier: app?.processIdentifier,
            bundleIdentifier: app?.bundleIdentifier,
            displayName: app?.localizedName
        )
    }

    /// Freezes the destination and its bounded context immediately before generation.
    ///
    /// Args:
    ///   generation: Session that owns this asynchronous read.
    private func refreshInputProcessingContext(generation: Int) async {
        guard let settings = intelliSenseSettings else { return }
        var target = currentInputContextTarget()
        var captured: CapturedIntelliSenseContext
        intelliSenseInputBinding = nil
        if !validateCapturedTarget().permitsDelivery {
            // Never inspect the new foreground field on behalf of an older queued segment.
            var snapshot = IntelliSenseContextSnapshot.appOnly(target)
            snapshot.captureReason = .targetChanged
            captured = CapturedIntelliSenseContext(snapshot: snapshot, binding: nil)
            intelliSenseContextTask?.cancel()
            intelliSenseTarget = target
            intelliSenseContextTask = Task { captured }
            intelliSenseRequestContext = nil
            return
        }
        #if DEBUG
        if let captureContextForTesting {
            captured = CapturedIntelliSenseContext(
                snapshot: await captureContextForTesting(target, settings), binding: nil
            )
        } else {
            captured = await IntelliSenseContextCapturer.captureBound(target: target, settings: settings)
        }
        #else
        captured = await IntelliSenseContextCapturer.captureBound(target: target, settings: settings)
        #endif
        guard sessionGeneration == generation, !Task.isCancelled else { return }
        // AX capture can take up to 300 ms. If the app changed meanwhile, discard
        // its text and use the new app's scene rather than chase focus or delay LLM.
        let currentTarget = currentInputContextTarget()
        if currentTarget.processIdentifier != target.processIdentifier
            || currentTarget.bundleIdentifier != target.bundleIdentifier {
            target = currentTarget
            var snapshot = IntelliSenseContextSnapshot.appOnly(target)
            snapshot.captureReason = .targetChanged
            if settings.isBlacklisted(bundleIdentifier: target.bundleIdentifier) {
                snapshot.availability = .blacklisted
                snapshot.captureReason = .blacklisted
            }
            captured = CapturedIntelliSenseContext(snapshot: snapshot, binding: nil)
        } else if !validateCapturedTarget().permitsDelivery {
            var snapshot = IntelliSenseContextSnapshot.appOnly(target)
            snapshot.captureReason = .targetChanged
            captured = CapturedIntelliSenseContext(snapshot: snapshot, binding: nil)
        }
        intelliSenseContextTask?.cancel()
        intelliSenseTarget = target
        intelliSenseInputBinding = captured.binding
        intelliSenseContextTask = Task { captured }
        intelliSenseRequestContext = nil
        intelliSenseLastProcessingResult = nil
        intelliSenseGuardRejected = false
        DebugFileLogger.log(
            "intelli sense processing context refreshed bundle=\(target.bundleIdentifier ?? "none") "
                + "reason=\(captured.snapshot.captureReason?.rawValue ?? "unknown") bound=\(captured.binding != nil)"
        )
    }

    /// Checks the generation-time owner without retargeting or regenerating output.
    ///
    /// Args:
    ///   generation: Session that is about to deliver the result.
    /// Returns:
    ///   True when no contextual request was made, or its known target still matches.
    private func inputContextDeliveryTargetMatches(generation: Int) -> Bool {
        guard let request = intelliSenseRequestContext, request.generation == generation,
              currentMode.usesAutomaticInputContext else { return true }
        guard let expected = intelliSenseTarget else { return false }
        let current = currentInputContextTarget()
        // The engine checks the precise control/revision before accessing the
        // clipboard and immediately before dispatch. Avoid a third AX read here.
        return Self.matchesIntelliSenseDeliveryTarget(expected: expected, current: current)
    }

    /// Compares process identity even when two running applications share a bundle identifier.
    ///
    /// Args:
    ///   expected: Target chosen for generation.
    ///   current: Current keyboard owner, or the separately revalidated queued owner.
    /// Returns:
    ///   Whether the available application identities agree; absent identity fails closed.
    nonisolated static func matchesIntelliSenseDeliveryTarget(
        expected: TargetApplicationContext, current: TargetApplicationContext
    ) -> Bool {
        expected.matchesDeliveryTarget(current)
    }

    private func clearIntelliSenseSessionContext() {
        intelliSenseContextTask?.cancel()
        intelliSenseContextTask = nil
        intelliSenseInputBinding = nil
        intelliSenseRequestContext = nil
        intelliSenseSettings = nil
        intelliSenseTarget = nil
        intelliSenseStartedModeID = nil
        intelliSenseCrossModeFallback = false
        intelliSenseGuardRejected = false
        intelliSenseLastProcessingResult = nil
    }

    private func clearTranslationSessionContext() {
        translationRequestContext = nil
    }

    private func resolveTranslationOutputWithRetry(
        _ candidate: String,
        sourceText: String
    ) async throws -> String {
        guard let context = translationRequestContext,
              context.generation == sessionGeneration else {
            throw TranslationError.llmUnavailable
        }
        let ownerGeneration = context.generation

        let initialDecision = TranslationOutputValidator.production.validate(
            candidate,
            target: context.target
        )
        switch translationValidationAction(
            initialDecision,
            attempt: .initial,
            target: context.target
        ) {
        case .accept:
            return candidate
        case .reject(let failure):
            throw translationError(for: failure, target: context.target)
        case .retry:
            break
        }

        guard let runtime = await resolveLLMRuntime() else {
            throw TranslationError.llmUnavailable
        }
        guard ownerGeneration == sessionGeneration else { throw CancellationError() }
        rememberHistoryLLM(runtime)
        let retryPrompt = TranslationPromptBuilder.retryPrompt(target: context.target)
        DebugFileLogger.log(
            "translation retry started reason=unexpectedLanguage target=\(context.target.rawValue) model=\(runtime.config.model) input=\(sourceText.count)chars"
        )
        let retryOutcome = await performFormattingRetry(
            text: sourceText, prompt: retryPrompt, runtime: runtime,
            inputBoundary: .inline, timeoutSeconds: 15, operation: "translation retry"
        )
        guard ownerGeneration == sessionGeneration else { throw CancellationError() }
        historyLLMDurationSeconds = (historyLLMDurationSeconds ?? 0)
            + retryOutcome.durationSeconds
        guard let retryResult = retryOutcome.text else {
            throw TranslationError.llmUnavailable
        }

        let cleanedRetry = retryResult
        let retryDecision = TranslationOutputValidator.production.validate(
            cleanedRetry,
            target: context.target
        )
        switch translationValidationAction(
            retryDecision,
            attempt: .retry,
            target: context.target
        ) {
        case .accept:
            DebugFileLogger.log(
                "translation retry completed decision=accept target=\(context.target.rawValue) chars=\(cleanedRetry.count)"
            )
            return cleanedRetry
        case .retry:
            assertionFailure("Retry validation must not request another retry")
            throw TranslationError.unexpectedLanguage(context.target)
        case .reject(let failure):
            throw translationError(for: failure, target: context.target)
        }
    }

    private func translationValidationAction(
        _ decision: TranslationValidationDecision,
        attempt: TranslationValidationAttempt,
        target: TranslationLanguage
    ) -> TranslationValidationAction {
        let action = TranslationValidationPolicy.action(for: decision, attempt: attempt)
        switch (decision, action) {
        case (.accept, .accept):
            DebugFileLogger.log(
                "translation validation decision=accept target=\(target.rawValue) attempt=\(String(describing: attempt))"
            )
        case (.acceptWithWarning(let warning), .accept):
            DebugFileLogger.log(
                "translation validation decision=warning target=\(target.rawValue) attempt=\(String(describing: attempt)) warning=\(String(describing: warning))"
            )
        case (.acceptWithWarning(let warning), .retry):
            DebugFileLogger.log(
                "translation validation decision=retry target=\(target.rawValue) warning=\(String(describing: warning))"
            )
        case (_, .reject(let failure)):
            DebugFileLogger.log(
                "translation validation decision=reject target=\(target.rawValue) attempt=\(String(describing: attempt)) failure=\(String(describing: failure))"
            )
        default:
            break
        }
        return action
    }

    private func translationError(
        for failure: TranslationValidationFailure,
        target: TranslationLanguage
    ) -> TranslationError {
        switch failure {
        case .emptyOutput:
            return .emptyOutput
        case .unsafeStructure:
            return .unsafeOutput
        case .unexpectedLanguage:
            return .unexpectedLanguage(target)
        }
    }

    private func performFormattingRetry(
        text: String,
        prompt: String,
        runtime: ResolvedLLMRuntime,
        inputBoundary: LLMInputBoundary,
        timeoutSeconds: Int,
        operation: String
    ) async -> TimedLLMResult {
        let ownerGeneration = sessionGeneration
        let modeName = currentMode.name
        let requestStartedAt = Date()
        return await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let retryTask = Task {
                guard self.ownsSession(ownerGeneration), !self.cancellationSkipsLLM, !Task.isCancelled else {
                    return TimedLLMResult(text: nil, durationSeconds: 0)
                }
                do {
                    let result = try await runtime.client.process(
                        text: text,
                        prompt: prompt,
                        config: runtime.config,
                        inputBoundary: inputBoundary,
                        invocationContext: .dictation(modeName: modeName)
                    )
                    DebugFileLogger.log(
                        "\(operation) response chars=\(result.count) model=\(runtime.config.model)"
                    )
                    return TimedLLMResult(
                        text: result,
                        durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt))
                    )
                } catch {
                    DebugFileLogger.log("\(operation) failed error=\(error)")
                    return TimedLLMResult(
                        text: nil,
                        durationSeconds: max(0, Date().timeIntervalSince(requestStartedAt))
                    )
                }
            }
            Task {
                let result = await retryTask.value
                if finished.withLock({ let old = $0; $0 = true; return !old }) {
                    continuation.resume(returning: result)
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if finished.withLock({ let old = $0; $0 = true; return !old }) {
                    retryTask.cancel()
                    DebugFileLogger.log("\(operation) timeout after \(timeoutSeconds)s")
                    continuation.resume(returning: TimedLLMResult(
                        text: nil,
                        durationSeconds: Double(timeoutSeconds)
                    ))
                }
            }
        }
    }

    private func failTranslation(
        _ error: Error,
        rawText: String,
        myGeneration: Int
    ) async {
        DebugFileLogger.log("translation failed reason=\(String(describing: error))")
        let duration = recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0
        await historyStore.insert(HistoryRecord(
            id: UUID().uuidString,
            createdAt: Date(),
            durationSeconds: duration,
            rawText: rawText,
            processingMode: currentMode.name,
            processedText: nil,
            finalText: rawText,
            status: "translation_error",
            characterCount: rawText.count,
            asrProvider: isManualInput ? "manual" : activeProvider.displayName,
            asrModel: isManualInput ? nil : currentASRModelLabel(for: activeProvider),
            llmProvider: historyLLMProvider,
            llmModel: historyLLMModel,
            asrDurationSeconds: historyASRDurationSeconds,
            llmDurationSeconds: historyLLMDurationSeconds,
            postSnippetText: historySnippetApplication?.text,
            appliedSnippets: historySnippetApplication?.appliedRules
        ))
        guard sessionGeneration == myGeneration, state != .idle else { return }
        if !isManualInput { KeychainService.addASRUsage(seconds: duration) }
        SoundFeedback.playError()
        emitRecognitionEvent(.error(error), ownerGeneration: myGeneration)
        emitRecognitionEvent(.completed, ownerGeneration: myGeneration)
        if sessionGeneration == myGeneration {
            state = .idle
            currentTranscript = .empty
            hasEmittedReadyForCurrentSession = false
        }
        resetSessionLLMState()
        restoreVolumeUnlessBufferedCapture()
        if !isManualInput { warmUpASRConnection() }
    }

    private func makeIntelliSenseHistoryTraceJSON(
        input: String,
        finalText: String,
        processingFailed: Bool
    ) async -> String? {
        guard currentMode.id == ProcessingMode.intelliSenseId,
              intelliSenseStartedModeID == ProcessingMode.intelliSenseId,
              !intelliSenseCrossModeFallback else { return nil }

        let settings: IntelliSenseSettings
        if let frozenSettings = intelliSenseRequestContext?.settings ?? intelliSenseSettings {
            settings = frozenSettings
        } else {
            settings = await IntelliSenseSettingsStore.shared.load()
        }
        let snapshot: IntelliSenseContextSnapshot
        if let frozen = intelliSenseRequestContext?.snapshot {
            snapshot = frozen
        } else if let task = intelliSenseContextTask {
            snapshot = await task.value.snapshot
        } else if let target = intelliSenseTarget {
            snapshot = .appOnly(target)
        } else {
            snapshot = .unavailable
        }
        let promptInput = IntelliSensePromptInput(
            context: snapshot,
            settings: settings,
            expressionProfile: intelliSenseRequestContext?.expressionProfile
        )
        let trace = IntelliSenseHistoryTraceBuilder.build(
            input: input,
            finalText: finalText,
            promptInput: promptInput,
            processingResult: intelliSenseLastProcessingResult,
            processingFailed: processingFailed
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(trace) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func resetSessionLLMState() {
        clearIntelliSenseSessionContext()
        clearTranslationSessionContext()
    }

    /// Clears state used by focus wakeup silence auto-stop.
    private func resetAutoStopState() {
        recordingEndGate = nil
        allowsFalseStartCancellation = false
        autoStopOnSilence = false
        autoStopRMSWindow = []
        autoStopEffectiveThreshold = 0
        autoStopLoggedSpeechSource = false
        autoStopRecordedSpeechProfile = false
        autoStopSpeechProfileCandidateRMS = 0
        autoStopFalseStartTask?.cancel()
        autoStopFalseStartTask = nil
    }

    /// Starts the focus false-start timer used by RMS-triggered recordings.
    ///
    /// Args:
    ///   expectedGeneration: Session generation that must still be active when the timer fires.
    private func scheduleAutoStopFalseStart(expectedGeneration: Int) {
        autoStopFalseStartTask?.cancel()
        let timeout = Self.focusFalseStartTimeout()
        guard timeout > 0 else { return }
        autoStopFalseStartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(timeout * 1000)))
            guard let self, !Task.isCancelled else { return }
            await self.cancelAutoStopFalseStartIfNeeded(
                expectedGeneration: expectedGeneration,
                timeout: timeout
            )
        }
    }

    /// Cancels a focus RMS recording when ASR never returns text.
    ///
    /// Args:
    ///   expectedGeneration: Session generation captured when the false-start timer was armed.
    ///   timeout: Timeout in seconds used for logging.
    private func cancelAutoStopFalseStartIfNeeded(expectedGeneration: Int, timeout: Double) async {
        guard expectedGeneration == sessionGeneration,
              autoStopOnSilence,
              state == .recording else {
            return
        }
        let transcriptText = currentTranscript.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard transcriptText.isEmpty else { return }
        if Self.shouldUseStartupAudioFallback(
            speechDetected: speechDetected,
            streamingPipelineReady: audioChunkContinuation != nil
        ) {
            DebugFileLogger.log(
                "focus wakeup: startup timeout after speech; finalizing buffered audio"
            )
            autoStopOnSilence = false
            onAutoStop?(workerPresentationID)
            await stopRecording(expectedGeneration: expectedGeneration)
            return
        }
        DebugFileLogger.log("focus wakeup: false start cancelled after \(timeout)s without ASR text")
        autoStopOnSilence = false
        onAutoCancel?(workerPresentationID)
        await cancelRecording()
    }

    /// Updates focus auto-stop state from one 20ms live audio frame.
    ///
    /// Args:
    ///   data: PCM16 little-endian 20ms audio frame captured during recording.
    ///   expectedGeneration: Session generation captured when the audio callback was installed.
    private func handleAutoStopAudioFrame(_ data: Data, expectedGeneration: Int) async {
        guard expectedGeneration == sessionGeneration,
              autoStopOnSilence,
              state == .recording else {
            return
        }

        if allowsFalseStartCancellation, FocusVoiceStandard.openingThreshold(deviceUID: recordingAudioDeviceUID) == nil {
            updateSpeechProfile(data)
        }
        let ended = recordingEndGate?.consume(data) == true
        if recordingEndGate?.hasDetectedSpeech == true { markSpeechDetected() }
        if ended { await finishAutomaticRecording(reason: "lowRMS", owner: expectedGeneration) }
    }

    /// This marker arrives on the same serial delivery queue as the last capture packet.
    func finishFocusWindow(expectedGeneration: Int, reason: String) async {
        if bufferedWindowOwner == expectedGeneration, bufferedRecordings.snapshot().activeID == expectedGeneration {
            autoStopBufferedCapture(id: expectedGeneration)
            return
        }
        guard focusWindowOwner == expectedGeneration, sessionGeneration == expectedGeneration,
              usesExternalAudioInput, autoStopOnSilence else { return }
        if state == .starting || (state == .recording && audioChunkContinuation == nil) {
            pendingFocusEnd = reason
            return
        }
        await finishAutomaticRecording(reason: reason, owner: expectedGeneration)
    }

    private func finishAutomaticRecording(reason: String, owner: Int) async {
        guard owner == sessionGeneration, autoStopOnSilence, state == .recording else { return }
        DebugFileLogger.log("recording auto-stop: \(reason) owner=\(owner) \(recordingEndGate?.silenceDescription ?? "")")
        autoStopOnSilence = false
        onAutoStop?(workerPresentationID)
        await stopRecording(expectedGeneration: owner)
    }

    /// Retains the initial speech profile independently of the recording endpoint.
    private func updateSpeechProfile(_ data: Data) {
        let rms = Self.rms16(data)
        let defaults = UserDefaults.standard
        let windowFrames = max(
            1,
            defaults.object(forKey: "tf_focusAutoStopRMSWindowFrames") == nil
                ? 50
                : defaults.integer(forKey: "tf_focusAutoStopRMSWindowFrames")
        )
        if autoStopEffectiveThreshold <= 0 {
            autoStopEffectiveThreshold = Self.autoStopEffectiveThreshold()
        }
        autoStopRMSWindow.append(rms)
        if autoStopRMSWindow.count > windowFrames {
            autoStopRMSWindow.removeFirst(autoStopRMSWindow.count - windowFrames)
        }
        guard autoStopRMSWindow.count >= min(windowFrames, 2) else { return }

        let avg = autoStopRMSWindow.reduce(0, +) / Float(autoStopRMSWindow.count)
        autoStopSpeechProfileCandidateRMS = max(autoStopSpeechProfileCandidateRMS, avg)
        let transcriptText = currentTranscript.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasASRText = !transcriptText.isEmpty
        if !autoStopLoggedSpeechSource {
            if avg >= autoStopEffectiveThreshold {
                DebugFileLogger.log("focus wakeup: first speech avg=\(Int(avg)) threshold=\(Int(autoStopEffectiveThreshold))")
                autoStopLoggedSpeechSource = true
            } else if hasASRText {
                autoStopEffectiveThreshold = Self.autoStopThresholdAfterASRText(
                    currentThreshold: autoStopEffectiveThreshold
                )
                DebugFileLogger.log("focus wakeup: ASR text marks speech avg=\(Int(avg)) threshold=\(Int(autoStopEffectiveThreshold))")
                autoStopLoggedSpeechSource = true
            }
        }
        if hasASRText {
            recordSpeechProfileSampleIfNeeded(avg: autoStopSpeechProfileCandidateRMS, source: "asr")
        }
    }

    /// Records one ASR-confirmed speech RMS sample for future focus wakeup thresholds.
    ///
    /// Args:
    ///   avg: Candidate speech RMS collected during the current recording.
    ///   source: Confirmation source used for diagnostics.
    private func recordSpeechProfileSampleIfNeeded(avg: Float, source: String) {
        guard !autoStopRecordedSpeechProfile else { return }
        guard avg.isFinite, avg > 0 else { return }
        autoStopRecordedSpeechProfile = true
        _ = SpeechRMSProfileStore.record(avg, source: source)
    }

    /// Resolves the effective RMS threshold for focus silence auto-stop.
    ///
    /// Returns:
    ///   A bottom-noise-derived threshold when calibrated, otherwise the
    ///   configured fallback threshold.
    private static func autoStopEffectiveThreshold() -> Float {
        let defaults = UserDefaults.standard
        let fallback = Float(defaults.object(forKey: "tf_focusAutoStopRMSThreshold") as? Double ?? 500)
        return resolveAutoStopEffectiveThreshold(
            noiseSnapshot: NoiseFloorStore.snapshot(),
            fallbackThreshold: fallback,
            triggerThreshold: nil
        )
    }

    /// Resolves the effective RMS threshold for focus silence auto-stop.
    ///
    /// Args:
    ///   triggerThreshold: RMS threshold that triggered this focus recording, if any.
    ///
    /// Returns:
    ///   The threshold used by the current recording's silence gate.
    static func autoStopEffectiveThreshold(triggerThreshold: Float?) -> Float {
        let defaults = UserDefaults.standard
        let fallback = Float(defaults.object(forKey: "tf_focusAutoStopRMSThreshold") as? Double ?? 500)
        return resolveAutoStopEffectiveThreshold(
            noiseSnapshot: NoiseFloorStore.snapshot(),
            fallbackThreshold: fallback,
            triggerThreshold: triggerThreshold
        )
    }

    /// Freezes the same PCM silence tuning for primary and overlapping explicit recordings.
    ///
    /// Args:
    ///   triggerThreshold: Optional threshold already frozen by the capture trigger.
    /// Returns:
    ///   Bounded end-gate tuning captured before the recording begins to consume frames.
    private static func recordingEndGateConfiguration(triggerThreshold: Float?) -> BufferedRecordingEndGate.Configuration {
        BufferedRecordingEndGate.Configuration(
            threshold: Self.autoStopEffectiveThreshold(triggerThreshold: triggerThreshold),
            speechWindowFrames: (UserDefaults.standard.object(forKey: "tf_focusAutoStopRMSWindowFrames") as? Int)
                ?? BufferedRecordingEndGate.Configuration.defaultSpeechWindowFrames
        )
    }

    /// Resolves the RMS threshold used by focus silence auto-stop.
    ///
    /// Args:
    ///   noiseSnapshot: Latest calibrated ambient-noise snapshot, if available.
    ///   fallbackThreshold: User-configured fallback used before calibration succeeds.
    ///   triggerThreshold: RMS threshold that triggered this focus recording, if any.
    ///
    /// Returns:
    ///   The trigger threshold when available, then the calibrated threshold, otherwise the fallback.
    nonisolated static func resolveAutoStopEffectiveThreshold(
        noiseSnapshot: NoiseFloorSnapshot?,
        fallbackThreshold: Float,
        triggerThreshold: Float?
    ) -> Float {
        if let triggerThreshold, triggerThreshold.isFinite, triggerThreshold > 0 {
            return triggerThreshold
        }
        if let noiseSnapshot {
            return max(noiseSnapshot.threshold, Self.autoStopMinRMSThreshold)
        }
        return max(fallbackThreshold, Self.autoStopMinRMSThreshold)
    }

    /// Reads the focus false-start timeout.
    ///
    /// Returns:
    ///   Timeout in seconds, preserving the Python MyType default of 3 seconds.
    private static func focusFalseStartTimeout() -> Double {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "tf_focusFalseStartTimeoutSeconds") == nil
            ? 3.0
            : defaults.double(forKey: "tf_focusFalseStartTimeoutSeconds")
    }

    /// Preserves the RMS stop threshold after ASR has confirmed speech text.
    ///
    /// Args:
    ///   currentThreshold: Current effective RMS threshold.
    ///
    /// Returns:
    ///   The unchanged threshold so start and end gates stay aligned for the session.
    nonisolated static func autoStopThresholdAfterASRText(currentThreshold: Float) -> Float {
        currentThreshold
    }

    /// Calculates RMS from PCM16 audio bytes.
    ///
    /// Args:
    ///   data: PCM16 little-endian audio bytes.
    ///
    /// Returns:
    ///   Root mean square amplitude in Int16 sample units.
    private static func rms16(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sum: Float = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for index in 0..<sampleCount {
                let value = Float(base[index])
                sum += value * value
            }
        }
        return sqrt(sum / Float(sampleCount))
    }

    // MARK: - Timeout Helper

    /// Run a @Sendable closure off-actor with a hard deadline.
    /// Returns true if completed in time. On timeout the operation task is cancelled.
    /// Uses detached tasks + continuation so withTaskGroup can't deadlock.
    private func withTimeout(
        _ duration: Duration,
        operation: @Sendable @escaping () async throws -> Void
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let operationTask = Task.detached {
                let ok: Bool
                do {
                    try await operation()
                    ok = true
                } catch {
                    ok = false
                }
                if finished.withLock({ let old = $0; $0 = true; return !old }) {
                    continuation.resume(returning: ok)
                }
            }
            Task.detached {
                try? await Task.sleep(for: duration)
                if finished.withLock({ let old = $0; $0 = true; return !old }) {
                    operationTask.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// Wait for the ASR to emit a finalized transcript, with timeout.
    /// Realtime adapters must provide their explicit successful complete-session receipt.
    private func awaitFinalTranscript(timeout: Duration) async -> String? {
        if isTranscriptEffectivelyFinal {
            return currentTranscript.displayText
        }
        return await withCheckedContinuation { continuation in
            self.finalTranscriptTimeoutTask?.cancel()
            self.finalTranscriptCont = continuation
            self.finalTranscriptTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, !Task.isCancelled else { return }
                await self.resumeFinalTranscriptOnTimeout()
            }
        }
    }

    private func resumeFinalTranscriptOnTimeout() {
        if let cont = finalTranscriptCont {
            finalTranscriptCont = nil
            finalTranscriptTimeoutTask = nil
            cont.resume(returning: nil)
        }
    }

    private func resumeFirstStreamingTextOnTimeout() {
        if let cont = firstStreamingTextCont {
            firstStreamingTextCont = nil
            firstStreamingTextTimeoutTask = nil
            cont.resume(returning: false)
        }
    }

    /// Uses the same completion contract for primary recognition, buffered input and replay.
    private var isTranscriptEffectivelyFinal: Bool {
        ASRProviderRegistry.capabilities(for: activeProvider, config: currentConfig)
            .acceptsCompletedTranscript(currentTranscript)
    }

    /// Wait for the ASR to emit any non-empty streaming text, with timeout.
    /// Returns true if text arrived, false on timeout.
    private func awaitFirstStreamingText(timeout: Duration) async -> Bool {
        let text = currentTranscript.composedText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return true }
        return await withCheckedContinuation { continuation in
            self.firstStreamingTextTimeoutTask?.cancel()
            self.firstStreamingTextCont = continuation
            self.firstStreamingTextTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, !Task.isCancelled else { return }
                await self.resumeFirstStreamingTextOnTimeout()
            }
        }
    }

    /// Decides whether an early stop must retry from the complete recording.
    ///
    /// Args:
    ///   speechDetected: Whether the current capture observed speech-level audio.
    ///   streamingPipelineReady: Whether buffered chunks can already reach ASR.
    ///
    /// Returns:
    ///   `true` when speech exists but the startup buffer has not been attached to
    ///   a streaming sender yet.
    nonisolated static func shouldUseStartupAudioFallback(
        speechDetected: Bool,
        streamingPipelineReady: Bool
    ) -> Bool {
        speechDetected && !streamingPipelineReady
    }

    /// Decides whether a failed startup connect still owns session teardown.
    ///
    /// Args:
    ///   ownerGeneration: Generation whose `connect()` operation was interrupted.
    ///   activeGeneration: Generation currently owned by the session actor.
    ///   state: Current session state after the interrupted await resumes.
    ///
    /// Returns:
    ///   `true` only while the same generation is still starting or recording.
    ///   A finishing generation belongs to `stopRecording` and must not be reset.
    nonisolated static func shouldResetAfterInterruptedConnect(
        ownerGeneration: Int,
        activeGeneration: Int,
        state: SessionState
    ) -> Bool {
        ownerGeneration == activeGeneration
            && (state == .starting || state == .recording)
    }

    static func shouldAttemptBatchFallback(
        uploadFailed: Bool,
        asrTeardownClean: Bool,
        streamingError: Error?
    ) -> Bool {
        uploadFailed || !asrTeardownClean || streamingError != nil
    }

    /// Only suppress a *new* retry after a cancelled, text-free streaming session
    /// has had its full finalization grace. Normal stops, batch providers, any
    /// previously received text and transport failures keep the recovery path.
    static func shouldSkipCancelledEmptyRetry(
        isCancelled: Bool,
        providerIsStreaming: Bool,
        hasReceivedASRText: Bool,
        audioUploadDrained: Bool,
        endAudioSucceeded: Bool,
        uploadFailed: Bool,
        streamingError: Error?
    ) -> Bool {
        isCancelled && providerIsStreaming && !hasReceivedASRText
            && audioUploadDrained && endAudioSucceeded
            && !uploadFailed && streamingError == nil
    }

    /// Batch / non-streaming providers must strictly produce finalized output.
    /// If a batch provider or its fallback failed without emitting isFinal,
    /// discard unconfirmed partial text to avoid injecting truncated fragments.
    static func resolveEffectiveTranscript(
        currentTranscript: RecognitionTranscript,
        providerIsStreaming: Bool
    ) -> RecognitionTranscript {
        if !providerIsStreaming && !currentTranscript.isFinal {
            return .empty
        }
        return currentTranscript
    }

    static func shouldRunInputModeLLM(
        recordingPurpose: RecordingPurpose,
        mode: ProcessingMode
    ) -> Bool {
        guard case .input = recordingPurpose else { return false }
        return !mode.prompt.isEmpty && mode.executionKind == .recording
    }

    // MARK: - Batch Fallback

    private func focusVoiceStandardSample() -> FocusVoiceStandard.Sample? {
        guard !isManualInput, !isAutomationTarget, FocusWakeupSettings.isEnabled(),
              let uid = recordingAudioDeviceUID,
              AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid == uid,
              FocusVoiceStandard.openingThreshold(deviceUID: uid) == nil,
              let level = FocusVoiceStandard.speechLevel(in: replayingRecording?.chunks ?? [audioForReplay()]) else { return nil }
        return .init(deviceUID: uid, rms: level)
    }

    /// Returns the complete PCM retained by this recording's capture source.
    ///
    /// Returns:
    ///   Audio for a full replay, or empty data when capture produced no samples.
    private func audioForReplay() -> Data {
        #if DEBUG
        if let recordedAudioForTesting { return recordedAudioForTesting }
        #endif
        return usesExternalAudioInput
            ? (externalFrameBuffer?.recordedAudio() ?? Data())
            : audioEngine.getRecordedAudio()
    }

    /// Retries the entire recording with its original provider and offline dictation hints.
    ///
    /// Args:
    ///   audio: All retained PCM samples from this recording.
    ///   config: Provider configuration that was used for live recognition.
    ///   provider: Adapter that owns the recording.
    ///   generation: Recording that owns the audio and any pending context capture.
    /// Returns:
    ///   The completed transcript, or nil if recovery fails or ownership has changed.
    private func attemptBatchFallback(
        audio: Data,
        config: any ASRProviderConfig,
        provider: ASRProvider,
        generation: Int
    ) async -> String? {
        guard ownsSession(generation), !Task.isCancelled else { return nil }
        #if DEBUG
        if let batchFallbackForTesting { return await batchFallbackForTesting() }
        #endif
        let options: ASRRequestOptions
        if let asrRequestOptionsTask {
            options = await asrRequestOptionsTask.value
            guard ownsSession(generation), !Task.isCancelled else { return nil }
        } else {
            options = ASRRequestOptions(enablePunc: true, hotwords: HotwordStorage.loadEffective())
        }
        // Soniox: use async REST API instead of re-streaming
        if provider == .soniox, let sonioxConfig = config as? SonioxASRConfig {
            let bypass = ProxyBypassMode.current.bypassASR
            let hotwords = options.hotwords
            let apiKey = sonioxConfig.apiKey
            DebugFileLogger.log("batch fallback: using Soniox async API (\(audio.count) bytes)")
            let resultTask = Task.detached {
                await SonioxAsyncClient.transcribe(
                    audioData: audio,
                    apiKey: apiKey,
                    hotwords: hotwords,
                    bypassProxy: bypass
                )
            }
            return await withCheckedContinuation { continuation in
                let finished = OSAllocatedUnfairLock(initialState: false)
                Task.detached {
                    let result = await resultTask.value
                    if finished.withLock({ let old = $0; $0 = true; return !old }) {
                        continuation.resume(returning: result?.text)
                    }
                }
                Task.detached {
                    try? await Task.sleep(for: .seconds(90))
                    if finished.withLock({ let old = $0; $0 = true; return !old }) {
                        resultTask.cancel()
                        DebugFileLogger.log("batch fallback (async) timeout after 90s")
                        continuation.resume(returning: nil)
                    }
                }
            }
        }

        // Replay uses the same resource pool, input format and terminal contract as live capture.
        let resources = recognitionResources
        let capabilities = ASRProviderRegistry.capabilities(for: provider, config: config)
        #if DEBUG
        let scriptedClient = offlineReplayClientForTesting
        #else
        let scriptedClient: (any SpeechRecognizer)? = nil
        #endif
        let resultTask = Task.detached { () -> String? in
            guard !Task.isCancelled, let client = scriptedClient ?? ASRProviderRegistry.createSessionClient(
                for: provider, config: config, resources: resources
            ) else { return nil }
            do {
                try await client.connect(config: config, options: options)
                switch capabilities.audioInput {
                case .pcmData: try await client.sendAudio(audio)
                case .pcmBuffer:
                    guard let buffer = AudioCaptureEngine.makePCMBuffer(from: audio) else {
                        await client.disconnect()
                        return nil
                    }
                    try await client.sendAudioBuffer(buffer)
                }
                try await client.endAudio()

                let events = await client.events
                for await event in events {
                    switch event {
                    case .transcript(let transcript) where capabilities.acceptsCompletedTranscript(transcript):
                        await client.disconnect()
                        let text = transcript.authoritativeText.isEmpty
                            ? transcript.composedText : transcript.authoritativeText
                        return text.isEmpty ? nil : text
                    case .error:
                        await client.disconnect()
                        return nil
                    case .completed:
                        await client.disconnect()
                        return nil
                    default:
                        continue
                    }
                }
                await client.disconnect()
                return nil
            } catch {
                DebugFileLogger.log("batch fallback error: \(error)")
                await client.disconnect()
                return nil
            }
        }
        // Bound recovery while allowing the local engine to replay a preserved
        // ten-minute recording and initialize its models after a cold start.
        let policy = capabilities.sessionPolicy
        var fallbackTimeout = policy.connectionTimeout + policy.finalizationTimeout
        if case .exclusive = policy.resource { fallbackTimeout += policy.acquisitionTimeout }
        // The stop caller may outlive forceReset; cancelling only recoveryTask misses that replay.
        let offlineReplay = provider == .doubaoOffline ? resultTask : nil
        if let offlineReplay { doubaoOfflineReplay = (generation, offlineReplay) }
        defer {
            if offlineReplay != nil, doubaoOfflineReplay?.generation == generation { doubaoOfflineReplay = nil }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let finished = OSAllocatedUnfairLock(initialState: false)
                let deadline = Task.detached {
                    do { try await Task.sleep(for: fallbackTimeout) } catch { return }
                    if finished.withLock({ let old = $0; $0 = true; return !old }) {
                        resultTask.cancel()
                        DebugFileLogger.log("batch fallback timeout after \(fallbackTimeout)")
                        continuation.resume(returning: nil)
                    }
                }
                Task.detached {
                    let result = await resultTask.value
                    deadline.cancel()
                    if finished.withLock({ let old = $0; $0 = true; return !old }) {
                        continuation.resume(returning: result)
                    }
                }
            }
        } onCancel: {
            offlineReplay?.cancel()
        }
    }

    // MARK: - Force Reset

    /// Aggressively tear down all resources and return to idle.
    /// Used when a new recording is requested but the session is stuck
    /// (e.g. stopRecording hung on a WebSocket timeout).
    private func forceReset() async {
        NSLog("[Session] forceReset from state=%@", String(describing: state))
        DebugFileLogger.log("forceReset from state=\(state)")

        // Invalidate every producer before the first suspension. `.resetting`
        // keeps awaitIdle() closed until this exact teardown still owns the
        // actor and has finished releasing the previous session's resources.
        sessionGeneration &+= 1
        let resetGeneration = sessionGeneration
        state = .resetting
        agentRouterTask?.cancel()
        agentRouterTask = nil

        if let cont = firstStreamingTextCont {
            firstStreamingTextCont = nil
            firstStreamingTextTimeoutTask?.cancel()
            firstStreamingTextTimeoutTask = nil
            cont.resume(returning: false)
        }
        if let cont = finalTranscriptCont {
            finalTranscriptCont = nil
            finalTranscriptTimeoutTask?.cancel()
            finalTranscriptTimeoutTask = nil
            cont.resume(returning: nil)
        }
        eventConsumptionTask?.cancel()
        eventConsumptionTask = nil
        maxDurationTask?.cancel()
        maxDurationTask = nil
        asrCleanupTask?.cancel()
        asrCleanupTask = nil
        asrCleanupGeneration = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        resetSessionLLMState()
        resetAutoStopState()

        if usesExternalAudioInput {
            DebugFileLogger.log("forceReset: detached external audio input without stopping owner capture")
        } else {
            audioEngine.stop()
        }
        audioEngine.onAudioChunk = nil
        audioEngine.onAudioFrame = nil
        audioEngine.onAudioLevel = nil
        clearExternalAudioInputState()
        isManualInput = false
        weChatHotkeyPasteTarget = nil

        let client = asrClient
        asrClient = nil
        if let client {
            Task.detached { await client.disconnect() }
        }
        await finishAudioChunkPipeline(timeout: .milliseconds(100))

        guard sessionGeneration == resetGeneration, state == .resetting else {
            DebugFileLogger.log("forceReset: superseded teardown ignored")
            return
        }
        state = .idle
        currentTranscript = .empty
        recordingPurpose = .input(.direct)
        promptContext = .empty
        capturedPromptContextRequirements = []
        pendingPromptContextCapture = nil
        pendingSelectionAskRequestContext = nil
        hasEmittedReadyForCurrentSession = false
        currentConfig = nil
        uploadFailureFlag = nil
        lastStreamingError = nil
        clearRecoveryState()
        restoreVolumeUnlessBufferedCapture()
    }

    // MARK: - Revise Implementation

    private func completeRevise(
        prepared: RevisePreparedTarget,
        rawInstruction: String,
        asrDuration: Double?,
        myGeneration: Int
    ) async {
        let trimmedInstruction = rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInstruction.isEmpty else {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.instructionEmpty),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        // Check local deterministic undo
        if ReviseUndoClassifier.isUndoInstruction(trimmedInstruction) {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            guard ownsSession(myGeneration) else { return }
            let undoResult = await ReviseCoordinator.shared.undo()
            guard ownsSession(myGeneration) else { return }
            switch undoResult {
            case .success(let restoredText):
                if let latestRevs = await historyStore.fetchRevisions(sourceRecordID: prepared.sourceRecordID).last {
                    await historyStore.markRevisionUndone(id: latestRevs.id)
                }
                guard sessionGeneration == myGeneration, state != .idle else { return }
                emitRecognitionEvent(
                    .reviseUndone(text: restoredText),
                    ownerGeneration: myGeneration
                )
            case .failure(let failure):
                emitRecognitionEvent(
                    .reviseFailed(failure),
                    ownerGeneration: myGeneration
                )
            }
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        if prepared.isDeletionTombstone {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.noEditableTarget),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        // Budget & sensitive scan
        if prepared.currentText.count > ReviseInputBudget.maxTargetCharacters {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.targetTooLong),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        if trimmedInstruction.count > ReviseInputBudget.maxInstructionCharacters {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.instructionTooLong),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        if ReviseSensitiveTextScanner.containsSensitiveContent(prepared.currentText) ||
           ReviseSensitiveTextScanner.containsSensitiveContent(trimmedInstruction) {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.sensitive),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }

        // Resolve LLM runtime
        let resolvedRuntime = await resolveLLMRuntime()
        guard sessionGeneration == myGeneration, state != .idle else {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            return
        }
        guard let runtime = resolvedRuntime else {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            emitRecognitionEvent(
                .reviseFailed(.llmUnavailable),
                ownerGeneration: myGeneration
            )
            cleanupSessionAfterRevise(myGeneration: myGeneration)
            return
        }
        await ReviseCoordinator.shared.setProcessing(transactionID: prepared.transactionID)
        guard sessionGeneration == myGeneration, state != .idle else {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            return
        }
        emitRecognitionEvent(.reviseProcessing, ownerGeneration: myGeneration)

        let request = ReviseRequest(
            targetText: prepared.currentText,
            instruction: trimmedInstruction,
            controlKind: prepared.controlKind,
            sourceLanguage: ReviseLanguageProfile.detect(in: prepared.currentText),
            sourceModeKind: prepared.sourceModeKind
        )
        let userPrompt = RevisePromptBuilder.buildUserPrompt(request: request)
        let systemPrompt = RevisePromptBuilder.systemPrompt

        let llmStart = Date()
        do {
            let rawModelResponse = try await runtime.client.process(
                text: userPrompt,
                prompt: systemPrompt,
                config: runtime.config,
                inputBoundary: .inline,
                invocationContext: LLMInvocationContext(featureSource: .voiceRevise)
            )
            let llmDuration = max(0, Date().timeIntervalSince(llmStart))
            guard sessionGeneration == myGeneration else {
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                return
            }

            let validation = ReviseOutputValidator.validate(
                request: request,
                rawModelResponse: rawModelResponse,
                candidateTransform: { TextOutputFormatter.format($0) }
            )
            let diagLog = "revise_diag: tx=\(prepared.transactionID.uuidString.prefix(8)) instLen=\(trimmedInstruction.count) targetLen=\(prepared.currentText.count) respLen=\(rawModelResponse.count) intent=\(validation.trace.intent?.rawValue ?? "none") scope=\(validation.trace.scopeKind?.rawValue ?? "none") decision=\(validation.trace.decision) rejection=\(validation.trace.rejection?.rawValue ?? "none") hunks=\(validation.trace.diffHunkCount ?? 0) asrSec=\(String(format: "%.2f", asrDuration ?? 0)) llmSec=\(String(format: "%.2f", llmDuration))"
            DebugFileLogger.log(diagLog)

            switch validation.decision {
            case .accept:
                guard let candidate = validation.candidateText else {
                    await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                    emitRecognitionEvent(
                        .reviseFailed(.validationRejected),
                        ownerGeneration: myGeneration
                    )
                    cleanupSessionAfterRevise(myGeneration: myGeneration)
                    return
                }

                let revisionID = UUID().uuidString
                let commitResult = await ReviseCoordinator.shared.commit(
                    transactionID: prepared.transactionID,
                    candidate: candidate,
                    revisionID: revisionID
                )
                guard sessionGeneration == myGeneration, state != .idle else { return }

                switch commitResult {
                case .success(let success):
                    let traceJSON = (try? JSONEncoder().encode(validation.trace)).flatMap { String(data: $0, encoding: .utf8) }
                    let revRecord = RecognitionRevisionRecord(
                        id: revisionID,
                        sourceRecordID: prepared.sourceRecordID,
                        instructionText: trimmedInstruction,
                        beforeText: prepared.currentText,
                        afterText: candidate,
                        intent: validation.trace.intent ?? .rewrite,
                        scopeKind: validation.trace.scopeKind ?? .whole,
                        status: "applied",
                        asrProvider: activeProvider.displayName,
                        asrModel: currentASRModelLabel(for: activeProvider),
                        llmProvider: runtime.providerID,
                        llmModel: runtime.config.model,
                        asrDurationSeconds: asrDuration,
                        llmDurationSeconds: llmDuration,
                        validationTraceJSON: traceJSON
                    )
                    await historyStore.insertRevision(revRecord)
                    guard sessionGeneration == myGeneration, state != .idle else { return }

                    if let resumePlan = prepared.learningResumePlan, resumePlan.shouldResume,
                       let newContext = success.trackingContext {
                        let settings = await IntelliSenseSettingsStore.shared.load()
                        guard sessionGeneration == myGeneration, state != .idle else { return }
                        if let options = resumePlan.options(
                            settings: settings, targetBundleIdentifier: newContext.bundleIdentifier
                        ) {
                            await MainActor.run {
                                PostInjectionLearningCoordinator.shared.begin(newContext, options: options)
                            }
                        }
                        guard sessionGeneration == myGeneration, state != .idle else { return }
                    }

                    let undoTicketID = await ReviseCoordinator.shared.getLatestUndoTicketID()
                    guard sessionGeneration == myGeneration, state != .idle else { return }
                    emitRecognitionEvent(
                        .reviseCompleted(
                            text: candidate,
                            message: L("已改好", "Revised"),
                            undoTicketID: undoTicketID
                        ),
                        ownerGeneration: myGeneration
                    )

                case .failure(let err):
                    DebugFileLogger.log("revise_diag: commit failure=\(err)")
                    emitRecognitionEvent(
                        .reviseFailed(err),
                        ownerGeneration: myGeneration
                    )
                }

            case .reject(let rejection):
                await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                let failure: ReviseFailure
                switch rejection {
                case .instructionTooLong: failure = .instructionTooLong
                case .targetTooLong: failure = .targetTooLong
                case .sensitiveContentLeak: failure = .sensitive
                case .malformedJSON, .schemaVersionMismatch, .codeFence, .toolCall: failure = .malformedModelResponse
                case .modelAmbiguous, .scopeMultipleMatchesWithoutOrdinal: failure = .instructionAmbiguous
                case .implicitReplacementAmbiguous: failure = .implicitReplacementAmbiguous
                case .protectedFactConflict, .protectedTokenRemovedWithoutAuthorization, .protectedTokenAddedWithoutAuthorization: failure = .protectedFactConflict
                case .unsupportedIntent: failure = .unsupportedInstruction
                case .responseTooLarge: failure = .responseTooLarge
                case .diffBudgetExceeded: failure = .diffBudgetExceeded
                default: failure = .validationRejected
                }
                emitRecognitionEvent(
                    .reviseFailed(failure),
                    ownerGeneration: myGeneration
                )
            }
        } catch {
            await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
            DebugFileLogger.log("revise_diag: runtime LLM exception occurred")
            emitRecognitionEvent(
                .reviseFailed(.providerFailure),
                ownerGeneration: myGeneration
            )
        }

        cleanupSessionAfterRevise(myGeneration: myGeneration)
    }

    private func cleanupSessionAfterRevise(myGeneration: Int) {
        guard sessionGeneration == myGeneration, state != .idle else { return }
        state = .idle
        hasEmittedReadyForCurrentSession = false
        currentTranscript = .empty
        recordingPurpose = .input(.direct)
        warmUpASRConnection()
        resetSessionLLMState()
        restoreVolumeUnlessBufferedCapture()
    }

}


extension RecognitionSession {
    private var hasBufferedWork: Bool {
        let snapshot = bufferedRecordings.snapshot()
        return snapshot.activeID != nil || !snapshot.pendingIDs.isEmpty || drainingBufferedRecordings
    }

    /// Starts independent capture while the existing recognizer and polisher retain their state.
    ///
    /// Args:
    ///   mode: Frozen text-processing mode for the new segment.
    ///   initialAudioChunks: Pre-trigger audio owned by this new segment.
    ///   externalAudioInput: Reuses the Focus microphone instead of opening another device stream.
    ///   stopPolicy: Frozen acoustic policy shared with normal recording.
    ///   autoStopThresholdOverride: Trigger threshold frozen for the end gate.
    ///   onClaimed: Synchronous ownership notification before accepting subsequent frames.
    /// Returns:
    ///   True when microphone capture has started; false when another capture or action owns it.
    func startBufferedRecording(
        mode: ProcessingMode, initialAudioChunks: [Data] = [], externalAudioInput: Bool = false,
        focusWindowEndpoint: Bool = false, stopPolicy: RecordingStopPolicy? = nil, autoStopThresholdOverride: Float? = nil,
        onClaimed: (@Sendable (Int) -> Void)? = nil
    ) async -> Bool {
        guard !Task.isCancelled, Self.supportsBufferedRecording(mode), !isManualInput,
              case .input = recordingPurpose,
              Self.supportsBufferedRecording(currentMode),
              state == .idle || state == .finishing || state == .postProcessing
                || state == .injecting
                || (replayingRecording != nil && (state == .starting || state == .recording)) else { return false }
        let target: ConcurrentRecordingTarget?
        #if DEBUG
        target = bypassBufferedHardwareForTesting ? nil : ConcurrentRecordingTarget.capture()
        #else
        target = ConcurrentRecordingTarget.capture()
        #endif
        let audioDeviceUID = AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
        guard case .success(let id) = bufferedRecordings.start(
            mode: mode, target: target, audioDeviceUID: audioDeviceUID
        ) else { return false }
        // An older result must no longer follow focus into the new segment's destination.
        requiresCapturedDeliveryTarget = true
        visiblePresentationID = id
        bufferedWindowOwner = externalAudioInput && focusWindowEndpoint && stopPolicy?.enabled == true ? id : nil
        if let stopPolicy, stopPolicy.enabled, bufferedWindowOwner == nil {
            bufferedEndGate = BufferedRecordingEndGate(
                policy: stopPolicy,
                configuration: Self.recordingEndGateConfiguration(triggerThreshold: autoStopThresholdOverride),
                hadSpeech: externalAudioInput && !initialAudioChunks.isEmpty
            )
        } else {
            bufferedEndGate = nil
        }
        for chunk in initialAudioChunks {
            guard case .accepted = bufferedRecordings.append(chunk, to: id, speechDetected: true) else {
                bufferedRecordings.cancel(id: id)
                bufferedEndGate = nil
                return false
            }
        }
        let recognizer = makeBufferedRecognizer(id: id, asrTarget: target)
        if let recognizer {
            bufferedRecognizers[id] = recognizer
            for chunk in initialAudioChunks { recognizer.append(chunk) }
        }
        if externalAudioInput {
            onClaimed?(id)
            publishBufferedCaptureReady(id: id)
            return true
        }
        #if DEBUG
        if bypassBufferedHardwareForTesting {
            onClaimed?(id)
            onPresentationEvent?(.ready, id)
            return true
        }
        #endif
        let engine = AudioCaptureEngine()
        engine.retainsRecordedAudio = false
        switch AudioInputDevicePreferenceStore.cachedCaptureResolution() {
        case .explicitDevice(let uid): engine.selectedDeviceUID = uid
        case .systemDefault: engine.selectedDeviceUID = nil
        case .unavailable:
            bufferedRecordings.cancel(id: id)
            bufferedRecognizers.removeValue(forKey: id)?.cancel()
            return false
        }
        let queue = bufferedRecordings
        let levelHandler = onAudioLevel
        let threshold = Self.speechLevelThreshold
        let speechGraceEnd = ContinuousClock.now + .milliseconds(SoundFeedback.startSoundDurationMs())
        engine.onAudioLevel = { level in
            if ContinuousClock.now >= speechGraceEnd, level > threshold { queue.markSpeech(for: id) }
            levelHandler?(level)
        }
        engine.onAudioChunk = { [weak self] data in
            switch queue.append(data, to: id) {
            case .accepted: recognizer?.append(data)
            case .stopRequired:
                recognizer?.requireReplay()
                Task { await self?.autoStopBufferedCapture(id: id) }
            default: break
            }
        }
        engine.onAudioFrame = { [weak self] data in
            Task { await self?.evaluateBufferedEnd(data, id: id) }
        }
        engine.onCaptureFailure = { [weak self] error in
            Task { await self?.bufferedCaptureInputDidFail(error, id: id) }
        }
        bufferedAudioEngine = engine
        do {
            try engine.start()
            guard !Task.isCancelled else {
                _ = cancelVisibleBufferedRecording()
                return false
            }
        } catch {
            engine.stop()
            bufferedAudioEngine = nil
            bufferedRecordings.cancel(id: id)
            bufferedRecognizers.removeValue(forKey: id)?.cancel()
            DebugFileLogger.log("buffered recording start failed: \(error)")
            return false
        }
        onClaimed?(id)
        publishBufferedCaptureReady(id: id)
        return true
    }

    /// Creates a private streaming connection without changing the older worker's recognizer.
    ///
    /// Args:
    ///   id: Capture identity used to reject late captions after cancellation or replacement.
    ///   asrTarget: Input owned by the new capture for contextual recognition hints.
    /// Returns:
    ///   An independent recognizer, or nil for modes that require serial resource ownership.
    private func makeBufferedRecognizer(
        id: Int, asrTarget: ConcurrentRecordingTarget?
    ) -> BufferedSpeechRecognition? {
        let setup: BufferedASRSetup
        let client: any SpeechRecognizer
        #if DEBUG
        if let factory = bufferedRecognizerForTesting {
            let (scriptedClient, config) = factory()
            guard let loaded = BufferedASRSetup(
                provider: type(of: config).provider, config: config, options: .init()
            ) else { return nil }
            setup = loaded
            client = ManagedSpeechRecognizer(
                client: scriptedClient, policy: loaded.capabilities.sessionPolicy,
                resources: recognitionResources
            )
        } else if bypassBufferedHardwareForTesting {
            return nil
        } else {
            guard let loaded = loadBufferedASRSetup(),
                  let created = ASRProviderRegistry.createSessionClient(
                    for: loaded.provider, config: loaded.config, resources: recognitionResources
                  ) else { return nil }
            setup = loaded
            client = created
        }
        #else
        guard let loaded = loadBufferedASRSetup(),
              let created = ASRProviderRegistry.createSessionClient(
                for: loaded.provider, config: loaded.config, resources: recognitionResources
              ) else { return nil }
        setup = loaded
        client = created
        #endif
        let queue = bufferedRecordings
        let loadRequestOptions: BufferedSpeechRecognition.RequestOptionsLoader?
        if let asrTarget, ProperNounPromptReferences.needsASRContext(for: setup.provider) {
            let provider = setup.provider
            loadRequestOptions = { @Sendable options in await asrTarget.asrOptions(from: options, provider: provider) }
        } else {
            loadRequestOptions = nil
        }
        return BufferedSpeechRecognition(
            setup: setup, client: client, loadRequestOptions: loadRequestOptions,
            configuration: .liveCapture(
                policy: setup.capabilities.sessionPolicy, maximumBytes: queue.configuration.maximumSegmentBytes
            )
        ) { [weak self] transcript in
            if !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                queue.markSpeech(for: id)
            }
            Task { await self?.receiveBufferedTranscript(transcript, id: id) }
        }
    }

    /// Freezes any implemented realtime adapter's settings for an independent recording session.
    private func loadBufferedASRSetup() -> BufferedASRSetup? {
        do {
            let provider = try KeychainService.validatedSelectedASRProvider()
            guard ASRProviderRegistry.entry(for: provider)?.isAvailable == true,
                  let config = try KeychainService.loadASRConfigForUse(for: provider) else { return nil }
            return BufferedASRSetup(
                provider: provider, config: config,
                options: ASRRequestOptions(enablePunc: true, hotwords: HotwordStorage.loadEffective(),
                    boostingTableID: ASRBiasSettingsStorage.load().boostingTableID,
                    bypassProxy: ProxyBypassMode.current.bypassASR)
            )
        } catch {
            DebugFileLogger.log("buffered ASR settings unavailable; retained audio will use the ordered recovery path")
            return nil
        }
    }

    /// Updates only the current live capture's captions; finalization never drives recording UI.
    ///
    /// Args:
    ///   transcript: Latest words from this segment's independent recognizer.
    ///   id: Capture that owns these words.
    private func receiveBufferedTranscript(_ transcript: RecognitionTranscript, id: Int) {
        guard bufferedRecognizers[id] != nil,
              bufferedRecordings.snapshot().activeID == id, visiblePresentationID == id else { return }
        if !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bufferedEndGate?.markSpeech()
        }
        onPresentationEvent?(.transcript(transcript), id)
    }

    /// Publishes new capture ownership and bounds its lifetime for either audio source.
    ///
    /// Args:
    ///   id: New capture identity; the existing worker keeps its own identity.
    private func publishBufferedCaptureReady(id: Int) {
        onPresentationEvent?(.ready, id)
        let limit = bufferedRecordings.configuration.maximumDuration
        bufferedDurationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            await self?.autoStopBufferedCapture(id: id)
        }
        DebugFileLogger.log("buffered recording started owner=\(id)")
    }

    /// Evaluates only the active segment's frozen silence detector.
    ///
    /// Args:
    ///   data: Live PCM frames, never replayed historical audio.
    ///   id: Capture that owns these frames.
    private func evaluateBufferedEnd(_ data: Data, id: Int) {
        guard bufferedRecordings.snapshot().activeID == id else { return }
        let ended = bufferedEndGate?.consume(data) == true
        if bufferedEndGate?.hasDetectedSpeech == true { bufferedRecordings.markSpeech(for: id) }
        if ended {
            DebugFileLogger.log("buffered recording auto-stop: lowRMS owner=\(id) \(bufferedEndGate?.silenceDescription ?? "")")
            autoStopBufferedCapture(id: id)
        }
    }

    /// Stops only the buffer whose timer or byte limit fired.
    ///
    /// Args:
    ///   id: Capture owner at the time the callback was installed.
    private func autoStopBufferedCapture(id: Int) {
        guard bufferedRecordings.snapshot().activeID == id else { return }
        onPresentationEvent?(.completed, id)
        finishBufferedCapture(id: id)
    }

    /// Seals audio, including the final short chunk, and queues it behind earlier output.
    ///
    /// Args:
    ///   id: Active capture identity, never the background worker's generation.
    private func finishBufferedCapture(id: Int) {
        guard bufferedRecordings.snapshot().activeID == id else { return }
        bufferedDurationTask?.cancel()
        bufferedDurationTask = nil
        bufferedAudioEngine?.stop()
        bufferedAudioEngine = nil
        bufferedEndGate = nil
        let recording = bufferedRecordings.finish(id: id)
        bufferedRecognizers[id]?.seal()
        onCaptureReleased?(id)
        SystemVolumeManager.restore()
        #if DEBUG
        if !bypassBufferedHardwareForTesting { SoundFeedback.playStop() }
        #else
        SoundFeedback.playStop()
        #endif
        if recording?.speechDetected != true || recording?.byteCount == 0 {
            bufferedRecordings.cancel(id: id)
            bufferedRecognizers.removeValue(forKey: id)?.cancel()
            onPresentationEvent?(.processingResult(text: ""), id)
            onPresentationEvent?(.completed, id)
        }
        Task { [weak self] in await self?.drainBufferedRecordings() }
    }

    /// Cancels only the failed live segment while preserving older queued or polishing work.
    ///
    /// Args:
    ///   error: Failure from the microphone graph or external stream for this segment.
    ///   id: Capture identity frozen when the source callback was installed.
    private func bufferedCaptureInputDidFail(_ error: AudioCaptureError, id: Int) {
        _ = cancelLiveBufferedCapture(id: id, error: error)
    }

    /// Releases exactly one live capture without removing previously sealed segments.
    ///
    /// Args:
    ///   id: Active capture owner; an older callback cannot release a newer owner.
    ///   error: Optional hardware failure presented only to this capture's UI.
    /// Returns:
    ///   True after the identified live capture was released.
    @discardableResult
    private func cancelLiveBufferedCapture(id: Int, error: AudioCaptureError? = nil) -> Bool {
        guard bufferedRecordings.snapshot().activeID == id else { return false }
        bufferedDurationTask?.cancel()
        bufferedDurationTask = nil
        bufferedAudioEngine?.stop()
        bufferedAudioEngine = nil
        bufferedEndGate = nil
        bufferedRecordings.cancel(id: id)
        bufferedRecognizers.removeValue(forKey: id)?.cancel()
        SystemVolumeManager.restore()
        onCaptureReleased?(id)
        if let error { onPresentationEvent?(.error(error), id) }
        else { onPresentationEvent?(.processingResult(text: ""), id) }
        onPresentationEvent?(.completed, id)
        return true
    }

    /// Cancels the visible buffered segment without cancelling any older polishing work.
    ///
    /// Returns:
    ///   True when a buffered segment was cancelled.
    private func cancelVisibleBufferedRecording() -> Bool {
        let snapshot = bufferedRecordings.snapshot()
        guard snapshot.activeID == visiblePresentationID || snapshot.pendingIDs.contains(visiblePresentationID)
                || bufferedAwaitingRecognitionID == visiblePresentationID else {
            return false
        }
        if snapshot.activeID == visiblePresentationID {
            bufferedDurationTask?.cancel()
            bufferedDurationTask = nil
            bufferedAudioEngine?.stop()
            bufferedAudioEngine = nil
            bufferedEndGate = nil
            SystemVolumeManager.restore()
        }
        let removed = bufferedRecordings.cancel(id: visiblePresentationID)
        let cancelled = removed || bufferedAwaitingRecognitionID == visiblePresentationID
        if cancelled {
            bufferedRecognizers.removeValue(forKey: visiblePresentationID)?.cancel()
            onPresentationEvent?(.processingResult(text: ""), visiblePresentationID)
            onPresentationEvent?(.completed, visiblePresentationID)
        }
        return cancelled
    }

    /// Consumes independently recognized segments in capture order through the existing output pipeline.
    ///
    /// Shared local models and failed streams retain the full-audio replay path. Successful
    /// live recognition is reused exactly once; a later segment cannot overtake earlier output.
    private func drainBufferedRecordings() async {
        guard state == .idle, !drainingBufferedRecordings else { return }
        drainingBufferedRecordings = true
        defer { drainingBufferedRecordings = false }
        while state == .idle, let recording = bufferedRecordings.dequeue() {
            replayingRecording = recording
            defer { replayingRecording = nil; bufferedAwaitingRecognitionID = nil }
            let recognizer = bufferedRecognizers[recording.id]
            var recognitionSetup: BufferedASRSetup?
            var recognized: BufferedASRResult?
            if let recognizer {
                bufferedAwaitingRecognitionID = recording.id
                let outcome = await recognizer.result()
                // Reuse and full-audio recovery share the same cleanup contract for all adapters.
                while !recognizer.hasReleasedResources,
                      bufferedRecognizers[recording.id] === recognizer {
                    do { try await Task.sleep(for: BufferedSpeechRecognition.Configuration.resourceReleasePollInterval) }
                    catch { return }
                }
                let resolvedSetup = await recognizer.resolvedSetup()
                bufferedAwaitingRecognitionID = nil
                // A cancellation during either wait relinquishes this segment's queued audio and hints.
                guard !Task.isCancelled else { return }
                guard bufferedRecognizers[recording.id] === recognizer else { continue }
                bufferedRecognizers.removeValue(forKey: recording.id)
                guard let resolvedSetup else { continue }
                recognitionSetup = resolvedSetup
                switch outcome {
                case .recognized(let result): recognized = result
                case .replayRequired: DebugFileLogger.log("buffered ASR requires full replay owner=\(recording.id)")
                case .cancelled: continue
                }
            }
            #if DEBUG
            if let bufferedProcessorForTesting {
                bufferedResultObserverForTesting?(recording.id, recognized)
                workerPresentationID = recording.id
                state = .postProcessing
                await bufferedProcessorForTesting(recording)
                state = .idle
                continue
            }
            #endif
            await startRecording(
                purpose: .input(recording.mode),
                recognitionSetup: recognitionSetup,
                preparedRecognition: recognized,
                initialAudioChunks: recognized == nil ? recording.chunks : [],
                externalAudioInput: recognized == nil
            )
            if recognized != nil, state == .finishing {
                let text = currentTranscript.displayText
                await finishTextOutput(
                    text, generation: sessionGeneration, stopStartedAt: .now,
                    needsLLM: Self.shouldRunInputModeLLM(recordingPurpose: recordingPurpose, mode: currentMode)
                )
            } else if state == .recording {
                await stopRecording(expectedGeneration: sessionGeneration)
            }
            #if DEBUG
            if isolatesTextOutputForTesting, capturedTextOutputForTesting != nil { state = .idle }
            #endif
            // Errors use the existing failure/history path. A later segment remains independent.
        }
    }

    /// Retains partial recognition after a truncated replay without presenting it as complete input.
    ///
    /// Args:
    ///   generation: Worker that failed both the complete upload and its full-audio retry.
    private func finishIncompleteReplay(generation: Int) async {
        guard ownsSession(generation) else { return }
        let text = currentTranscript.displayText
        if !text.isEmpty {
            await historyStore.insert(HistoryRecord(
                id: UUID().uuidString, createdAt: Date(),
                durationSeconds: replayingRecording?.duration
                    ?? recordingStartTime.map { (recordingEndTime ?? Date()).timeIntervalSince($0) } ?? 0,
                rawText: text, processingMode: currentMode.name,
                processedText: nil, finalText: text, status: "stream_partial_saved",
                characterCount: text.count, asrProvider: activeProvider.displayName,
                asrModel: sessionASRModelLabel
            ))
        }
        guard ownsSession(generation) else { return }
        emitRecognitionEvent(.error(NSError(
            domain: "mytype.recording", code: 1,
            userInfo: [NSLocalizedDescriptionKey: L(
                "这段录音未能完整识别，已有文字已存历史",
                "This recording could not be fully recognized. Available text was saved to History."
            )]
        )), ownerGeneration: generation)
        emitRecognitionEvent(.completed, ownerGeneration: generation)
        await forceReset()
    }

    /// Keeps an older worker from restoring the volume lowered by a newer live capture.
    private func restoreVolumeUnlessBufferedCapture() {
        guard bufferedRecordings.snapshot().activeID == nil else { return }
        SystemVolumeManager.restore()
    }
}
