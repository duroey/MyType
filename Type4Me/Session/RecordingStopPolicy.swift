import Foundation

/// Frozen end-of-recording behavior, independent of the shortcut and processing mode.
struct RecordingStopPolicy: Equatable, Sendable {
    let enabled: Bool
    let allowsFalseStartCancellation: Bool

    static func freeze(autoStopEnabled: Bool, isAutomaticTrigger: Bool) -> Self {
        Self(enabled: autoStopEnabled, allowsFalseStartCancellation: autoStopEnabled && isAutomaticTrigger)
    }
}

/// Frames a recording's PCM for the shared rolling silence rule.
struct BufferedRecordingEndGate: Sendable {
    struct Configuration: Sendable {
        static let defaultThreshold: Float = 500
        static let defaultSpeechWindowFrames = 50
        static let maximumSpeechWindowFrames = 500

        let threshold: Float
        let speechWindowFrames: Int

        /// Freezes validated tuning without consulting mutable application preferences.
        ///
        /// Args:
        ///   threshold: RMS threshold used to detect speech and silence.
        ///   speechWindowFrames: Number of capture frames in its rolling RMS average.
        init(
            threshold: Float,
            speechWindowFrames: Int = Self.defaultSpeechWindowFrames
        ) {
            self.threshold = threshold.isFinite && threshold > 0
                ? threshold : Self.defaultThreshold
            self.speechWindowFrames = min(
                max(speechWindowFrames, 1), Self.maximumSpeechWindowFrames
            )
        }
    }

    private static let frameSeconds = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    private static let frameBytes = Int(AudioCaptureEngine.sampleRate * frameSeconds) * MemoryLayout<Int16>.size
    private let policy: RecordingStopPolicy
    private let configuration: Configuration
    let releaseThreshold: Float
    private var silenceWindow: FocusWindowSilence
    private var pendingFrame = Data()
    private var speechWindow: [Float] = []
    private var speechWindowIndex = 0
    private var speechWindowSum: Float = 0
    private var hadSpeech: Bool
    private var ended = false

    /// Whether the trigger, PCM frames, or ASR evidence established speech for this capture.
    ///
    /// Buffered audio owners use this evidence to retain quiet speech even when
    /// its normalized UI meter level never reaches the legacy speech threshold.
    var hasDetectedSpeech: Bool { hadSpeech }

    /// Frozen values for the stop-reason log, including the effective threshold.
    var silenceDescription: String {
        "threshold=\(releaseThreshold) window=\(FocusSpeechWindow.duration)s"
    }

    /// Creates an end gate using the capture engine's mono PCM16 frame format.
    ///
    /// Args:
    ///   policy: Shared frozen recording policy.
    ///   configuration: Frozen acoustic tuning.
    ///   hadSpeech: Whether the automatic trigger already established speech before this capture.
    init(
        policy: RecordingStopPolicy,
        configuration: Configuration,
        hadSpeech: Bool = false
    ) {
        self.policy = policy
        self.configuration = configuration
        self.hadSpeech = hadSpeech
        releaseThreshold = configuration.threshold
        silenceWindow = FocusWindowSilence(threshold: releaseThreshold)
        pendingFrame.reserveCapacity(Self.frameBytes)
        speechWindow.reserveCapacity(configuration.speechWindowFrames)
    }

    /// Adds independent speech evidence, such as an actual change in the ASR transcript.
    ///
    /// ASR delivery time does not alter the silence votes from captured audio frames.
    mutating func markSpeech() {
        guard !ended else { return }
        hadSpeech = true
    }

    /// Consumes any number of PCM bytes while retaining at most one incomplete frame.
    ///
    /// Args:
    ///   pcm: Little-endian mono PCM16 bytes; chunk and sample boundaries may be split.
    /// Returns:
    ///   True once an endpoint has been reached for this capture.
    mutating func consume(_ pcm: Data) -> Bool {
        guard policy.enabled, !ended else { return ended }
        var offset = pcm.startIndex
        while offset < pcm.endIndex {
            let count = min(Self.frameBytes - pendingFrame.count, pcm.endIndex - offset)
            pendingFrame.append(pcm[offset..<(offset + count)])
            offset += count
            guard pendingFrame.count == Self.frameBytes else { continue }
            let rms = Self.rms16(pendingFrame)
            pendingFrame.removeAll(keepingCapacity: true)
            if consumeFrame(rms) { return true }
        }
        return false
    }

    /// Counts each original 20 ms RMS reading once in the silence window.
    mutating func consumeFrame(_ rms: Float) -> Bool {
        guard policy.enabled, !ended else { return ended }
        guard rms.isFinite, rms >= 0 else {
            silenceWindow.reset()
            return false
        }
        if !hadSpeech {
            guard onsetAverage(rms) >= releaseThreshold else { return false }
            hadSpeech = true
        }
        ended = silenceWindow.consume(rms)
        return ended
    }

    private mutating func onsetAverage(_ rms: Float) -> Float {
        if speechWindow.count < configuration.speechWindowFrames {
            speechWindow.append(rms)
            speechWindowSum += rms
        } else {
            speechWindowSum += rms - speechWindow[speechWindowIndex]
            speechWindow[speechWindowIndex] = rms
            speechWindowIndex = (speechWindowIndex + 1) % configuration.speechWindowFrames
        }
        return speechWindowSum / Float(speechWindow.count)
    }

    /// Decodes PCM16 without assuming Data storage alignment or native byte order.
    ///
    /// Args:
    ///   frame: One complete, sample-aligned PCM16 frame.
    /// Returns:
    ///   Root mean square sample amplitude.
    private static func rms16(_ frame: Data) -> Float {
        frame.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let samples = bytes.count / MemoryLayout<Int16>.size
            var squares: Float = 0
            for index in 0..<samples {
                let low = UInt16(bytes[index * MemoryLayout<Int16>.size])
                let high = UInt16(bytes[index * MemoryLayout<Int16>.size + 1]) << 8
                let sample = Float(Int16(bitPattern: low | high))
                squares += sample * sample
            }
            return sqrt(squares / Float(samples))
        }
    }
}
