import SwiftUI

/// Presents local indexing first, with model installation as an optional enhancement.
struct AgentHistorySearchSettingsSection: View {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(AgentHistorySearchPreference.storageKey)
    private var historyEnabled = AgentHistorySearchPreference.defaultEnabled
    @AppStorage(AgentSemanticSearchPreference.storageKey)
    private var semanticEnabled = AgentSemanticSearchPreference.defaultEnabled
    @State private var checking = false
    private let embedding = AgentEmbeddingService.shared
    private let index = AgentIndexService.shared

    private var currentLanguage: AppLanguage { AppLanguage(rawValue: language) ?? .en }
    private var modelMegabytes: Int64 { (embedding.approximateModelBytes + 999_999) / 1_000_000 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(copy("根据历史内容找事情", "Find activities from conversation history"), isOn: $historyEnabled)
                .font(.system(size: 12))
                .tint(TF.settingsAccentBlue)
                .onChange(of: historyEnabled) { _, _ in index.preferencesDidChange() }
            Text(copy("在本机建立 Claude 和 Codex 的会话索引，核对搜索结果后打开原会话。", "Build a local index of Claude and Codex conversations, review matches, and open the original session."))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if historyEnabled {
                HStack(alignment: .top, spacing: 12) {
                    Text(index.status.summary(language: currentLanguage))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(copy("更新记录", "Update records")) { updateIndex() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TF.settingsAccentBlue)
                        .disabled(index.status.phase == .starting || index.status.phase == .syncing)
                }
                Text(copy("首次启用会自动建立索引，之后持续更新最近 30 天活跃会话的可见对话。未安装模型也能按关键词查找。", "The index is created on first use, then updated for visible dialogue in sessions active in the last 30 days. Keyword search works without a model."))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle(copy("启用本地语义搜索（选装）", "Enable local semantic search (optional)"), isOn: $semanticEnabled)
                    .font(.system(size: 12))
                    .tint(TF.settingsAccentBlue)
                    .onChange(of: semanticEnabled) { _, _ in index.semanticPreferencesDidChange() }
                Text(copy("按意思查找会话，需要 Ollama 和 Qwen3 Embedding 0.6B。已有模型会直接复用；新下载约 \(modelMegabytes) MB，另需 Ollama 本身的空间。", "Find conversations by meaning with Ollama and Qwen3 Embedding 0.6B. Existing models are reused. A new model download is about \(modelMegabytes) MB, in addition to Ollama."))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if semanticEnabled { installationStatus }
                Label(copy("会话索引和 embedding 只在本机处理，模型不可用时使用关键词搜索。", "Conversation indexing and embedding stay on this Mac. Keyword search is used when the model is unavailable."), systemImage: "lock.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(copy("模型下载需要联网。此设置仅控制历史检索；语音识别、润色和你主动发给 Agent 的内容使用各自的服务。", "Model downloads require internet access. This setting covers history retrieval; speech recognition, rewriting, and content you send to an Agent use their respective services."))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await checkDependencies() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await checkDependencies() }
        }
    }

    private var installationStatus: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(embedding.phase.summary(language: currentLanguage))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if embedding.isDownloading {
                if embedding.totalDownloadBytes > 0 {
                    ProgressView(value: Double(embedding.downloadedBytes), total: Double(embedding.totalDownloadBytes))
                        .tint(TF.settingsAccentBlue)
                    Text(downloadProgress)
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Button(copy("取消下载", "Cancel download")) { embedding.cancelDownload() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TF.settingsAccentBlue)
            } else {
                HStack(spacing: 16) {
                    if !embedding.runtimeInstalled {
                        Button(copy("下载 Ollama", "Download Ollama")) { embedding.openOllamaDownload() }
                    } else if !embedding.hasModel {
                        Button(embedding.downloadFailed ? copy("重试模型下载", "Retry model download") : copy("下载检索模型", "Download search model")) {
                            embedding.downloadModel()
                        }
                        .disabled(checking)
                    }
                    Button(checking ? copy("正在检测…", "Checking…") : copy("重新检测", "Check again")) {
                        Task { await checkDependencies() }
                    }
                    .disabled(checking)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TF.settingsAccentBlue)
            }
        }
    }

    private var downloadProgress: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: embedding.downloadedBytes) + " / "
            + formatter.string(fromByteCount: embedding.totalDownloadBytes)
    }

    /// Refreshes optional dependencies without changing preferences or downloading anything.
    private func checkDependencies() async {
        guard !checking, !embedding.isDownloading else { return }
        checking = true
        defer { checking = false }
        if historyEnabled { await embedding.refresh() }
        if historyEnabled { index.semanticPreferencesDidChange() }
    }

    /// Starts or refreshes the user's local archive without deleting existing history.
    private func updateIndex() {
        switch index.status.phase {
        case .failed, .portOccupied, .incompatible, .notRunning, .notConfigured, .helperMissing: index.retry()
        default: index.requestSync()
        }
    }

    /// Resolves display strings from the observed language rather than caching launch-time text.
    ///
    /// Args:
    ///   chinese: Chinese display text.
    ///   english: English display text.
    ///
    /// Returns:
    ///   The current language's display text.
    private func copy(_ chinese: String, _ english: String) -> String {
        currentLanguage == .zh ? chinese : english
    }
}
