import SwiftUI

/// Presents conversation search as a standalone page using the shared settings layout.
struct AgentHistorySearchSettingsSection: View, SettingsCardHelpers {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(AgentHistorySearchPreference.storageKey)
    private var historyRequested = AgentHistorySearchPreference.defaultEnabled
    @AppStorage(AgentSessionPrivacy.consentVersionKey) private var consentVersion = 0
    @AppStorage(AgentSemanticSearchPreference.storageKey)
    private var semanticEnabled = AgentSemanticSearchPreference.defaultEnabled
    @AppStorage(AntigravityInboxPreference.storageKey) private var antigravityInboxEnabled = false
    @State private var checking = false
    @State private var showsAdvancedDetails = false
    @State private var showsConsent = false
    private let embedding = AgentEmbeddingService.shared
    private let index = AgentIndexService.shared

    private var currentLanguage: AppLanguage { AppLanguage(rawValue: language) ?? .en }
    private var modelMegabytes: Int64 { (embedding.approximateModelBytes + 999_999) / 1_000_000 }
    private var isPreparingRecords: Bool { index.status.phase == .starting || index.status.phase == .syncing }
    private var historyEnabled: Bool {
        historyRequested && consentVersion == AgentSessionPrivacy.currentConsentVersion
    }
    private var historyChoice: Binding<Bool> {
        Binding(get: { historyEnabled }, set: { enabled in
            if enabled { showsConsent = true }
            else { AgentSessionPrivacy.setEnabled(false) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionHeader(
                label: "Agent",
                title: "Agent",
                description: copy("找回以前在 Claude 和 Codex 里聊过的内容。", "Find what you discussed in Claude and Codex.")
            )

            settingsGroupCard(copy("本地会话", "Local conversations"), icon: "text.magnifyingglass") {
                settingsToggleRow(
                    copy("整理本地会话", "Organize local conversations"),
                    subtitle: copy("找回以前的对话，接收 Agent 提醒。", "Find past conversations and receive Agent updates."),
                    isOn: historyChoice
                )

                if historyEnabled {
                    SettingsDivider()
                    recordStatus
                } else {
                    SettingsDivider()
                    Text(copy("由你决定是否开启。允许后才会读取 Codex 和 Claude 的本地会话。", "It's your choice. Codex and Claude conversations are read only after you allow access."))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 12)
                }
            }

            Label(AgentSessionPrivacyCopy.text(.localSummary, language: currentLanguage), systemImage: "lock.shield")
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)

            if historyEnabled {
                settingsGroupCard(copy("可选功能", "Optional features"), icon: "sparkles") {
                    settingsToggleRow(
                        AgentSessionPrivacyCopy.text(.antigravityInboxTitle, language: currentLanguage),
                        subtitle: AgentSessionPrivacyCopy.text(.antigravityInboxDetail, language: currentLanguage),
                        isOn: $antigravityInboxEnabled
                    )
                    .onChange(of: antigravityInboxEnabled) { _, _ in
                        AgentSessionPrivacyController.shared.applyCurrentChoice()
                    }

                    SettingsDivider()
                    settingsToggleRow(
                        copy("按意思查找", "Search by meaning"),
                        subtitle: copy("记不清原话，也能找到相关会话。", "Find related conversations even when you don't remember the exact words."),
                        isOn: $semanticEnabled
                    )
                    .onChange(of: semanticEnabled) { _, _ in index.semanticPreferencesDidChange() }

                    SettingsDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        if !embedding.runtimeInstalled || !embedding.hasModel {
                            Text(copy("需要安装 Ollama，并下载约 \(modelMegabytes) MB 的搜索组件。已安装的会自动识别。", "Requires Ollama and a search component of about \(modelMegabytes) MB. Existing installations are detected automatically."))
                                .font(.system(size: 11))
                                .foregroundStyle(TF.settingsTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if semanticEnabled {
                            installationStatus
                        } else {
                            Text(copy("不开启也可以用关键词搜索，无需额外安装。", "Keyword search works without this feature or any extra installation."))
                                .font(.system(size: 11))
                                .foregroundStyle(TF.settingsTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 12)
                }
                .padding(.top, 20)
            }

            advancedDetails
                .padding(.top, 20)
        }
        .sheet(isPresented: $showsConsent) {
            AgentSessionConsentView {
                AgentSessionPrivacy.setEnabled(true)
                showsConsent = false
            } cancel: {
                showsConsent = false
            }
        }
        .task { await checkDependencies() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await checkDependencies() }
        }
    }

    private var recordStatus: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(AgentHistorySearchSettingsCopy.recordStatus(index.status, language: currentLanguage))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(AgentHistorySearchSettingsCopy.needsRecordRetry(index.status.phase)
                ? copy("重新准备", "Try again") : copy("更新会话", "Update conversations")) {
                updateIndex()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(TF.settingsAccentBlue)
            .fixedSize()
            .disabled(isPreparingRecords)
        }
        .padding(.vertical, 12)
    }

    private var installationStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AgentHistorySearchSettingsCopy.semanticStatus(
                embedding.phase,
                downloadFailed: embedding.downloadFailed,
                searchAvailable: index.semanticSearchAvailable,
                conversationsIncomplete: index.searchMayBeIncomplete,
                language: currentLanguage
            ))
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
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TF.settingsAccentBlue)
            } else {
                HStack(spacing: 16) {
                    if !embedding.runtimeInstalled {
                        Button(copy("安装 Ollama", "Install Ollama")) { embedding.openOllamaDownload() }
                    } else if !embedding.hasModel {
                        Button(embedding.downloadFailed ? copy("重试下载", "Retry download") : copy("下载搜索组件", "Download search component")) {
                            embedding.downloadModel()
                        }
                        .disabled(checking)
                    }
                    Button(checking ? copy("正在检查…", "Checking…") : copy("重新检查", "Check again")) {
                        Task { await checkDependencies() }
                    }
                    .disabled(checking)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TF.settingsAccentBlue)
            }
        }
    }

    private var advancedDetails: some View {
        DisclosureGroup(isExpanded: $showsAdvancedDetails) {
            VStack(alignment: .leading, spacing: 12) {
                Text(AgentSessionPrivacyCopy.text(.sources, language: currentLanguage))
                Text("~/.codex/session_index.jsonl\n~/.codex/state_*.sqlite\n~/.codex/sessions/ · ~/.codex/archived_sessions/\n~/.claude/sessions/ · ~/.claude/projects/\n~/Library/Application Support/Claude/claude-code-sessions/\n~/Library/Logs/Claude/main.log")
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                Text(AgentSessionPrivacyCopy.text(.antigravityInboxDetail, language: currentLanguage))
                Text(copy("允许后，会整理最近 30 天活跃会话中的可见对话并持续更新；提醒会读取会话的运行状态。不会遍历整个磁盘。", "After you allow access, visible dialogue from sessions active in the last 30 days is indexed and kept up to date. Updates use conversation activity status. This feature does not scan the whole disk."))
                Text(AgentSessionPrivacyCopy.text(.control, language: currentLanguage))
                Text(index.status.summary(language: currentLanguage))
                if historyEnabled && semanticEnabled {
                    Text(copy("本地模型：Qwen3 Embedding 0.6B。Ollama 本身还需额外存储空间。", "Local model: Qwen3 Embedding 0.6B. Ollama requires additional storage space."))
                    Text(embedding.phase.summary(language: currentLanguage))
                }
                Text(copy("会话索引和 embedding 均在本机处理。下载组件需要联网；组件不可用时，会尝试用关键词搜索。", "Conversation indexing and embedding are processed locally. Downloading components requires internet access; keyword search is used when those components are unavailable."))
                Text(AgentSessionPrivacyCopy.text(.otherServices, language: currentLanguage))
            }
            .font(.system(size: 11))
            .foregroundStyle(TF.settingsTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 12)
        } label: {
            Text(copy("读取范围与隐私", "Sources and privacy"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TF.settingsTextSecondary)
        }
        .tint(TF.settingsTextSecondary)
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
        if AgentHistorySearchSettingsCopy.needsRecordRetry(index.status.phase) {
            index.retry()
        } else {
            index.requestSync()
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

/// Keeps the primary page understandable while retaining technical state in Advanced details.
enum AgentHistorySearchSettingsCopy {
    /// Chooses the recovery action for a local archive that cannot currently run.
    ///
    /// Args:
    ///   phase: Current local archive phase.
    ///
    /// Returns:
    ///   Whether the update button should restart preparation rather than request a sync.
    static func needsRecordRetry(_ phase: AgentIndexService.Status.Phase) -> Bool {
        switch phase {
        case .failed, .portOccupied, .incompatible, .notRunning, .notConfigured, .helperMissing: true
        default: false
        }
    }

    /// Describes search readiness without exposing indexing or service terminology.
    ///
    /// Args:
    ///   status: Current archive state, including coverage information.
    ///   language: Language selected for the visible settings page.
    ///
    /// Returns:
    ///   A short, localized readiness message that does not overstate partial coverage.
    static func recordStatus(_ status: AgentIndexService.Status, language: AppLanguage) -> String {
        let zh = language == .zh
        switch status.phase {
        case .disabled:
            return zh ? "会话搜索已关闭。" : "Conversation search is off."
        case .starting:
            return zh ? "正在准备已有会话，首次使用可能需要一点时间…" : "Preparing your conversations. First-time setup may take a moment…"
        case .syncing:
            return zh ? "正在更新会话…" : "Updating conversations…"
        case .embedding:
            return zh ? "正在整理会话，搜索结果会逐步补齐…" : "Preparing conversations. More search results will become available…"
        case .partialFailure:
            return zh ? "部分会话还没准备好，可更新后再试。" : "Some conversations are not ready yet. Update and try again."
        case .checked, .keywordReady:
            if status.searchMayBeIncomplete {
                return zh ? "部分会话还没准备好，可更新后再试。" : "Some conversations are not ready yet. Update and try again."
            }
            return zh ? "会话已更新，可以搜索。" : "Conversations are up to date and ready to search."
        case .notConfigured, .helperMissing, .notRunning, .portOccupied, .incompatible, .failed:
            return zh ? "会话暂时无法搜索，请重新准备。" : "Conversation search is unavailable. Try again to prepare it."
        }
    }

    /// Explains the optional setup's next step without presenting internal failure details.
    ///
    /// Args:
    ///   phase: Current local search component phase.
    ///   downloadFailed: Whether the last download needs another attempt.
    ///   searchAvailable: Whether the local archive can accept searches by meaning.
    ///   conversationsIncomplete: Whether some conversations may still be absent from results.
    ///   language: Language selected for the visible settings page.
    ///
    /// Returns:
    ///   A localized setup message, distinguishing a ready component from ready conversations.
    static func semanticStatus(
        _ phase: AgentEmbeddingService.Phase,
        downloadFailed: Bool,
        searchAvailable: Bool,
        conversationsIncomplete: Bool,
        language: AppLanguage
    ) -> String {
        let zh = language == .zh
        if downloadFailed && phase != .downloading && phase != .ready {
            return zh ? "下载未完成，可以重试。" : "The download did not finish. You can retry."
        }
        switch phase {
        case .disabled, .checking:
            return zh ? "正在检查这台 Mac 上的搜索组件…" : "Checking for search components on this Mac…"
        case .ollamaMissing:
            return zh ? "先安装 Ollama，回到这里继续。" : "Install Ollama, then return here to continue."
        case .modelMissing:
            return zh ? "Ollama 已找到，下载搜索组件即可继续。" : "Ollama is installed. Download the search component to continue."
        case .starting:
            return zh ? "正在准备按意思查找…" : "Preparing search by meaning…"
        case .downloading:
            return zh ? "正在下载，完成后会自动准备会话。" : "Downloading. Your conversations will be prepared automatically when it finishes."
        case .ready:
            if !searchAvailable {
                return zh ? "搜索组件已就绪，等待会话准备完成。" : "Search components are ready. Waiting for conversations to be prepared."
            }
            if conversationsIncomplete {
                return zh ? "已经可以按意思查找，部分会话还没准备好。" : "Search by meaning is available. Some conversations are not ready yet."
            }
            return zh ? "已准备好，可以按意思查找。" : "Ready to find conversations by meaning."
        case .portOccupied, .failed:
            return zh ? "按意思查找暂不可用，请重新检查。" : "Search by meaning is unavailable. Check again to retry."
        }
    }
}
