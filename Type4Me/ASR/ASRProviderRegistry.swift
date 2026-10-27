import Foundation

enum ASRAudioInputKind: Sendable, Equatable {
    case pcmData
    case pcmBuffer
}

struct ASRProviderCapabilities: Sendable, Equatable {
    let isAvailable: Bool
    /// Internal session behavior: false for batch/REST providers that only produce final results in endAudio().
    let isStreaming: Bool
    /// User-facing capability: true if recognition starts while speaking (streaming preview);
    /// false if the complete audio is submitted only after releasing the hotkey ("非实时").
    let supportsRealtimeRecognition: Bool
    let audioInput: ASRAudioInputKind
    let sessionPolicy: ASRSessionPolicy

    /// Separates sentence finality from complete-session success on realtime adapters.
    ///
    /// Args:
    ///   transcript: Latest adapter result, including any explicit session terminal receipt.
    /// Returns:
    ///   Whether this result can end recognition and be reused without replaying audio.
    func acceptsCompletedTranscript(_ transcript: RecognitionTranscript) -> Bool {
        transcript.isFinal && transcript.partialText.isEmpty
            && (!supportsRealtimeRecognition || transcript.isSessionFinal)
    }

    static func streaming(
        audioInput: ASRAudioInputKind = .pcmData,
        supportsRealtimeRecognition: Bool = true,
        sessionPolicy: ASRSessionPolicy = .init()
    ) -> ASRProviderCapabilities {
        ASRProviderCapabilities(
            isAvailable: true,
            isStreaming: true,
            supportsRealtimeRecognition: supportsRealtimeRecognition,
            audioInput: audioInput,
            sessionPolicy: sessionPolicy
        )
    }

    static func batch(
        audioInput: ASRAudioInputKind = .pcmData,
        supportsRealtimeRecognition: Bool = false,
        sessionPolicy: ASRSessionPolicy = .init(finalizationTimeout: .seconds(180))
    ) -> ASRProviderCapabilities {
        ASRProviderCapabilities(
            isAvailable: true,
            isStreaming: false,
            supportsRealtimeRecognition: supportsRealtimeRecognition,
            audioInput: audioInput,
            sessionPolicy: sessionPolicy
        )
    }

    static let unavailable = ASRProviderCapabilities(
        isAvailable: false,
        isStreaming: true,
        supportsRealtimeRecognition: false,
        audioInput: .pcmData,
        sessionPolicy: .init()
    )
}

enum ASRProviderRegistry {

    typealias Validator = @Sendable (any ASRProviderConfig, ASRRequestOptions) async throws -> Void

    /// Alternative client used when a provider's recognition mode is `.batch`.
    struct BatchVariant: Sendable {
        let createClient: @Sendable () -> any SpeechRecognizer
        let capabilities: ASRProviderCapabilities
        let validateCredentials: Validator?
        let maxAudioDuration: TimeInterval?

        init(
            createClient: @escaping @Sendable () -> any SpeechRecognizer,
            capabilities: ASRProviderCapabilities = .batch(),
            validateCredentials: Validator? = nil,
            maxAudioDuration: TimeInterval? = nil
        ) {
            self.createClient = createClient
            self.capabilities = capabilities
            self.validateCredentials = validateCredentials
            self.maxAudioDuration = maxAudioDuration
        }

        /// Variant backed by the shared buffered client; credentials are tested with one second of silence.
        static func buffered(_ transcriber: any BatchASRTranscriber) -> BatchVariant {
            BatchVariant(
                createClient: { BufferedBatchASRClient(transcriber: transcriber) },
                validateCredentials: { config, options in
                    try await BatchASRHTTP.validate(with: transcriber, config: config, options: options)
                },
                maxAudioDuration: transcriber.maxDuration
            )
        }
    }

    struct ProviderEntry: Sendable {
        let configType: any ASRProviderConfig.Type
        let createClient: (@Sendable () -> any SpeechRecognizer)?
        let capabilities: ASRProviderCapabilities
        let validateCredentials: Validator?
        /// Present when the provider lets users choose between streaming and batch recognition.
        let batch: BatchVariant?

        var isAvailable: Bool { createClient != nil }
        var supportsRecognitionModeSelection: Bool { batch != nil }

        init(
            configType: any ASRProviderConfig.Type,
            createClient: (@Sendable () -> any SpeechRecognizer)?,
            capabilities: ASRProviderCapabilities = .unavailable,
            validateCredentials: Validator? = nil,
            batch: BatchVariant? = nil
        ) {
            self.configType = configType
            self.createClient = createClient
            self.capabilities = capabilities
            self.validateCredentials = validateCredentials
            self.batch = batch
        }

        func createClient(mode: ASRRecognitionMode) -> (any SpeechRecognizer)? {
            if mode == .batch, let batch { return batch.createClient() }
            return createClient?()
        }

        func capabilities(mode: ASRRecognitionMode) -> ASRProviderCapabilities {
            if mode == .batch, let batch { return batch.capabilities }
            return capabilities
        }

        func validator(mode: ASRRecognitionMode) -> Validator? {
            if mode == .batch, let batch { return batch.validateCredentials }
            return validateCredentials
        }
    }

    static let all: [ASRProvider: ProviderEntry] = {
        var dict: [ASRProvider: ProviderEntry] = [
            .apple: ProviderEntry(
                configType: AppleASRConfig.self,
                createClient: { AppleASRClient() },
                capabilities: .streaming(audioInput: .pcmBuffer, sessionPolicy: AppleASRConfig.sessionPolicy)
            ),
            .volcano: ProviderEntry(
                configType: VolcanoASRConfig.self,
                createClient: { VolcASRClient() },
                capabilities: .streaming(),
                validateCredentials: { config, options in
                    try await VolcASRClient.validateCredentials(config: config, options: options)
                }
            ),
            .stepfun: ProviderEntry(
                configType: StepFunASRConfig.self,
                createClient: { StepFunASRClient() },
                capabilities: .streaming(),
                batch: BatchVariant(createClient: { StepFunBatchASRClient() })
            ),
            .mimo: ProviderEntry(
                configType: MiMoASRConfig.self,
                createClient: { MiMoASRClient() },
                capabilities: .batch(),
                validateCredentials: { config, options in
                    guard let mimoConfig = config as? MiMoASRConfig else {
                        throw MiMoASRError.invalidConfig
                    }
                    try await MiMoASRProtocol.validateCredentials(config: mimoConfig, options: options)
                }
            ),
            .deepgram: ProviderEntry(
                configType: DeepgramASRConfig.self,
                createClient: { DeepgramASRClient() },
                capabilities: .streaming()
            ),
            .cartesia: ProviderEntry(
                configType: CartesiaASRConfig.self,
                createClient: { CartesiaASRClient() },
                capabilities: .streaming()
            ),
            .assemblyai: ProviderEntry(
                configType: AssemblyAIASRConfig.self,
                createClient: { AssemblyAIASRClient() },
                capabilities: .streaming()
            ),
            .elevenlabs: ProviderEntry(
                configType: ElevenLabsASRConfig.self,
                createClient: { ElevenLabsASRClient() },
                capabilities: .streaming(),
                batch: .buffered(ElevenLabsBatchTranscriber())
            ),
            .gemini: ProviderEntry(
                configType: GeminiASRConfig.self,
                createClient: { GeminiASRClient() },
                capabilities: .streaming(),
                batch: .buffered(GeminiBatchTranscriber())
            ),
            .grok: ProviderEntry(
                configType: GrokASRConfig.self,
                createClient: { GrokASRClient() },
                capabilities: .streaming(),
                batch: .buffered(GrokBatchTranscriber())
            ),
            .soniox: ProviderEntry(
                configType: SonioxASRConfig.self,
                createClient: { SonioxASRClient() },
                capabilities: .streaming()
            ),
            .metaMuse: ProviderEntry(
                configType: MetaMuseASRConfig.self,
                createClient: { MetaMuseASRClient() },
                capabilities: .streaming()
            ),
            .bailian: ProviderEntry(
                configType: BailianASRConfig.self,
                createClient: { BailianASRClient() },
                capabilities: .streaming(),
                batch: .buffered(BailianBatchTranscriber())
            ),
            .baidu: ProviderEntry(
                configType: BaiduASRConfig.self,
                createClient: { BaiduASRClient() },
                capabilities: .streaming()
            ),
            .azure: ProviderEntry(
                configType: AzureASRConfig.self,
                createClient: { AzureMAIASRClient() },
                capabilities: .streaming(),
                validateCredentials: { config, options in
                    try await AzureMAIASRClient.validateCredentials(config: config, options: options)
                },
                batch: .buffered(AzureMAIBatchTranscriber())
            ),
            .openai: ProviderEntry(
                configType: OpenAIASRConfig.self,
                createClient: { OpenAIASRClient() },
                capabilities: .batch()
            ),
            .google:  ProviderEntry(configType: GoogleASRConfig.self,  createClient: nil),
            .aws:     ProviderEntry(configType: AWSASRConfig.self,     createClient: nil),
            .aliyun:  ProviderEntry(configType: AliyunASRConfig.self,  createClient: nil),
            .tencent: ProviderEntry(configType: TencentASRConfig.self, createClient: nil),
            .iflytek: ProviderEntry(configType: IflytekASRConfig.self, createClient: nil),
            .custom:  ProviderEntry(configType: CustomASRConfig.self,  createClient: nil),
        ]
        #if arch(arm64)
        dict[.doubaoOffline] = ProviderEntry(
            configType: DoubaoOfflineASRConfig.self,
            createClient: { DoubaoOfflineASRClient() },
            capabilities: .streaming(sessionPolicy: DoubaoOfflineASRConfig.sessionPolicy)
        )
        #else
        dict[.doubaoOffline] = ProviderEntry(
            configType: DoubaoOfflineASRConfig.self,
            createClient: nil
        )
        #endif
        #if HAS_SHERPA_ONNX
        dict[.sherpa] = ProviderEntry(
            configType: SherpaASRConfig.self,
            createClient: { SenseVoiceASRClient() },
            capabilities: .batch(
                supportsRealtimeRecognition: true, sessionPolicy: SherpaASRConfig.sessionPolicy
            )
        )
        #else
        dict[.sherpa] = ProviderEntry(
            configType: SherpaASRConfig.self,
            createClient: nil
        )
        #endif
        #if HAS_CLOUD_SUBSCRIPTION
        dict[.cloud] = ProviderEntry(
            configType: CloudASRConfig.self,
            createClient: { CloudASRClient() },
            capabilities: .streaming()
        )
        #endif
        return dict
    }()

    static func entry(for provider: ASRProvider) -> ProviderEntry? {
        all[provider]
    }

    static func configType(for provider: ASRProvider) -> (any ASRProviderConfig.Type)? {
        all[provider]?.configType
    }

    static func supportsRecognitionModeSelection(for provider: ASRProvider) -> Bool {
        all[provider]?.supportsRecognitionModeSelection ?? false
    }

    /// The saved recognition mode. Providers without a choice report `.streaming`.
    static func recognitionMode(for provider: ASRProvider) -> ASRRecognitionMode {
        guard supportsRecognitionModeSelection(for: provider) else { return .default }
        return ASRRecognitionMode(
            credentialValue: KeychainService.loadASRPlaintextValue(
                for: provider,
                key: ASRRecognitionMode.credentialKey
            )
        )
    }

    static func recognitionMode(of config: any ASRProviderConfig) -> ASRRecognitionMode {
        (config as? any ASRRecognitionModeConfigurable)?.recognitionMode ?? .default
    }

    /// Client for the saved recognition mode.
    static func createClient(for provider: ASRProvider) -> (any SpeechRecognizer)? {
        all[provider]?.createClient(mode: recognitionMode(for: provider))
    }

    /// Client matching the recognition mode carried by `config`.
    static func createClient(for provider: ASRProvider, config: any ASRProviderConfig) -> (any SpeechRecognizer)? {
        all[provider]?.createClient(mode: recognitionMode(of: config))
    }

    /// Creates a recording session using the same ownership rules for live input and replay.
    ///
    /// Args:
    ///   provider: Adapter whose factory creates the underlying connection.
    ///   config: Frozen settings and recognition mode for this recording.
    /// Returns:
    ///   A managed recognizer, or nil if the adapter has no implementation.
    static func createSessionClient(
        for provider: ASRProvider, config: any ASRProviderConfig,
        resources: ASRSessionResources = .shared
    ) -> (any SpeechRecognizer)? {
        guard let client = createClient(for: provider, config: config) else { return nil }
        return ManagedSpeechRecognizer(
            client: client, policy: capabilities(for: provider, config: config).sessionPolicy,
            resources: resources
        )
    }

    /// Capabilities for the saved recognition mode.
    static func capabilities(for provider: ASRProvider) -> ASRProviderCapabilities {
        capabilities(for: provider, mode: recognitionMode(for: provider))
    }

    static func capabilities(for provider: ASRProvider, mode: ASRRecognitionMode) -> ASRProviderCapabilities {
        all[provider]?.capabilities(mode: mode) ?? .unavailable
    }

    static func capabilities(for provider: ASRProvider, config: (any ASRProviderConfig)?) -> ASRProviderCapabilities {
        guard let config else { return capabilities(for: provider) }
        let base = capabilities(for: provider, mode: recognitionMode(of: config))
        return ASRProviderCapabilities(
            isAvailable: base.isAvailable, isStreaming: base.isStreaming,
            supportsRealtimeRecognition: base.supportsRealtimeRecognition && config.realtimeRecognitionEnabled,
            audioInput: base.audioInput, sessionPolicy: base.sessionPolicy
        )
    }

    /// Resolves a recording limit from the captured configuration, leaving time to stop capture.
    ///
    /// Args:
    ///   provider: Provider used by the active recording.
    ///   config: Configuration captured before starting the recording.
    ///
    /// Returns:
    ///   The auto-stop limit in seconds, preserving existing streaming limits.
    static func recordingDurationLimit(for provider: ASRProvider, config: (any ASRProviderConfig)?) -> TimeInterval {
        let appLimit = provider == .gemini ? RecordingLimits.geminiLive : RecordingLimits.standard
        guard let config, recognitionMode(of: config) == .batch,
              let requestLimit = all[provider]?.batch?.maxAudioDuration else { return appLimit }
        return min(appLimit, max(0, requestLimit - RecordingLimits.batchStopHeadroom))
    }

    /// Subtracts audio already captured while the batch pipeline was starting.
    ///
    /// Args:
    ///   provider: Active provider.
    ///   config: Captured configuration; saved settings must not change this timer.
    ///   elapsed: Seconds of audio already captured.
    ///
    /// Returns:
    ///   Delay until auto-stop, or zero when the limit has already elapsed.
    static func recordingStopDelay(
        for provider: ASRProvider, config: (any ASRProviderConfig)?, elapsed: TimeInterval
    ) -> TimeInterval {
        let limit = recordingDurationLimit(for: provider, config: config)
        guard let config, recognitionMode(of: config) == .batch,
              all[provider]?.batch?.maxAudioDuration != nil else { return limit }
        return max(0, limit - max(0, elapsed))
    }

    private enum RecordingLimits {
        static let standard: TimeInterval = 600
        // Gemini Live sessions end roughly ten minutes after connecting.
        static let geminiLive: TimeInterval = 570
        // Allows capture teardown and queued audio to drain before the request's hard cap.
        static let batchStopHeadroom: TimeInterval = 5
    }

    static func supports(_ mode: ProcessingMode, for provider: ASRProvider) -> Bool {
        if mode.id == ProcessingMode.directId {
            return capabilities(for: provider).isAvailable
        }
        return true
    }

    static func supportedModes(from modes: [ProcessingMode], for provider: ASRProvider) -> [ProcessingMode] {
        modes.filter { supports($0, for: provider) }
    }

    static func resolvedMode(for mode: ProcessingMode, provider: ASRProvider) -> ProcessingMode {
        supports(mode, for: provider) ? mode : .direct
    }

    static func validateCredentials(
        for provider: ASRProvider,
        config: any ASRProviderConfig,
        options: ASRRequestOptions
    ) async throws {
        if let validator = all[provider]?.validator(mode: recognitionMode(of: config)) {
            try await validator(config, options)
            return
        }
        guard let client = createClient(for: provider, config: config) else {
            throw MiMoASRError.invalidConfig
        }
        try await client.connect(config: config, options: options)
        await client.disconnect()
    }

    static func unsupportedReason(for mode: ProcessingMode, provider: ASRProvider) -> String? {
        guard !supports(mode, for: provider) else { return nil }
        return L(
            "当前引擎不可用于此模式。",
            "This engine is not available for this mode."
        )
    }
}
