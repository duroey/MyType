import SwiftUI

// MARK: - Local ASR Engine Selection

struct LocalASREngineSelection: Equatable {
    var senseVoiceEnabled: Bool
    var qwen3Enabled: Bool

    func settingSenseVoice(_ enabled: Bool, qwen3Available: Bool) -> Self {
        guard !enabled, !qwen3Enabled else {
            return Self(senseVoiceEnabled: enabled, qwen3Enabled: qwen3Enabled)
        }
        guard qwen3Available else { return self }
        return Self(senseVoiceEnabled: false, qwen3Enabled: true)
    }

    func settingQwen3(_ enabled: Bool) -> Self {
        Self(
            senseVoiceEnabled: enabled ? senseVoiceEnabled : true,
            qwen3Enabled: enabled
        )
    }
}

// MARK: - Model Category (Segmented Capsule)

enum ModelCategory: String, CaseIterable, Identifiable, Hashable {
    case asr
    case llm

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .asr:
            return L("语音识别", "Speech Recognition")
        case .llm:
            return L("文本处理", "Text Processing")
        }
    }

    var shortName: String {
        switch self {
        case .asr:
            return L("语音识别 (ASR)", "ASR")
        case .llm:
            return L("文本处理 (LLM)", "LLM")
        }
    }

    var icon: String {
        switch self {
        case .asr: return "mic.fill"
        case .llm: return "sparkles"
        }
    }
}

// MARK: - Model Provider Group

enum ModelProviderGroup: String, CaseIterable, Identifiable {
    case recommended
    case local
    case cloud

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recommended: return L("推荐", "Recommended")
        case .local:       return L("本地", "Local")
        case .cloud:       return L("云端服务", "Cloud Providers")
        }
    }
}

// MARK: - Model Settings State Helpers

/// Configuration presence is distinct from permission to retrieve a saved secret.
enum ModelCredentialStatus: Equatable, Sendable {
    case configured
    case missing
    case unknown

    var title: String {
        switch self {
        case .configured: return L("已配置凭据", "Configured")
        case .missing: return L("未配置", "Not configured")
        case .unknown: return L("待验证", "Not checked")
        }
    }
}

struct ModelCredentialSummary: Equatable, Sendable {
    let status: ModelCredentialStatus
    let hasStoredConfiguration: Bool

    /// Saved, unchecked credentials may be selected and verified when actually used.
    var canSelect: Bool {
        status == .configured || (status == .unknown && hasStoredConfiguration)
    }
}

enum ModelSettingsHelpers {

    // MARK: - ASR Groups & Checks

    static let recommendedASRProviders: [ASRProvider] = [.mytype, .volcano, .soniox]

    #if HAS_SHERPA_ONNX
    static let localASRProviders: [ASRProvider] = ModelManager.isQwen3ASRBundled ? [.apple, .doubaoOffline, .sherpa] : [.apple, .doubaoOffline]
    #else
    static let localASRProviders: [ASRProvider] = [.apple, .doubaoOffline]
    #endif

    static func availableASRProviders() -> [ASRProvider] {
        let localSet = Set(localASRProviders)
        return ASRProvider.allCases.filter { p in
            guard localSet.contains(p) || (ASRProviderRegistry.entry(for: p)?.isAvailable ?? false) else {
                return false
            }
            #if HAS_CLOUD_SUBSCRIPTION
            if p == .cloud { return false }
            #endif
            return true
        }
    }

    static func asrProviders(in group: ModelProviderGroup) -> [ASRProvider] {
        let all = availableASRProviders()
        let allSet = Set(all)
        switch group {
        case .recommended:
            return recommendedASRProviders.filter { allSet.contains($0) }
        case .local:
            return localASRProviders.filter { allSet.contains($0) }
        case .cloud:
            let recSet = Set(recommendedASRProviders)
            let locSet = Set(localASRProviders)
            return all
                .filter { !recSet.contains($0) && !locSet.contains($0) }
                .sorted { $0.displayName.localizedAlphabeticalCompare($1.displayName) == .orderedAscending }
        }
    }

    /// Read display-only ASR configuration presence without retrieving secrets.
    ///
    /// Args:
    ///   provider: Provider whose saved configuration should be summarized.
    /// Returns:
    ///   Presence state; unknown secure fields remain unverified.
    static func credentialSummary(for provider: ASRProvider) -> ModelCredentialSummary {
        credentialSummary(for: provider, snapshot: KeychainService.asrCredentialPresence(for: provider))
    }

    /// Evaluate ASR presence from non-secret values and secure-field metadata.
    ///
    /// Args:
    ///   provider: Provider whose requirements should be evaluated.
    ///   snapshot: Non-secret settings and known secure-field names.
    /// Returns:
    ///   Display state without constructing a cloud configuration or reading its secrets.
    static func credentialSummary(
        for provider: ASRProvider, snapshot: CredentialPresenceSnapshot
    ) -> ModelCredentialSummary {
        let status: ModelCredentialStatus
        switch provider {
        case .apple:
            status = .configured
        case .sherpa:
            status = ModelManager.isQwen3ASRBundled ? .configured : .missing
        case .doubaoOffline:
            // Local validity still requires the installed worker, manifest and model.
            status = DoubaoOfflineASRConfig(credentials: snapshot.values)?.isValid == true
                ? .configured : .missing
        case .volcano:
            status = volcanoCredentialStatus(snapshot)
        default:
            guard let configType = ASRProviderRegistry.configType(for: provider) else {
                return ModelCredentialSummary(status: .missing, hasStoredConfiguration: snapshot.hasStoredConfiguration)
            }
            let fields = configType.displayedCredentialFields(for: snapshot.values).filter { !$0.isOptional }
            status = requiredCredentialStatus(fields.map { snapshot.hasValue(for: $0) })
        }
        return ModelCredentialSummary(status: status, hasStoredConfiguration: snapshot.hasStoredConfiguration)
    }

    /// Check known ASR presence; unknown credentials are never reported as configured.
    ///
    /// Args:
    ///   provider: Provider to inspect through the non-secret presence snapshot.
    /// Returns:
    ///   Whether its required configuration is known to be present.
    static func hasConfiguredCredentials(for provider: ASRProvider) -> Bool {
        credentialSummary(for: provider).status == .configured
    }

    // MARK: - LLM Groups & Checks

    static let recommendedLLMProviders: [LLMProvider] = [.mytype, .doubao, .deepseek, .kimi, .openai, .gemini]
    static let localLLMProviders: [LLMProvider] = [.codexCLI, .ollama]

    static func llmProviders(in group: ModelProviderGroup) -> [LLMProvider] {
        switch group {
        case .recommended:
            return recommendedLLMProviders
        case .local:
            return localLLMProviders
        case .cloud:
            let recSet = Set(recommendedLLMProviders)
            let locSet = Set(localLLMProviders)
            return LLMProvider.allCases
                .filter { !recSet.contains($0) && !locSet.contains($0) }
                .sorted { $0.displayName.localizedAlphabeticalCompare($1.displayName) == .orderedAscending }
        }
    }

    /// Read display-only LLM presence without retrieving an API key.
    ///
    /// Args:
    ///   provider: Provider whose configuration should be summarized.
    /// Returns:
    ///   Non-secret presence state suitable for menus and settings lists.
    static func credentialSummary(for provider: LLMProvider) -> ModelCredentialSummary {
        credentialSummary(for: provider, snapshot: KeychainService.llmCredentialPresence(for: provider))
    }

    /// Evaluate LLM requirements using only the supplied non-secret snapshot.
    ///
    /// Args:
    ///   provider: Provider whose required fields should be evaluated.
    ///   snapshot: Non-secret values and known secure-field names.
    /// Returns:
    ///   Configured, missing or unknown presence state.
    static func credentialSummary(
        for provider: LLMProvider, snapshot: CredentialPresenceSnapshot
    ) -> ModelCredentialSummary {
        let status: ModelCredentialStatus
        if provider == .codexCLI {
            status = .configured
        } else if provider == .ollama {
            let hasModel = !(snapshot.values["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
            status = snapshot.hasStoredConfiguration && hasModel ? .configured : .missing
        } else if let configType = LLMProviderRegistry.configType(for: provider) {
            let fields = configType.credentialFields.filter { !$0.isOptional }
            status = requiredCredentialStatus(fields.map { snapshot.hasValue(for: $0) })
        } else {
            status = .missing
        }
        return ModelCredentialSummary(status: status, hasStoredConfiguration: snapshot.hasStoredConfiguration)
    }

    /// Check known LLM presence without treating an unverified key as missing.
    ///
    /// Args:
    ///   provider: Provider to inspect through its non-secret snapshot.
    /// Returns:
    ///   Whether all required values are known to be present.
    static func hasConfiguredCredentials(for provider: LLMProvider) -> Bool {
        credentialSummary(for: provider).status == .configured
    }

    /// Combine required fields without collapsing an unknown secret to false.
    ///
    /// Args:
    ///   values: Presence of each field; nil means its secure presence is unknown.
    /// Returns:
    ///   Missing if any requirement is absent, otherwise unknown or configured.
    private static func requiredCredentialStatus(_ values: [Bool?]) -> ModelCredentialStatus {
        if values.contains(where: { $0 == false }) { return .missing }
        if values.contains(where: { $0 == nil }) { return .unknown }
        return .configured
    }

    /// Match Volcano's explicit auth choice and legacy inference without creating a config.
    ///
    /// Args:
    ///   snapshot: Non-secret values; an absent authMode remains absent in legacy snapshots.
    /// Returns:
    ///   Presence of the chosen authentication path, or either valid inferred path.
    private static func volcanoCredentialStatus(_ snapshot: CredentialPresenceSnapshot) -> ModelCredentialStatus {
        let fields = Dictionary(uniqueKeysWithValues: VolcanoASRConfig.credentialFields.map { ($0.key, $0) })
        guard let apiField = fields["apiKey"], let appField = fields["appKey"], let accessField = fields["accessKey"] else {
            return .missing
        }
        let api = requiredCredentialStatus([snapshot.hasValue(for: apiField)])
        let legacy = requiredCredentialStatus([snapshot.hasValue(for: appField), snapshot.hasValue(for: accessField)])
        switch snapshot.values["authMode"] {
        case VolcanoASRConfig.authModeAPIKey: return api
        case VolcanoASRConfig.authModeLegacy: return legacy
        default:
            if api == .configured || legacy == .configured { return .configured }
            if api == .unknown || legacy == .unknown { return .unknown }
            return .missing
        }
    }

    // MARK: - Provider Symbols & Icons

    static func icon(for provider: ASRProvider) -> String {
        switch provider {
        case .mytype:      return "waveform.circle.fill"
        case .apple:       return "apple.logo"
        case .sherpa:      return "cpu"
        case .doubaoOffline: return "waveform"
        case .volcano:     return "flame.fill"
        case .soniox:      return "waveform.path.badge.plus"
        case .deepgram:    return "waveform.badge.waveform"
        case .cartesia:    return "sparkles"
        case .assemblyai:  return "waveform"
        case .elevenlabs:  return "waveform.path"
        case .gemini:      return "sparkles"
        case .grok:        return "brain.head.profile"
        case .metaMuse:    return "waveform.badge.mic"
        case .stepfun:     return "bolt.horizontal.fill"
        case .mimo:        return "message.and.waveform.fill"
        case .bailian:     return "cloud.fill"
        case .baidu:       return "pawprint.fill"
        case .openai:      return "circle.grid.cross.fill"
        case .azure:       return "square.grid.2x2.fill"
        default:           return "mic.fill"
        }
    }

    static func icon(for provider: LLMProvider) -> String {
        switch provider {
        case .mytype:      return "waveform.circle.fill"
        case .doubao:      return "sparkles"
        case .deepseek:    return "brain.fill"
        case .kimi:        return "moon.stars.fill"
        case .minimaxCN, .minimaxIntl: return "cube.fill"
        case .bailian:     return "cloud.fill"
        case .openrouter:  return "arrow.triangle.swap"
        case .openai:      return "circle.grid.cross.fill"
        case .gemini:      return "sparkles"
        case .zhipu:       return "lightbulb.fill"
        case .mimo:        return "text.bubble.fill"
        case .claude:      return "brain.head.profile"
        case .codexCLI:    return "terminal.fill"
        case .ollama:      return "server.rack"
        case .custom:      return "gearshape.fill"
        }
    }
}
