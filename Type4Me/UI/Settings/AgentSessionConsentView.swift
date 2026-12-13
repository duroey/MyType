import SwiftUI

/// Gives the user a choice before any local conversation reader is started.
struct AgentSessionConsentView: View {
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault
    let allow: () -> Void
    let cancel: () -> Void
    private var language: AppLanguage { AppLanguage(rawValue: languageRaw) ?? .en }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label(copy(.title), systemImage: "lock.shield")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(TF.settingsText)

            VStack(alignment: .leading, spacing: 12) {
                Text(copy(.purpose))
                Label(copy(.localProcessing), systemImage: "desktopcomputer")
                Text(copy(.control))
            }
            .font(.system(size: 12))
            .foregroundStyle(TF.settingsText)
            .fixedSize(horizontal: false, vertical: true)

            Text(copy(.otherServices))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Spacer()
                Button(copy(.notNow), action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(copy(.allow), action: allow)
                    .buttonStyle(.borderedProminent)
                    .tint(TF.settingsAccentBlue)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(TF.settingsWindowBackground)
    }

    /// Renders each label from the live language setting, including an already open sheet.
    ///
    /// Args:
    ///   key: Stable semantic copy identifier.
    ///
    /// Returns:
    ///   Text for the currently selected interface language.
    private func copy(_ key: AgentSessionPrivacyCopy.Key) -> String {
        AgentSessionPrivacyCopy.text(key, language: language)
    }
}

enum AgentSessionPrivacyCopy {
    enum Key: CaseIterable {
        case title, purpose, localProcessing, control, sources, otherServices, localSummary, allow, notNow
        case searchSourcesDetail
    }

    /// Keeps the permission notice and its permanent explanation consistent in both languages.
    ///
    /// Args:
    ///   key: Stable copy identifier, never stored as a translated preference.
    ///   language: Current interface language.
    ///
    /// Returns:
    ///   A concise explanation of the actual local processing boundary.
    static func text(_ key: Key, language: AppLanguage) -> String {
        let zh = language == .zh
        switch key {
        case .title:
            return zh ? "允许整理本地会话？" : "Allow access to local conversations?"
        case .purpose:
            return zh ? "MyType 将整理这台 Mac 上 Codex、Claude、Antigravity 和当前账号的 WorkBuddy 会话，用于搜索和消息提醒。消息队列会显示这些来源的运行状态和可见助手回复，也会显示 ChatGPT 的会话标题和运行状态。当前账号的 ChatGPT Work 历史会话仅按标题搜索。"
                : "MyType organizes local Codex, Claude, Antigravity, and the current account’s WorkBuddy conversations for search and inbox updates. The inbox shows activity and visible assistant replies from these sources, plus ChatGPT titles and running status. You can search the current account’s ChatGPT Work history by title only."
        case .localProcessing:
            return zh ? "会话内容在本机整理、搜索和推荐，不会自动上传。可选的“按意思查找”也只在这台 Mac 上运行。"
                : "Your conversations are organized, searched, and suggested on this Mac, without automatic uploads. Optional search by meaning also runs locally."
        case .control:
            return zh ? "你可以随时在 Agent 中关闭。关闭后停止读取和更新，已整理的记录仍会保留在本机。"
                : "You can turn this off anytime in Agent. Reading and updates will stop; records already organized will remain on this Mac."
        case .sources:
            return zh ? "可搜索 Codex、Claude、Antigravity 和当前账号的 WorkBuddy 会话。当前账号的 ChatGPT Work 历史会话仅按标题搜索，点击结果会在 ChatGPT 客户端打开。消息队列也会显示 ChatGPT 的会话标题和运行状态。"
                : "Search Codex, Claude, Antigravity, and the current account’s WorkBuddy conversations. Search the current account’s ChatGPT Work history by title only and open results in the ChatGPT app. The inbox also shows ChatGPT conversation titles and running status."
        case .searchSourcesDetail:
            return zh ? "搜索使用已有的本地对话内容。原生记录缺失或不完整时，部分对话可能无法找到；未提供标题的会话显示为“未命名会话”。"
                : "Search uses available local conversation text. Missing or incomplete native records can limit results. Conversations without a native title appear as Untitled conversation."
        case .otherServices:
            return zh ? "语音识别、语音指令理解和文字润色可能联网发送本次输入；你确认交接后，所选会话会发送给接收方 Agent。"
                : "Speech recognition, voice command interpretation, and text polishing may send your current input to online services. A selected conversation is sent to the receiving Agent only after you confirm a handoff."
        case .localSummary:
            return zh ? "会话整理与搜索都在本机处理，不会自动上传。随时可以关闭。"
                : "Conversations are organized and searched locally, without automatic uploads. You can turn this off anytime."
        case .allow:
            return zh ? "允许并开启" : "Allow and enable"
        case .notNow:
            return zh ? "暂不开启" : "Not now"
        }
    }
}
