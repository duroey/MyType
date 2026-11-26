import Foundation

/// The exact recognizer and request used during Focus wakeup, plus the serial
/// upload that must finish before the recording pipeline sends any live frames.
struct PreparedDoubaoFocusRecording: Sendable {
    let setup: BufferedASRSetup
    let target: ConcurrentRecordingTarget?
    let options: Task<ASRRequestOptions, Never>
    let client: ManagedSpeechRecognizer
    let waitingUpload: Task<Void, Error>

    func discard() {
        waitingUpload.cancel()
        options.cancel()
        Task { await client.disconnect() }
    }
}

/// Feeds the full offline graph while its own VAD waits for the first syllables.
@MainActor
final class DoubaoFocusCapture {
    let id: UUID
    let mode: ProcessingMode
    let firstFrameAt: TimeInterval
    private let frames: AsyncStream<Data>.Continuation
    private let prepared: PreparedDoubaoFocusRecording
    private var nextFrameAt: TimeInterval

    init(
        id: UUID, mode: ProcessingMode, setup: BufferedASRSetup,
        target: ConcurrentRecordingTarget?, firstFrameAt: TimeInterval,
        onVoiceActivity: @escaping @Sendable (DoubaoOfflineProtocol.VoiceActivity) -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.mode = mode
        self.firstFrameAt = firstFrameAt
        nextFrameAt = firstFrameAt
        let client = ManagedSpeechRecognizer(
            client: DoubaoOfflineASRClient(onVoiceActivity: onVoiceActivity),
            policy: setup.capabilities.sessionPolicy
        )
        let options = Task {
            guard mode.supportsOutputFormatting, let target else { return setup.options }
            return await target.doubaoOfflineOptions(from: setup.options)
        }
        // A cold or busy worker can lag temporarily, but a wakeup session must
        // never splice dropped audio into the middle of an accepted utterance.
        let (stream, frames) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(160))
        self.frames = frames
        let upload = Task.detached(priority: .userInitiated) {
            do {
                let request = await options.value
                try Task.checkCancellation()
                try await client.connect(config: setup.config, options: request)
                for await frame in stream {
                    try Task.checkCancellation()
                    try await client.sendAudio(frame)
                }
                try Task.checkCancellation()
            } catch {
                await client.disconnect()
                if !Task.isCancelled { await onFailure() }
                throw error
            }
        }
        prepared = PreparedDoubaoFocusRecording(
            setup: setup, target: target, options: options, client: client, waitingUpload: upload
        )
    }

    func append(_ frame: Data, startedAt: TimeInterval) -> Bool {
        // The native segment timestamps are relative to the submitted samples.
        // Reset rather than splice audio across a hardware interruption.
        guard abs(startedAt - nextFrameAt) <= 0.1,
              case .enqueued = frames.yield(frame) else { return false }
        nextFrameAt = startedAt + Double(frame.count) / (AudioCaptureEngine.sampleRate * 2)
        return true
    }

    func takeForRecording() -> PreparedDoubaoFocusRecording {
        frames.finish()
        return prepared
    }

    func cancel() {
        prepared.discard()
        frames.finish()
    }
}
