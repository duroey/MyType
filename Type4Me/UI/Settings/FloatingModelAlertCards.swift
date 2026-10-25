import SwiftUI

/// Transient copy for configuration alerts, preserving unchecked credential state.
struct FloatingModelAlertContent: Equatable {
    let title: String
    let subtitle: String

    /// Build the appropriate message without converting unchecked credentials to missing.
    ///
    /// Args:
    ///   category: Recognition or text-processing model category.
    ///   status: Non-secret configuration presence.
    /// Returns:
    ///   Localized alert text, or nil when configuration is known to be present.
    static func make(for category: ModelCategory, status: ModelCredentialStatus) -> Self? {
        switch status {
        case .configured:
            return nil
        case .unknown:
            return Self(
                title: category == .asr
                    ? L("语音识别凭据待验证", "Speech recognition credentials: Not checked")
                    : L("文本处理凭据待验证", "Text processing credentials: Not checked"),
                subtitle: L("使用模型时会验证已保存的凭据", "Saved credentials will be checked when the model is used")
            )
        case .missing:
            return Self(
                title: category == .asr
                    ? L("需配置默认语音识别模型", "Configure Speech Recognition Model")
                    : L("需配置默认文本润色模型", "Configure Text Polishing Model"),
                subtitle: category == .asr
                    ? L("点击前往模型页配置 API Key 或本地模型", "Click to set up API keys or local models")
                    : L("用于智能纠错、标点与改写", "Used for smart punctuation and rewriting")
            )
        }
    }
}

/// Floating alert cards shown on the home page (bottom-right) when default ASR
/// or LLM model configuration is missing or unchecked. Tapping a card jumps to the
/// Models settings tab with the corresponding category focused.
struct FloatingModelAlertCards: View {

    @Environment(AppNavigationModel.self) private var navigationModel
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var asrCredentialStatus: ModelCredentialStatus = .configured
    @State private var llmCredentialStatus: ModelCredentialStatus = .configured
    @State private var hoveredCard: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if AppIdentity.usesManagedService
                && (asrCredentialStatus == .missing || llmCredentialStatus == .missing) {
                alertCard(
                    id: "service", color: TF.settingsAccentAmber, icon: "waveform",
                    title: L("激活 MyType 服务", "Activate MyType Service"),
                    subtitle: L("激活后即可开始语音输入和润色", "Activate to start dictation and text polishing"),
                    action: { navigationModel.selectedTab = .models }
                )
            }
            if !AppIdentity.usesManagedService,
               let content = FloatingModelAlertContent.make(for: .asr, status: asrCredentialStatus) {
                alertCard(
                    id: "asr",
                    color: asrCredentialStatus == .missing
                        ? Color(red: 1.0, green: 0.35, blue: 0.35) : TF.settingsTextSecondary,
                    icon: asrCredentialStatus == .missing ? "waveform.badge.exclamationmark" : "info.circle",
                    title: content.title,
                    subtitle: content.subtitle,
                    action: {
                        navigationModel.selectedTab = .models
                        navigationModel.pendingModelCategory = .asr
                    }
                )
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
            }

            if !AppIdentity.usesManagedService,
               let content = FloatingModelAlertContent.make(for: .llm, status: llmCredentialStatus) {
                alertCard(
                    id: "llm",
                    color: llmCredentialStatus == .missing ? TF.settingsAccentAmber : TF.settingsTextSecondary,
                    icon: llmCredentialStatus == .missing ? "sparkles" : "info.circle",
                    title: content.title,
                    subtitle: content.subtitle,
                    action: {
                        navigationModel.selectedTab = .models
                        navigationModel.pendingModelCategory = .llm
                    }
                )
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: asrCredentialStatus)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: llmCredentialStatus)
        .onAppear {
            checkModelStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .credentialsDidChange)) { _ in
            checkModelStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .asrProviderDidChange)) { _ in
            checkModelStatus()
        }
    }

    private func alertCard(
        id: String,
        color: Color,
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredCard == id

        return Button(action: action) {
            HStack(spacing: 12) {
                // Icon indicator
                ZStack {
                    Circle()
                        .fill(color.opacity(0.18))
                        .frame(width: 32, height: 32)
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(color)
                }

                // Title and subtitle
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)

                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.65))
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.4))
                    .padding(.leading, 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(red: 0.12, green: 0.13, blue: 0.16).opacity(isHovered ? 0.96 : 0.88))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(color.opacity(isHovered ? 0.6 : 0.3), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.2), radius: 10, x: 0, y: 4)
            .scaleEffect(isHovered ? 1.015 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredCard = hovering ? id : nil
        }
    }

    /// Refresh presentation from metadata without requesting access to saved secrets.
    private func checkModelStatus() {
        let currentASR = KeychainService.selectedASRProvider
        let currentLLM = KeychainService.selectedLLMProvider
        asrCredentialStatus = ModelSettingsHelpers.credentialSummary(for: currentASR).status
        llmCredentialStatus = ModelSettingsHelpers.credentialSummary(for: currentLLM).status
    }
}
