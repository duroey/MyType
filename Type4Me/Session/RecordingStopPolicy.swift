import Foundation

/// Frozen end-of-recording behavior, independent of the shortcut and processing mode.
struct RecordingStopPolicy: Equatable, Sendable {
    let enabled: Bool
    let quietThreshold: Float?
    let allowsFalseStartCancellation: Bool
    let usesUncalibratedQuietFallback: Bool

    /// Resolves shared acoustic settings without reading preferences or touching capture devices.
    ///
    /// Args:
    ///   autoStopEnabled: Whether this capture is allowed to end automatically on silence.
    ///   acousticMode: Acoustic mode selected when capture starts.
    ///   calibratedQuietThreshold: Valid onset threshold for the currently selected microphone.
    ///   isAutomaticTrigger: Whether detected speech, rather than an explicit user action, started capture.
    /// Returns:
    ///   Explicit starts use a declared generic fallback when quiet calibration is unavailable;
    ///   automatic quiet starts still require a verified threshold.
    static func freeze(
        autoStopEnabled: Bool,
        acousticMode: FocusAcousticMode,
        calibratedQuietThreshold: Float?,
        isAutomaticTrigger: Bool
    ) -> Self {
        guard autoStopEnabled else {
            return Self(enabled: false, quietThreshold: nil, allowsFalseStartCancellation: false,
                        usesUncalibratedQuietFallback: false)
        }
        switch acousticMode {
        case .quiet:
            guard let threshold = calibratedQuietThreshold, threshold.isFinite, threshold > 0 else {
                return Self(enabled: !isAutomaticTrigger, quietThreshold: nil, allowsFalseStartCancellation: false,
                            usesUncalibratedQuietFallback: !isAutomaticTrigger)
            }
            return Self(enabled: true, quietThreshold: threshold, allowsFalseStartCancellation: false,
                        usesUncalibratedQuietFallback: false)
        case .noisy:
            return Self(
                enabled: true, quietThreshold: nil,
                allowsFalseStartCancellation: isAutomaticTrigger, usesUncalibratedQuietFallback: false
            )
        }
    }
}

/// Independent loudness and face-presence endpoints for one recording.
struct BufferedRecordingEndGate: Sendable {
    struct Configuration: Sendable {
        static let defaultNoisyThreshold: Float = 500
        static let defaultNoisyWindowFrames = 50
        static let maximumNoisyWindowFrames = 500

        let silenceSeconds: Double
        let noisyThreshold: Float
        let noisyWindowFrames: Int

        /// Freezes validated tuning without consulting mutable application preferences.
        ///
        /// Args:
        ///   silenceSeconds: Duration of each rolling endpoint window.
        ///   noisyThreshold: RMS threshold used by the legacy noisy algorithm.
        ///   noisyWindowFrames: Number of capture frames in its rolling RMS average.
        init(
            silenceSeconds: Double,
            noisyThreshold: Float,
            noisyWindowFrames: Int = Self.defaultNoisyWindowFrames
        ) {
            self.silenceSeconds = FocusAutoStopSilenceSetting.normalized(silenceSeconds)
            self.noisyThreshold = noisyThreshold.isFinite && noisyThreshold > 0
                ? noisyThreshold : Self.defaultNoisyThreshold
            self.noisyWindowFrames = min(
                max(noisyWindowFrames, 1), Self.maximumNoisyWindowFrames
            )
        }
    }

    private static let frameSeconds = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    private static let frameBytes = Int(AudioCaptureEngine.sampleRate * frameSeconds) * MemoryLayout<Int16>.size
    private let policy: RecordingStopPolicy
    private let configuration: Configuration
    let releaseThreshold: Float
    private var silenceWindow: RecordingEndWindow
    private var faceWindow: FaceAbsenceEndWindow
    private var pendingFrame = Data()
    private var noisyWindow: [Float] = []
    private var noisyWindowIndex = 0
    private var noisyWindowSum: Float = 0
    private var hadSpeech: Bool
    private var ended = false

    /// Whether the trigger, PCM frames, or ASR evidence established speech for this capture.
    ///
    /// Buffered audio owners use this evidence to retain quiet speech even when
    /// its normalized UI meter level never reaches the legacy speech threshold.
    var hasDetectedSpeech: Bool { hadSpeech }

    /// Frozen values for the stop-reason log, including the lower quiet-mode release threshold.
    var silenceDescription: String {
        "threshold=\(releaseThreshold) window=\(configuration.silenceSeconds)s requiredFraction=\(RecordingEndWindow.requiredFraction)"
    }

    /// Creates an end gate using the capture engine's mono PCM16 frame format.
    ///
    /// Args:
    ///   policy: Shared frozen recording policy.
    ///   configuration: Frozen silence duration and noisy-mode tuning.
    ///   hadSpeech: Whether the automatic trigger already established speech before this capture.
    init(
        policy: RecordingStopPolicy,
        configuration: Configuration,
        hadSpeech: Bool = false,
        startedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.policy = policy
        self.configuration = configuration
        self.hadSpeech = hadSpeech
        releaseThreshold = policy.quietThreshold.map { $0 * QuietWakeupConfiguration.releaseRatio }
            ?? configuration.noisyThreshold
        silenceWindow = RecordingEndWindow(seconds: configuration.silenceSeconds)
        faceWindow = FaceAbsenceEndWindow(seconds: configuration.silenceSeconds, startedAt: startedAt)
        pendingFrame.reserveCapacity(Self.frameBytes)
        noisyWindow.reserveCapacity(configuration.noisyWindowFrames)
    }

    /// Adds independent speech evidence, such as an actual change in the ASR transcript.
    ///
    /// ASR delivery time does not alter the coverage measured from audio and camera frames.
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
        guard rms.isFinite, rms >= 0 else { silenceWindow.reset(); return false }
        if !hadSpeech {
            let onsetLevel = policy.quietThreshold == nil ? noisyOnsetAverage(rms) : rms
            guard onsetLevel >= releaseThreshold else { return false }
            hadSpeech = true
        }
        ended = silenceWindow.append(matches: rms < releaseThreshold,
                                     microseconds: Int64(AudioCaptureEngine.frameDurationMs) * 1_000)
        return ended
    }

    mutating func consumeFace(present: Bool?, at time: TimeInterval, now: TimeInterval,
                              maximumAge: TimeInterval) -> Bool {
        guard policy.enabled, !ended else { return ended }
        ended = faceWindow.consume(present: present, at: time, now: now, maximumAge: maximumAge)
        return ended
    }

    private mutating func noisyOnsetAverage(_ rms: Float) -> Float {
        if noisyWindow.count < configuration.noisyWindowFrames {
            noisyWindow.append(rms)
            noisyWindowSum += rms
        } else {
            noisyWindowSum += rms - noisyWindow[noisyWindowIndex]
            noisyWindow[noisyWindowIndex] = rms
            noisyWindowIndex = (noisyWindowIndex + 1) % configuration.noisyWindowFrames
        }
        return noisyWindowSum / Float(noisyWindow.count)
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
