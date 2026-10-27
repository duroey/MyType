import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Speech
import os

enum AppleASRError: Error, LocalizedError {
    case invalidConfig
    case permissionDenied
    case recognizerUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidConfig:
            return L("Apple 语音识别配置无效", "Apple ASR requires AppleASRConfig")
        case .permissionDenied:
            return L("未授予语音识别权限", "Speech recognition permission not granted")
        case .recognizerUnavailable:
            return L("Apple 语音识别当前不可用", "Apple speech recognition is currently unavailable")
        }
    }
}

/// Bounds SDK completion waits without leaving an uncancellable task-group child behind.
actor AppleASRCompletionGate {
    private var completed = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]

    /// Waits for native completion, cancellation, or this caller's own deadline.
    ///
    /// Args:
    ///   timeout: Maximum duration for this wait; no speech SDK or microphone is accessed.
    /// Returns:
    ///   True only when completion was reported, false on cancellation or timeout.
    func wait(timeout: Duration) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            if completed { return true }
            return await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                waiters[id] = continuation
                deadlines[id] = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.resolve(id: id, value: false)
                }
            }
        } onCancel: {
            Task { await self.resolve(id: id, value: false) }
        }
    }

    /// Releases all current waiters and remembers completion for callers arriving later.
    func finish() {
        completed = true
        for id in Array(waiters.keys) { resolve(id: id, value: true) }
    }

    /// Resolves only the matching caller and cancels its now-unnecessary deadline.
    ///
    /// Args:
    ///   id: Identity assigned to this completion wait.
    ///   value: Native completion evidence, or false for cancellation and expiry.
    private func resolve(id: UUID, value: Bool) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        deadlines.removeValue(forKey: id)?.cancel()
        continuation.resume(returning: value)
    }
}

actor AppleASRClient: SpeechRecognizer {

    private let logger = Logger(subsystem: "com.mytype.asr", category: "AppleASRClient")
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var eventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var _events: AsyncStream<RecognitionEvent>?
    private var latestTranscript = ""
    private var didFinishStream = false
    private var completionGate = AppleASRCompletionGate()
    private var didLogInputBuffer = false

    var events: AsyncStream<RecognitionEvent> {
        if let existing = _events { return existing }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        _events = stream
        eventContinuation = continuation
        return stream
    }

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        guard let config = config as? AppleASRConfig else {
            throw AppleASRError.invalidConfig
        }
        _ = options

        let hasPermission: Bool
        if PermissionManager.hasSpeechRecognitionPermission {
            hasPermission = true
        } else {
            hasPermission = await PermissionManager.requestSpeechRecognitionPermission()
        }
        guard hasPermission else {
            throw AppleASRError.permissionDenied
        }

        let locale = Self.preferredLocale(for: config)
        logger.info("Apple ASR connect locale=\(locale.identifier, privacy: .public)")

        let recognizerState = await MainActor.run { () -> (SFSpeechRecognizer, SFSpeechAudioBufferRecognitionRequest)? in
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
                return nil
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = false
            return (recognizer, request)
        }

        guard let (recognizer, request) = recognizerState else {
            throw AppleASRError.recognizerUnavailable
        }

        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        _events = stream
        eventContinuation = continuation
        latestTranscript = ""
        didFinishStream = false
        completionGate = AppleASRCompletionGate()
        didLogInputBuffer = false
        self.recognizer = recognizer
        self.recognitionRequest = request
        self.recognitionTask = await MainActor.run {
            recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }
                Task { await self.handleRecognitionCallback(result: result, error: error) }
            }
        }

        continuation.yield(.ready)
    }

    func sendAudio(_ data: Data) async throws {
        _ = data
    }

    func sendAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws {
        if !didLogInputBuffer {
            didLogInputBuffer = true
            logger.info(
                "append first buffer sr=\(buffer.format.sampleRate, privacy: .public) ch=\(buffer.format.channelCount, privacy: .public) frames=\(buffer.frameLength, privacy: .public)"
            )
        }
        let request = recognitionRequest
        await MainActor.run {
            request?.append(buffer)
        }
    }

    func endAudio() async throws {
        logger.info("Apple ASR endAudio")
        let request = recognitionRequest
        let gate = completionGate
        await MainActor.run {
            request?.endAudio()
        }

        let completed = await gate.wait(timeout: .seconds(5))

        if !completed {
            logger.error("Apple ASR endAudio timeout, using fallback transcript")
            finishStream(emitFallbackFinal: true, error: nil)
        }
    }

    func disconnect() async {
        let task = recognitionTask
        await MainActor.run {
            task?.cancel()
        }
        recognitionTask = nil
        recognitionRequest = nil
        recognizer = nil
        finishStream(emitFallbackFinal: false, error: nil)
        eventContinuation = nil
        _events = nil
        latestTranscript = ""
        didFinishStream = false
    }

    private func handleRecognitionCallback(result: SFSpeechRecognitionResult?, error: Error?) {
        if let result {
            let text = result.bestTranscription.formattedString
                .trimmingCharacters(in: .whitespacesAndNewlines)

            logger.info("Apple ASR callback final=\(result.isFinal, privacy: .public) chars=\(text.count, privacy: .public)")

            if !text.isEmpty {
                latestTranscript = text
                eventContinuation?.yield(Self.makeTranscript(
                    text: text, isFinal: result.isFinal, sessionConfirmed: result.isFinal && error == nil
                ))
            } else if result.isFinal, error == nil, latestTranscript.isEmpty {
                eventContinuation?.yield(.transcript(RecognitionTranscript.empty.completingSession()))
            }

            if result.isFinal {
                finishStream(emitFallbackFinal: false, error: error)
                return
            }
        }

        if let error {
            logger.error("Apple ASR callback error: \(String(describing: error), privacy: .public)")
            finishStream(emitFallbackFinal: true, error: error)
        }
    }

    private func finishStream(emitFallbackFinal: Bool, error: Error?) {
        guard !didFinishStream else { return }
        didFinishStream = true

        if emitFallbackFinal, !latestTranscript.isEmpty {
            eventContinuation?.yield(Self.makeTranscript(text: latestTranscript, isFinal: true))
        }

        if let error {
            eventContinuation?.yield(.error(error))
        }

        eventContinuation?.yield(.completed)
        eventContinuation?.finish()
        let gate = completionGate
        Task { await gate.finish() }
    }

    static func preferredLocale(for config: AppleASRConfig) -> Locale {
        Locale(identifier: config.localeIdentifier)
    }

    /// Builds text updates without upgrading timeout or error fallbacks to native completion.
    ///
    /// Args:
    ///   text: The latest SDK transcript or fallback text.
    ///   isFinal: Whether the displayed text is finalized.
    ///   sessionConfirmed: True only for a successful SDK final result.
    /// Returns:
    ///   A transcript event with explicit recording completion only when proven.
    private static func makeTranscript(
        text: String, isFinal: Bool, sessionConfirmed: Bool = false
    ) -> RecognitionEvent {
        let transcript = RecognitionTranscript(
            confirmedSegments: isFinal ? [text] : [],
            partialText: isFinal ? "" : text,
            authoritativeText: isFinal ? text : "",
            isFinal: isFinal
        )
        return .transcript(sessionConfirmed ? transcript.completingSession() : transcript)
    }
}
