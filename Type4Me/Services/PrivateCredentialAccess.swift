import Foundation

/// Recovery outcomes are separate from a provider's network or account errors.
enum PrivateCredentialAccessError: Error, Equatable, LocalizedError, Sendable {
    case authorizationCancelled
    case authorizationUnavailable
    case recordingBufferLimit

    var errorDescription: String? {
        switch self {
        case .authorizationCancelled:
            return L("已取消私密信息解锁。", "Private-data unlock was cancelled.")
        case .authorizationUnavailable:
            return L("私密信息尚未解锁，请在通用设置中重试。", "Private information is still locked. Retry in General Settings.")
        case .recordingBufferLimit:
            return L("等待解锁期间录音已达上限，请重新开始录音。", "Recording reached its limit while waiting for unlock. Start recording again.")
        }
    }
}

/// Semantic failure metadata keeps authorization feedback distinct and language-aware.
enum ProcessingFailureReason: Equatable, Sendable {
    case authorizationCancelled
    case privateDataLocked
    case privateDataUnavailable
    case credentialsMissing

    /// Renders only the known local failure, without interpreting remote provider errors.
    ///
    /// Args:
    ///   english: Language selected by the currently visible surface.
    /// Returns:
    ///   A short, localized prefix suitable for an output receipt.
    func title(english: Bool) -> String {
        switch self {
        case .authorizationCancelled: return english ? "Unlock cancelled" : "已取消解锁"
        case .privateDataLocked: return english ? "Private information is locked" : "私密信息未解锁"
        case .privateDataUnavailable: return english ? "Private information is unavailable" : "私密信息读取失败"
        case .credentialsMissing: return english ? "Model credentials are missing" : "未配置模型凭据"
        }
    }
}

/// Describes the actual output independently of why processing could not start.
struct ProcessingFailureFeedback: Equatable, Sendable {
    let reason: ProcessingFailureReason
    let outcome: InjectionOutcome

    /// Composes a receipt without claiming successful insertion from a dispatch attempt.
    ///
    /// Args:
    ///   english: Current display language, not a value captured when processing ended.
    /// Returns:
    ///   Localized failure and delivery status.
    func message(english: Bool) -> String {
        let suffix: String
        switch outcome {
        case .copiedToClipboard: suffix = english ? "raw text copied; check before pasting" : "原文已复制，核对后粘贴"
        case .copiedToClipboardNeedsAccessibility: suffix = english ? "raw text copied; enable Accessibility" : "原文已复制，请开启辅助功能"
        case .inserted: suffix = english ? "raw text output" : "已输出原文"
        case .inputDispatched: suffix = english ? "raw text sent" : "已发送原文"
        case .pasteAttemptedClipboardRetained: suffix = english ? "paste attempted; raw text kept in clipboard" : "已尝试输入，原文保留在剪贴板"
        case .inputAttempted: suffix = english ? "input unconfirmed; saved in history" : "输入未确认，已存历史"
        case .notInserted: suffix = english ? "no editable field found" : "未找到输入位置"
        case .discarded: return english ? "Cancelled" : "已取消"
        case .actionFailed(let message): return message
        }
        return reason.title(english: english) + (english ? "; " : "，") + suffix
    }
}
