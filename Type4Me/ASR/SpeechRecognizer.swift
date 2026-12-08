import Foundation
@preconcurrency import AVFoundation
import Type4MeReviseCore

struct ASRRequestOptions: Sendable, Equatable {
    var enablePunc: Bool = true
    var hotwords: [String] = []
    var boostingTableID: String?
    var contextHistoryLength: Int = 20
    var bypassProxy: Bool = false
    /// When set, ASR clients connect to this URL instead of their default endpoint.
    var cloudProxyURL: String?
    var customURLSessionConfiguration: URLSessionConfiguration?
    var doubaoOfflineContext: DoubaoOfflineContext?

    var urlSessionConfiguration: URLSessionConfiguration {
        if let custom = customURLSessionConfiguration {
            return custom
        }
        let config = URLSessionConfiguration.default
        if bypassProxy {
            config.connectionProxyDictionary = [:]
        }
        return config
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.enablePunc == rhs.enablePunc
            && lhs.hotwords == rhs.hotwords
            && lhs.boostingTableID == rhs.boostingTableID
            && lhs.contextHistoryLength == rhs.contextHistoryLength
            && lhs.bypassProxy == rhs.bypassProxy
            && lhs.cloudProxyURL == rhs.cloudProxyURL
            && lhs.customURLSessionConfiguration === rhs.customURLSessionConfiguration
            && lhs.doubaoOfflineContext == rhs.doubaoOfflineContext
    }
}

enum ProxyBypassMode: String {
    case off, all, asr, llm

    static var current: ProxyBypassMode {
        ProxyBypassMode(rawValue: UserDefaults.standard.string(forKey: "tf_bypassProxy") ?? "off") ?? .off
    }

    var bypassASR: Bool { self == .all || self == .asr }
    var bypassLLM: Bool { self == .all || self == .llm }
}

struct RecognitionTranscript: Sendable, Equatable {
    let confirmedSegments: [String]
    let partialText: String
    let authoritativeText: String
    let isFinal: Bool
    /// Monotonic timestamp when the ASR client emitted this transcript.
    /// Used for pipeline latency diagnostics; excluded from Equatable.
    var emitTime: ContinuousClock.Instant = .now
    /// True only after the adapter has received the successful end of the complete audio session.
    var isSessionFinal: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.confirmedSegments == rhs.confirmedSegments
            && lhs.partialText == rhs.partialText
            && lhs.authoritativeText == rhs.authoritativeText
            && lhs.isFinal == rhs.isFinal
            && lhs.isSessionFinal == rhs.isSessionFinal
    }

    static let empty = RecognitionTranscript(
        confirmedSegments: [],
        partialText: "",
        authoritativeText: "",
        isFinal: false
    )

    var composedText: String {
        let pieces = confirmedSegments + (partialText.isEmpty ? [] : [partialText])
        return pieces.joined()
    }

    var displayText: String {
        authoritativeText.isEmpty ? composedText : authoritativeText
    }

    /// Normalizes a successful adapter-level terminal receipt for every recognition consumer.
    ///
    /// Returns:
    ///   The complete current text with no outstanding partial and an explicit session-final marker.
    ///   Callers must establish protocol success before invoking this method; socket closure alone
    ///   and a sentence-final result do not establish that all captured audio has been processed.
    func completingSession() -> Self {
        Self(
            confirmedSegments: displayText.isEmpty ? [] : [displayText], partialText: "",
            authoritativeText: displayText, isFinal: true, isSessionFinal: true
        )
    }
}

enum InjectionOutcome: Sendable, Equatable {
    case inserted
    /// Cmd+V was sent to an AX-opaque editor, but insertion cannot be proven.
    /// The dictated result intentionally remains in the clipboard.
    case pasteAttemptedClipboardRetained
    /// The full payload was dispatched; exact insertion remains unverified for editing/learning.
    case inputDispatched
    /// A write may have happened, but even complete dispatch could not be confirmed.
    case inputAttempted
    case copiedToClipboard
    /// The result was copied, but this process cannot inspect the destination for automatic input.
    case copiedToClipboardNeedsAccessibility
    case actionFailed(String)
    case notInserted
    case discarded

    var completionMessage: String { completionMessage(for: .current) }

    /// Renders the dispatch or recovery result in the language the surface is displaying.
    func completionMessage(for language: AppLanguage) -> String {
        let english = language == .en
        switch self {
        case .inserted, .inputDispatched:
            return english ? "Done" : "已完成"
        case .inputAttempted:
            return english ? "Input unconfirmed" : "输入未确认"
        case .pasteAttemptedClipboardRetained:
            return english ? "Paste sent" : "已发出粘贴"
        case .copiedToClipboard:
            return english ? "Copied" : "已复制"
        case .copiedToClipboardNeedsAccessibility:
            return english ? "Copied. Check text, then ⌘V; enable Accessibility" : "已复制，核对后按 ⌘V；请开启辅助功能"
        case .actionFailed(let message):
            return message
        case .notInserted:
            return english ? "No editable field found" : "未找到可输入的位置"
        case .discarded:
            return english ? "Cancelled" : "已取消"
        }
    }

    /// Warns about failed or incomplete dispatch, not an editor's lack of an exact receipt.
    var requiresAttention: Bool {
        switch self {
        case .inputAttempted, .notInserted, .actionFailed,
             .copiedToClipboard, .copiedToClipboardNeedsAccessibility: return true
        case .inserted, .inputDispatched, .pasteAttemptedClipboardRetained, .discarded: return false
        }
    }

    /// Automatic delivery can end the recording surface without a receipt banner.
    var hidesFloatingBarOnCompletion: Bool {
        switch self {
        case .inserted, .inputDispatched, .pasteAttemptedClipboardRetained: return true
        case .inputAttempted, .copiedToClipboard, .copiedToClipboardNeedsAccessibility,
             .actionFailed, .notInserted, .discarded: return false
        }
    }
}

enum RecognitionEvent: Sendable {
    case ready
    case transcript(RecognitionTranscript)
    case error(Error)
    case completed
    case processingResult(text: String)
    case processingLabelOverride(String)
    case recoveryStarted(text: String, message: String)
    case recoveryPrompt(text: String, message: String)
    case recoverySucceeded(text: String, message: String)
    case recoveryFailed(text: String, message: String)
    case recoveryInterrupted(text: String, message: String)
    case finalized(text: String, injection: InjectionOutcome, llmFailed: Bool,
                   failureReason: ProcessingFailureReason? = nil, wasCancelled: Bool = false)
    /// Mac Action mode: action result to surface in the floating bar with
    /// status-specific icon and color, holding for ~3 seconds.
    case macActionResult(message: String, status: MacActionResultStatus)
    case agentRoutingResult(AgentRouterResult)
    /// Selection ask mode: show a separate answer panel and stream Markdown into it.
    case selectionAskStarted(
        requestID: UUID,
        question: String,
        selectedText: String,
        contextWasTruncated: Bool
    )
    case selectionAskAnswerDelta(requestID: UUID, delta: String)
    case selectionAskAnswerCompleted(requestID: UUID)
    case selectionAskAnswerFailed(requestID: UUID, message: String)
    case reviseProcessing
    case reviseCompleted(text: String, message: String, undoTicketID: UUID?)
    case reviseFailed(ReviseFailure)
    case reviseCancelled
    case reviseUndone(text: String)
}

struct LLMConfig: Sendable {
    let apiKey: String
    let model: String
    let baseURL: String

    init(apiKey: String, model: String, baseURL: String = "") {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
    }
}

/// One recording's adapter contract; each instance owns its event stream and input lifecycle.
///
/// Realtime adapters publish replaceable captions and exactly one successful session-final
/// transcript after processing the complete input, including successful empty results.
/// Sentence-final text and `.completed` lifecycle events cannot substitute for that receipt.
/// Callers finish input with `endAudio`, then use the event receipt to establish result success.
protocol SpeechRecognizer: Sendable {
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws
    func sendAudio(_ data: Data) async throws
    func sendAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws
    /// Ends input; returning alone does not establish that all recognition results have arrived.
    func endAudio() async throws
    /// Releases this instance's native work before its managed shared-resource lease is returned.
    func disconnect() async
    var events: AsyncStream<RecognitionEvent> { get async }
}

extension SpeechRecognizer {
    func sendAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws {
        _ = buffer
    }
}
