import Foundation

/// Presentation of the specific archive selected by Sparkle, including a possible full fallback.
struct UpdateInfo: Equatable {
    let version: String
    let build: String
    let notes: String
    let isDelta: Bool
    let bytes: UInt64

    // The signed feed embeds both translations. Render using the current app language,
    // even if the user changed it after the scheduled check.
    func releaseNotes(language: AppLanguage) -> String {
        let parts = notes.components(separatedBy: "\n---\n")
        return (language == .en ? parts.last : parts.first)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func downloadTitle(language: AppLanguage) -> String {
        let title: String
        if isDelta {
            title = language == .zh ? "下载增量更新" : "Download Delta Update"
        } else {
            title = language == .zh ? "下载完整更新" : "Download Full Update"
        }
        guard bytes > 0 else { return title }
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        return "\(title) (\(size))"
    }
}

enum MyTypeUpdatePolicy {
    static let releases = URL(string: "https://github.com/duroey/MyType/releases")!

    static func feedURL(hasOfflineRuntime: Bool) -> URL {
        releases.appendingPathComponent("latest/download")
            .appendingPathComponent(hasOfflineRuntime ? "appcast-offline.xml" : "appcast.xml")
    }

    static func canRestart(phase: FloatingBarPhase, sessionIdle: Bool, hasFollowUp: Bool) -> Bool {
        guard sessionIdle, !hasFollowUp else { return false }
        switch phase {
        case .hidden, .focusWaiting, .done, .error: return true
        case .preparing, .recording, .processing, .recovering: return false
        }
    }
}
