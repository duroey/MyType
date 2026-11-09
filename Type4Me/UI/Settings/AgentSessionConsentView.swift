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
        case inboxOnlySourcesDetail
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
            return zh ? "MyType 将整理这台 Mac 上 Codex 和 Claude 的会话，帮你找回之前的工作，并读取 Codex、Claude、Antigravity、WorkBuddy 的运行状态和可见助手回复，在消息队列中提醒。不会扫描整个磁盘。"
                : "MyType organizes Codex and Claude conversations on this Mac to help you find past work, and reads activity status and visible assistant replies from Codex, Claude, Antigravity, and WorkBuddy for inbox updates. It does not scan the whole disk."
        case .localProcessing:
            return zh ? "会话内容在本机整理、搜索和推荐，不会自动上传。可选的“按意思查找”也只在这台 Mac 上运行。"
                : "Your conversations are organized, searched, and suggested on this Mac, without automatic uploads. Optional search by meaning also runs locally."
        case .control:
            return zh ? "你可以随时在 Agent 中关闭。关闭后停止读取和更新，已整理的记录仍会保留在本机。"
                : "You can turn this off anytime in Agent. Reading and updates will stop; records already organized will remain on this Mac."
        case .sources:
            return zh ? "四家共用“整理本地会话”开关：Codex、Claude 用于会话搜索与消息提醒；Antigravity、WorkBuddy 用于消息提醒。"
                : "The Organize local conversations switch controls all four sources: Codex and Claude for search and inbox updates; Antigravity and WorkBuddy for inbox updates."
        case .inboxOnlySourcesDetail:
            return zh ? "Antigravity 和 WorkBuddy 的本地会话标题、助手回复和运行状态用于消息队列提醒，不会加入历史搜索。"
                : "Local conversation titles, assistant replies, and activity status from Antigravity and WorkBuddy are used for inbox updates. These conversations are not added to history search."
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
