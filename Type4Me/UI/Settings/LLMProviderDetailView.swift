import SwiftUI

struct LLMProviderDetailView: View, SettingsCardHelpers {
    let provider: LLMProvider
    let isDefault: Bool
    var draftCoordinator: SettingsDraftCoordinator? = nil
    let onSetAsDefault: (LLMProvider) -> Void
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    @State private var llmCredentialValues: [String: String] = [:]
    @State private var savedLLMValues: [String: String] = [:]
    @State private var savedPresence = CredentialPresenceSnapshot(
        values: [:], secureFieldNames: [], hasStoredConfiguration: false
    )
    @State private var editedSecureFields: Set<String> = []
    @State private var loadedCredentialProvider: LLMProvider?
    @State private var hasStoredCredentials = false
    @State private var customModeFields: Set<String> = []
    @State private var llmTestStatus: SettingsTestStatus = .idle
    @State private var testTask: Task<Void, Never>?
    @State private var credentialReadError: CredentialSettingsReadFailure?
    @State private var credentialOperationID = UUID()
    @State private var disableThinking = false
    @State private var fetchedModelOptions: [FieldOption] = []
    @State private var isFetchingModels = false

    private var isDirty: Bool {
        llmCredentialValues != savedLLMValues || !editedSecureFields.isEmpty
    }

    private enum LLMCredentialItem: Identifiable {
        case credential(CredentialField)
        case thinkingMode

        var id: String {
            switch self {
            case .credential(let field): return field.key
            case .thinkingMode: return "thinkingMode"
            }
        }
    }

    private var currentLLMFields: [CredentialField] {
        LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
    }

    private var effectiveLLMValues: [String: String] {
        var result = llmCredentialValues
        let fields = currentLLMFields
        for field in fields where result[field.key] == nil && !field.defaultValue.isEmpty {
            result[field.key] = field.defaultValue
        }
        return result
    }

    private var hasLLMCredentials: Bool {
        if provider == .codexCLI {
            return true
        }
        if provider == .ollama {
            let model = (llmCredentialValues["model"] ?? savedLLMValues["model"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !model.isEmpty
        }
        let snapshot = CredentialSettingsDraft.snapshot(
            fields: currentLLMFields, saved: savedPresence, values: effectiveLLMValues,
            editedSecureFields: editedSecureFields
        )
        return ModelSettingsHelpers.credentialSummary(for: provider, snapshot: snapshot).canSelect
    }

    private var selectedLLMModel: String {
        if let model = effectiveLLMValues["model"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            return model
        }
        if let modelField = currentLLMFields.first(where: { $0.key == "model" }),
           !modelField.defaultValue.isEmpty {
            return modelField.defaultValue
        }
        return provider.modelOptions.first?.value ?? ""
    }

    private var selectedThinkingDisableField: ThinkingDisableField? {
        provider.thinkingDisableField(for: selectedLLMModel)
    }

    // MARK: - Body

    var body: some View {
        let _ = language
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            configurationSection
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .onAppear {
            loadCredentials()
            registerDraftParticipant()
        }
        .onDisappear {
            testTask?.cancel()
            credentialOperationID = UUID()
            llmTestStatus = .idle
            isFetchingModels = false
            loadedCredentialProvider = nil
            draftCoordinator?.unregister(.llmCredentials)
        }
        .onChange(of: provider) { _, newProvider in
            testTask?.cancel()
            llmTestStatus = .idle
            fetchedModelOptions = []
            isFetchingModels = false
            loadCredentials()
            registerDraftParticipant()
        }
        .onChange(of: language) { _, _ in
            if case .failed = llmTestStatus { llmTestStatus = .idle }
        }
        .onReceive(NotificationCenter.default.publisher(for: .credentialsDidChange)) { _ in
            guard !isDirty else { return }
            loadCredentials()
        }
    }

    private func registerDraftParticipant() {
        draftCoordinator?.register(
            .llmCredentials,
            isDirty: { isDirty },
            save: { saveCredentials() },
            discard: { revertCredentials() }
        )
    }
    // MARK: - Header Section

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            BrandIconView(llm: provider, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(provider.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(TF.settingsText)

                    if provider.isLocal {
                        Text(L("本地", "Local"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    } else if provider == .codexCLI {
                        Text(L("本机运行时", "Local CLI"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsAccentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.1)))
                    } else {
                        Text(L("云端大模型", "Cloud LLM"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    }
                }
            }

            Spacer()

            // Set as Default Button / Active Badge
            if isDefault {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsAccentBlue)
                    Text(L("默认引擎", "Default Engine"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentBlue)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.12)))
                .overlay(
                    Capsule()
                        .strokeBorder(TF.settingsAccentBlue.opacity(0.25), lineWidth: 0.5)
                )
            } else {
                Button {
                    handleSetAsDefault()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "star")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("设为默认", "Set as Default"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(hasLLMCredentials ? TF.settingsText : TF.settingsTextTertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(TF.settingsCardAlt))
                    .overlay(
                        Capsule()
                            .strokeBorder(TF.settingsInk.opacity(0.06), lineWidth: 0.5)
                    )
                }
                .buttonStyle(SettingsListRowButtonStyle())
                .disabled(!hasLLMCredentials)
                .settingsTooltip(
                    L("请先完善凭据", "Configure credentials first"),
                    isEnabled: !hasLLMCredentials
                )
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: - Configuration Section

    private var configurationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroupCard(L("参数配置", "Parameters"), icon: "slider.horizontal.3") {
                if provider == .codexCLI {
                    codexRuntimeNotice
                    SettingsDivider()
                }

                dynamicCredentialFields
            }

            if let credentialReadError {
                Text(credentialReadError.message)
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsAccentAmber)
                    .padding(.horizontal, 2)
            }

            // Integrated Action Bar
            HStack(alignment: .center, spacing: 8) {
                // Left: Feedback / Error message
                testStatusMessage(status: llmTestStatus)

                Spacer(minLength: 8)

                // Right: Action buttons with unified design language
                if isDirty {
                    revertButton {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            revertCredentials()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                testButton(
                    L("测试连接", "Test"),
                    status: llmTestStatus,
                    isEnabled: hasLLMCredentials
                ) { testLLMConnection() }

                if isDirty {
                    primaryButton(L("保存", "Save")) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            _ = saveCredentials()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .padding(.top, 4)
        }
    }

    private var codexRuntimeNotice: some View {
        Text(L(
            "使用本机已登录的 Codex CLI，无需单独配置 API Key。文本仍会发送到 OpenAI，并消耗 Codex 账号额度。",
            "Uses the Codex CLI already signed in on this Mac, with no separate API key configuration. Text is still sent to OpenAI and uses Codex account quota."
        ))
        .font(.system(size: 11))
        .foregroundStyle(TF.settingsTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    // MARK: - Dynamic Credential Fields

    private var dynamicCredentialFields: some View {
        let items: [LLMCredentialItem] = currentLLMFields.map { .credential($0) } +
            (thinkingToggleAvailable ? [.thinkingMode] : [])

        return VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { SettingsDivider() }
                switch item {
                case .credential(let field):
                    credentialFieldRow(field)
                case .thinkingMode:
                    thinkingModeRow
                }
            }
        }
    }

    @ViewBuilder
    private func credentialFieldRow(_ field: CredentialField) -> some View {
        if field.key == "model", provider.isOpenAICompatible {
            let options = fetchedModelOptions.isEmpty ? field.options : fetchedModelOptions
            let allOptions = options + [FieldOption(value: CredentialField.customValue, label: L("其他模型…", "Other model…"))]
            let pickerBinding = Binding<String>(
                get: {
                    if customModeFields.contains(field.key) {
                        return CredentialField.customValue
                    }
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: { newValue in
                    if newValue == CredentialField.customValue {
                        customModeFields.insert(field.key)
                        llmCredentialValues[field.key] = ""
                    } else {
                        customModeFields.remove(field.key)
                        llmCredentialValues[field.key] = newValue
                    }
                }
            )
            let customBinding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: { llmCredentialValues[field.key] = $0 }
            )
            settingsOptionRow(field.label, controlWidth: SettingsControlWidth.input) {
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        if isFetchingModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                fetchModels()
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 11))
                                    .foregroundStyle(TF.settingsTextSecondary)
                            }
                            .buttonStyle(.plain)
                            .settingsTooltip(L("从服务商拉取最新模型列表", "Fetch latest models from provider"))
                            .disabled(isFetchingModels || !hasLLMCredentials)
                        }
                        settingsDropdown(
                            selection: pickerBinding,
                            options: allOptions.map { ($0.value, $0.label) }
                        )
                    }
                    if customModeFields.contains(field.key) {
                        FixedWidthTextField(text: customBinding, placeholder: field.placeholder)
                            .padding(.horizontal, 12)
                            .frame(width: SettingsControlWidth.input, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                    }
                }
            }
        } else if !field.options.isEmpty && field.allowCustomInput {
            let allOptions = field.options + [FieldOption(value: CredentialField.customValue, label: L("自定义…", "Custom…"))]
            let pickerBinding = Binding<String>(
                get: {
                    if customModeFields.contains(field.key) {
                        return CredentialField.customValue
                    }
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: { newValue in
                    if newValue == CredentialField.customValue {
                        customModeFields.insert(field.key)
                        llmCredentialValues[field.key] = ""
                    } else {
                        customModeFields.remove(field.key)
                        llmCredentialValues[field.key] = newValue
                    }
                }
            )
            let customBinding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: { llmCredentialValues[field.key] = $0 }
            )
            settingsOptionRow(field.label, controlWidth: SettingsControlWidth.input) {
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        if field.key == "model", provider.isOpenAICompatible {
                            if isFetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    fetchModels()
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 11))
                                        .foregroundStyle(TF.settingsTextSecondary)
                                }
                                .buttonStyle(.plain)
                                .settingsTooltip(L("从服务商拉取最新模型列表", "Fetch latest models from provider"))
                                .disabled(isFetchingModels || !hasLLMCredentials)
                            }
                        }
                        settingsDropdown(
                            selection: pickerBinding,
                            options: allOptions.map { ($0.value, $0.label) }
                        )
                    }
                    if customModeFields.contains(field.key) {
                        FixedWidthTextField(text: customBinding, placeholder: field.placeholder)
                            .padding(.horizontal, 12)
                            .frame(width: SettingsControlWidth.input, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                    }
                }
            }
        } else if !field.options.isEmpty {
            let pickerBinding = Binding<String>(
                get: {
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    llmCredentialValues[field.key] = $0
                }
            )
            settingsPickerField(field.label, selection: pickerBinding, options: field.options)
        } else if field.isSecure {
            let binding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: {
                    llmCredentialValues[field.key] = $0
                    editedSecureFields.insert(field.key)
                }
            )
            settingsSecureField(
                field.label, text: binding, prompt: field.placeholder,
                storedValue: savedPresence.hasValue(for: field),
                hasStoredConfiguration: savedPresence.hasStoredConfiguration,
                isEdited: editedSecureFields.contains(field.key),
                onReveal: { await revealCredential(field) },
                onClear: {
                    llmCredentialValues[field.key] = ""
                    editedSecureFields.insert(field.key)
                }
            )
            .id("\(provider.rawValue).\(field.key)")
        } else {
            let binding = Binding<String>(
                get: {
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    llmCredentialValues[field.key] = $0
                }
            )
            settingsField(field.label, text: binding, prompt: field.placeholder)
        }
    }

    // MARK: - Thinking Mode Row

    private var thinkingToggleAvailable: Bool {
        selectedThinkingDisableField != nil
    }

    private var thinkingModeBinding: Binding<Bool> {
        Binding(
            get: {
                thinkingToggleAvailable && disableThinking
            },
            set: { newValue in
                guard thinkingToggleAvailable else { return }
                disableThinking = newValue
                LLMThinkingPreference.setDisabled(disableThinking, for: provider)
            }
        )
    }

    private var thinkingToggleDescription: String {
        if provider == .kimi,
           selectedLLMModel.lowercased().hasPrefix("kimi-k2.7-code") {
            return L("K2.7 始终思考，不发送 thinking 参数", "K2.7 always thinks; no thinking parameter is sent")
        }

        switch selectedThinkingDisableField {
        case .thinking:
            return L("发送 thinking: disabled", "Sends thinking: disabled")
        case .enableThinking:
            return L("发送 enable_thinking: false", "Sends enable_thinking: false")
        case .reasoningEffort:
            return L("发送 reasoning_effort: none", "Sends reasoning_effort: none")
        case .reasoning:
            return L("发送 reasoning.effort: none", "Sends reasoning.effort: none")
        case .think:
            return L("发送 think: false", "Sends think: false")
        case nil where provider.needsReasoningSplit:
            return L("不支持关闭，已自动分离 reasoning 内容", "Cannot disable; reasoning is separated")
        default:
            return L("暂无可靠关闭参数，仅隐藏返回中的 <think>", "No reliable disable parameter; hides returned <think>")
        }
    }

    private var thinkingModeRow: some View {
        settingsToggleRow(
            L("禁用思考", "Disable Thinking"),
            subtitle: thinkingToggleDescription,
            isOn: thinkingModeBinding,
            isEnabled: thinkingToggleAvailable
        )
    }

    // MARK: - Credential Loading & Save

    /// Loads public settings and saved presence without retrieving an API key.
    private func loadCredentials() {
        disableThinking = LLMThinkingPreference.isDisabled(for: provider)
        credentialReadError = nil
        let snapshot = KeychainService.llmCredentialPresence(for: provider)
        var values = snapshot.values
        for field in currentLLMFields where !field.isSecure && !field.defaultValue.isEmpty {
            if values[field.key] == nil { values[field.key] = field.defaultValue }
        }
        savedPresence = snapshot
        loadedCredentialProvider = provider
        llmCredentialValues = values
        savedLLMValues = values
        editedSecureFields = []
        hasStoredCredentials = snapshot.hasStoredConfiguration
        syncCustomModeFields()
    }

    /// Retrieves a saved key only when the user explicitly requests its value.
    ///
    /// Args:
    ///   field: Secure field requested by the user.
    /// Returns:
    ///   Whether the current draft can safely reveal the requested value.
    @MainActor
    private func revealCredential(_ field: CredentialField) async -> Bool {
        let currentProvider = provider
        guard loadedCredentialProvider == currentProvider, !Task.isCancelled else { return false }
        guard !editedSecureFields.contains(field.key) else { return true }
        do {
            let values = try await Task.detached(priority: .userInitiated) {
                try KeychainService.loadLLMCredentialsForUse(for: currentProvider) ?? [:]
            }.value
            guard !Task.isCancelled, loadedCredentialProvider == currentProvider,
                  !editedSecureFields.contains(field.key) else { return false }
            let value = values[field.key] ?? ""
            llmCredentialValues[field.key] = value
            savedLLMValues[field.key] = value
            savedPresence = KeychainService.llmCredentialPresence(for: currentProvider)
            credentialReadError = nil
            return true
        } catch {
            guard !Task.isCancelled, loadedCredentialProvider == currentProvider else { return false }
            credentialReadError = CredentialSettingsReadFailure(error)
            return false
        }
    }

    private func syncCustomModeFields() {
        var custom: Set<String> = []
        for field in currentLLMFields where field.allowCustomInput && !field.options.isEmpty {
            let val = llmCredentialValues[field.key] ?? field.defaultValue
            if !val.isEmpty && !field.options.contains(where: { $0.value == val }) {
                custom.insert(field.key)
            }
        }
        customModeFields = custom
    }

    /// Saves only public values and explicitly edited secrets, preserving untouched keys.
    ///
    /// Returns:
    ///   Whether every requested edit was saved.
    @discardableResult
    private func saveCredentials() -> Bool {
        let values = effectiveLLMValues
        do {
            try KeychainService.saveLLMCredentialEdits(
                for: provider, values: values, editedSecureFields: editedSecureFields
            )
            loadCredentials()
            llmTestStatus = .saved
            return true
        } catch {
            NSLog("[LLMProviderDetailView] Save failed: %@", String(describing: error))
            llmTestStatus = .failed(L("保存失败", "Save failed"))
            return false
        }
    }

    /// Discards edits by reloading non-secret state without opening the keychain.
    private func revertCredentials() {
        loadCredentials()
        llmTestStatus = .idle
    }

    private func handleSetAsDefault() {
        guard hasLLMCredentials else { return }
        if isDirty || !hasStoredCredentials {
            guard saveCredentials() else { return }
        }
        onSetAsDefault(provider)
    }

    // MARK: - Test Connection & Fetch Models

    /// Checks the selected provider using a short model request.
    ///
    /// The current draft credentials are validated without saving them. MyType uses the
    /// service's free authentication check; other providers retain their existing test prompt.
    private func testLLMConnection() {
        testTask?.cancel()
        let operationID = UUID()
        credentialOperationID = operationID
        isFetchingModels = false
        llmTestStatus = .testing
        credentialReadError = nil
        let draftValues = effectiveLLMValues
        let fields = currentLLMFields
        let editedFields = editedSecureFields
        let currentProvider = provider
        testTask = Task {
            do {
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                let stored = try await Task.detached(priority: .userInitiated) {
                    try KeychainService.loadLLMCredentialsForUse(for: currentProvider) ?? [:]
                }.value
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                let testValues = CredentialSettingsDraft.resolvedValues(
                    fields: fields, stored: stored, draft: draftValues,
                    editedSecureFields: editedFields
                )
                guard let configType = LLMProviderRegistry.configType(for: currentProvider),
                      let config = configType.init(credentials: testValues)
                else {
                    guard !Task.isCancelled else { return }
                    llmTestStatus = .failed(L("配置无效", "Invalid config"))
                    return
                }
                let llmConfig = config.toLLMConfig()
                let client = LLMClientFactory.make(for: currentProvider)
                let reply = try await client.process(
                    text: "hi",
                    prompt: "{text}",
                    config: llmConfig,
                    inputBoundary: .inline,
                    invocationContext: LLMInvocationContext(featureSource: .other, modeName: L("连接测试", "Connection Test"))
                )
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                llmTestStatus = .success
                NSLog("[LLMProviderDetailView] LLM test OK (%@): %d chars", currentProvider.rawValue, reply.count)
            } catch {
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                if let keychainError = error as? KeychainReadError {
                    credentialReadError = CredentialSettingsReadFailure(keychainError)
                    llmTestStatus = .idle
                } else {
                    llmTestStatus = .failed(error.localizedDescription)
                }
                NSLog("[LLMProviderDetailView] LLM test failed (%@): %@", currentProvider.rawValue, String(describing: error))
            }
        }
    }

    /// Retrieves model options using authorized credentials only after an explicit action.
    private func fetchModels() {
        guard !isFetchingModels else { return }
        testTask?.cancel()
        let operationID = UUID()
        credentialOperationID = operationID
        llmTestStatus = .idle
        isFetchingModels = true
        let draftValues = effectiveLLMValues
        let fields = currentLLMFields
        let editedFields = editedSecureFields
        let currentProvider = provider

        testTask = Task {
            defer {
                if credentialOperationID == operationID { isFetchingModels = false }
            }
            do {
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                let stored = try await Task.detached(priority: .userInitiated) {
                    try KeychainService.loadLLMCredentialsForUse(for: currentProvider) ?? [:]
                }.value
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                let values = CredentialSettingsDraft.resolvedValues(
                    fields: fields, stored: stored, draft: draftValues,
                    editedSecureFields: editedFields
                )
                guard let configType = LLMProviderRegistry.configType(for: currentProvider),
                      let config = configType.init(credentials: values)
                else { return }
                let llmConfig = config.toLLMConfig()
                guard let url = URL(string: "\(llmConfig.baseURL)/models") else { return }
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("Bearer \(llmConfig.apiKey)", forHTTPHeaderField: "Authorization")
                request.timeoutInterval = 10
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
                let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
                let models = decoded.data
                    .map { FieldOption(value: $0.id, label: $0.id) }
                    .sorted { $0.value < $1.value }
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                fetchedModelOptions = models
                NSLog("[LLMProviderDetailView] Fetched %d models for %@", models.count, currentProvider.rawValue)
            } catch {
                guard !Task.isCancelled, credentialOperationID == operationID,
                      loadedCredentialProvider == currentProvider else { return }
                if let keychainError = error as? KeychainReadError {
                    credentialReadError = CredentialSettingsReadFailure(keychainError)
                }
                NSLog("[LLMProviderDetailView] Model fetch failed (%@): %@", currentProvider.rawValue, String(describing: error))
            }
        }
    }
}

// MARK: - /v1/models Response

private struct ModelsResponse: Decodable {
    let data: [ModelEntry]
}

private struct ModelEntry: Decodable {
    let id: String
}
