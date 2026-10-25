import SwiftUI

/// Presents one MyType service without exposing the underlying providers or stored authorization.
struct MyTypeServiceSettingsSection: View, SettingsCardHelpers {
    var onAuthorizationChange: ((Bool) -> Void)? = nil

    @State private var isAuthorized = false
    @State private var isEditingCode = false
    @State private var accessCode = ""
    @State private var credentialReadFailed = false
    @State private var isWorking = false
    @State private var feedback: Feedback = .none
    @State private var serviceTask: Task<Void, Never>?
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    private enum Feedback: Equatable {
        case none, activated, connected, invalidCode, authorizationRejected, connectionFailed, storageUnavailable, saveFailed

        var message: String? {
            switch self {
            case .none: return nil
            case .activated: return L("授权已完成，可以开始使用了。", "Your access is activated. You are ready to start.")
            case .connected: return L("MyType 连接正常。", "MyType is connected.")
            case .invalidCode: return L("请检查授权码是否完整。", "Check that you entered the complete access code.")
            case .authorizationRejected: return L("授权码不可用，请检查后重新输入。", "This access code is unavailable. Check it and try again.")
            case .connectionFailed: return L("暂时无法连接 MyType，请检查网络后重试。", "MyType could not connect. Check your connection and try again.")
            case .storageUnavailable: return L("暂时无法读取授权，请解锁系统钥匙串后重试。", "Your access could not be read. Unlock the system keychain and try again.")
            case .saveFailed: return L("授权未能保存，请重试。", "Your access could not be saved. Please try again.")
            }
        }

        var isSuccess: Bool {
            switch self {
            case .activated, .connected: return true
            default: return false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroupCard(L("MyType 服务", "MyType service"), icon: "checkmark.shield") {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        Image(systemName: isAuthorized ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(isAuthorized ? TF.settingsAccentBlue : TF.settingsTextTertiary)
                        Text(isAuthorized ? L("已授权", "Activated") : L("待授权", "Activation needed"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(TF.settingsText)
                        Spacer()
                        if isWorking {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel(L("正在连接", "Connecting"))
                        }
                    }

                    Text(isAuthorized
                         ? L("语音输入与文字润色由 MyType 为你提供。", "MyType provides your voice input and text polishing.")
                         : L("输入收到的授权码，即可开始使用。", "Enter the access code you received to get started."))
                        .font(.system(size: 12))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if credentialReadFailed {
                        secondaryButton(L("重试", "Retry"), isEnabled: !isWorking) {
                            refreshAuthorization()
                        }
                    } else if !isAuthorized || isEditingCode {
                        authorizationForm
                    } else {
                        HStack(spacing: 8) {
                            secondaryButton(L("检查连接", "Check connection"), icon: "arrow.clockwise", isEnabled: !isWorking) {
                                checkConnection()
                            }
                            secondaryButton(L("更换授权码", "Change access code"), isEnabled: !isWorking) {
                                accessCode = ""
                                feedback = .none
                                isEditingCode = true
                            }
                        }
                    }
                    if let message = feedback.message {
                        Text(message)
                            .font(.system(size: 11))
                            .foregroundStyle(feedback.isSuccess ? TF.settingsAccentBlue : TF.settingsAccentAmber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 14)
            }

            Text(L("语音输入和润色需要联网。Agent 历史索引保存在本机。", "Voice input and polishing need an internet connection. Your Agent history index stays on this Mac."))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .onAppear { refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: .credentialsDidChange)) { _ in
            if !isWorking { refreshAuthorization() }
        }
        .onDisappear {
            serviceTask?.cancel()
            serviceTask = nil
            accessCode = ""
        }
        .environment(\.locale, Locale(identifier: language))
    }

    private var authorizationForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField(L("授权码", "Access code"), text: $accessCode)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                .disabled(isWorking)
                .accessibilityLabel(L("MyType 授权码", "MyType access code"))
                .onSubmit { activate() }
            HStack(spacing: 8) {
                primaryButton(L("激活", "Activate"), isEnabled: !isWorking && !accessCode.isEmpty) {
                    activate()
                }
                if isAuthorized {
                    secondaryButton(L("取消", "Cancel"), isEnabled: !isWorking) {
                        accessCode = ""
                        isEditingCode = false
                        feedback = .none
                    }
                }
            }
        }
    }

    /// Reads both secure service credentials without copying either into the visible input field.
    ///
    /// Returns:
    ///   The shared authorization when both service functions have the same valid credential.
    /// Throws:
    ///   A Keychain error if authorization cannot be safely read.
    private func storedAccessToken() throws -> String? {
        guard let asr = try KeychainService.loadASRCredentialsCheckingKeychain(for: .mytype),
              let llm = try KeychainService.loadLLMCredentialsCheckingKeychain(for: .mytype),
              let asrConfig = MyTypeASRConfig(credentials: asr),
              let llmConfig = MyTypeLLMConfig(credentials: llm),
              asrConfig.accessToken == llmConfig.accessToken else { return nil }
        return asrConfig.accessToken
    }

    /// Refreshes the saved authorization state while leaving the user's unsaved input private.
    private func refreshAuthorization() {
        do {
            isAuthorized = try storedAccessToken() != nil
            credentialReadFailed = false
            if feedback == .storageUnavailable { feedback = .none }
        } catch {
            isAuthorized = false
            credentialReadFailed = true
            feedback = .storageUnavailable
        }
        onAuthorizationChange?(isAuthorized)
    }

    /// Checks service access for the saved account without making an inference request.
    private func checkConnection() {
        guard !isWorking else { return }
        let token: String
        do {
            guard let saved = try storedAccessToken() else {
                refreshAuthorization()
                return
            }
            token = saved
        } catch {
            feedback = .storageUnavailable
            credentialReadFailed = true
            return
        }
        isWorking = true
        feedback = .none
        serviceTask = Task {
            defer { isWorking = false }
            do {
                try await MyTypeServiceConfiguration.validateAccessToken(token)
                try Task.checkCancellation()
                feedback = .connected
            } catch {
                guard !Task.isCancelled else { return }
                feedback = connectionFeedback(for: error)
                if feedback == .authorizationRejected {
                    isAuthorized = false
                    isEditingCode = true
                    onAuthorizationChange?(false)
                }
            }
        }
    }

    /// Activates both service functions after the free access check accepts the submitted code.
    private func activate() {
        guard !isWorking, !credentialReadFailed else { return }
        let token = accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MyTypeServiceConfiguration.isValidToken(token) else {
            feedback = .invalidCode
            return
        }
        isWorking = true
        feedback = .none
        serviceTask = Task {
            defer { isWorking = false }
            do {
                try await MyTypeServiceConfiguration.validateAccessToken(token)
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled else { return }
                feedback = connectionFeedback(for: error)
                return
            }
            do {
                try saveAuthorization(token)
                KeychainService.selectedASRProvider = .mytype
                KeychainService.selectedLLMProvider = .mytype
                accessCode = ""
                isEditingCode = false
                isAuthorized = true
                feedback = .activated
                onAuthorizationChange?(true)
            } catch {
                refreshAuthorization()
                feedback = .saveFailed
            }
        }
    }

    /// Saves the shared authorization while restoring the previous account if either write fails.
    ///
    /// Args:
    ///   token: Service authorization that has passed the free connection check.
    /// Throws:
    ///   A storage error; the previous credentials are restored whenever Keychain permits it.
    private func saveAuthorization(_ token: String) throws {
        let previousASR = try KeychainService.loadASRCredentialsCheckingKeychain(for: .mytype) ?? [:]
        let previousLLM = try KeychainService.loadLLMCredentialsCheckingKeychain(for: .mytype) ?? [:]
        do {
            let credentials = ["accessToken": token]
            try KeychainService.saveASRCredentials(for: .mytype, values: credentials)
            try KeychainService.saveLLMCredentials(for: .mytype, values: credentials)
        } catch {
            try? KeychainService.saveASRCredentials(for: .mytype, values: previousASR)
            try? KeychainService.saveLLMCredentials(for: .mytype, values: previousLLM)
            throw error
        }
    }

    /// Maps service failures to simple localized guidance without exposing response details.
    ///
    /// Args:
    ///   error: Error from the free service-access request.
    /// Returns:
    ///   A safe message for the account-access or network problem.
    private func connectionFeedback(for error: Error) -> Feedback {
        if case MyTypeServiceError.accessDenied(let status) = error,
           status == 401 || status == 403 {
            return .authorizationRejected
        }
        return .connectionFailed
    }
}
