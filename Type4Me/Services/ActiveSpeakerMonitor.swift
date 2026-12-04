import CoreML
import Foundation

/// A small face crop kept only in the bounded audiovisual inference window.
struct ActiveSpeakerVideoFrame: Sendable {
    static let side = 112
    let timestamp: TimeInterval
    let grayscale: [UInt8]
    let sourceEpoch: Int
}

/// Model evidence and bounded capture context.
enum ActiveSpeakerTiming {
    static let modelWindow = ActiveSpeakerWindow.responsive
    // Even at 20 fps a model window (519 ms), permitted capture lag (450 ms)
    // and one PCM packet (20 ms) fit within the same second of audio and video.
    static let maximumContextDuration: TimeInterval = 1
    static let pendingUtteranceDuration: TimeInterval = 1.8
    static let packetDuration = Double(AudioCaptureEngine.frameDurationMs) / 1000
    static let audioContinuityTolerance = 0.003
    static let videoMatchTolerance = 0.026
    static let maximumCaptureAge = 0.45
    static let startupReadinessFrames = 4
    static let maximumVideoGap = 0.12
    static let inferenceInterval = 0.10
    static let diagnosticInterval = 5.0
    static let audioLeadIn = 0.35
    static let minimumInferenceRMS = 60.0
    static let minimumInferenceEnergyFrames = 3
    static let maximumVideoFrames = 128
    static let minimumPreRollFrames = Int(ceil(pendingUtteranceDuration / packetDuration))
    /// Keep one model window plus a camera tick and a PCM packet. The faster input
    /// covers any extra distance back to its partner or a click awaiting focus.
    static func contextDuration(for timing: ActiveSpeakerInputTiming, newest: TimeInterval,
                                otherStream: TimeInterval?, click: TimeInterval? = nil) -> TimeInterval {
        let window = Double(timing.sampleCount(for: modelWindow)) / Double(ActiveSpeakerMFCC.sampleRate)
        let regular = ceil((window + timing.videoFrameInterval + packetDuration) / packetDuration) * packetDuration
        let alignedEnd = min(newest, otherStream ?? newest, click ?? newest)
        return min(maximumContextDuration, regular + (newest - alignedEnd))
    }
    static let minimumTrackOverlap = 0.5
    static let faceCropSideFraction = 0.7
    static let faceCropDownwardFraction = 0.2
    static let paddingGray: UInt8 = 110
    static let videoSelection = ActiveSpeakerInputSelection.VideoConfiguration(
        frameCount: modelWindow.rawValue,
        frameInterval: ActiveSpeakerPrediction.frameInterval,
        maximumDeviation: videoMatchTolerance,
        maximumBufferedFrames: maximumVideoFrames
    )
    /// Keeps the same energy evidence while bounding the source-specific PCM window.
    ///
    /// Args:
    ///   inputTiming: Cadence frozen for the actual camera source.
    /// Returns:
    ///   The existing 20 ms energy policy with only its maximum sample count adjusted.
    static func energySelection(for inputTiming: ActiveSpeakerInputTiming,
                                minimumRMS: Double = minimumInferenceRMS) -> ActiveSpeakerInputSelection.EnergyConfiguration {
        .init(frameSampleCount: AudioCaptureEngine.samplesPerFrame,
              minimumConsecutiveFrames: minimumInferenceEnergyFrames,
              minimumFrameRMS: minimumRMS,
              maximumSamples: inputTiming.sampleCount(for: modelWindow))
    }
}

/// The bounded model worker boundary; tests supply scalar fixtures without loading Core ML.
protocol ActiveSpeakerPredicting: Sendable {
    /// Prepares inference resources and reports availability without creating capture devices.
    ///
    /// Args:
    ///   completion: Availability callback delivered once resource preparation finishes.
    func load(completion: @escaping @Sendable (Bool) -> Void)

    /// Scores one immutable source window without changing its PCM or timestamp metadata.
    ///
    /// Args:
    ///   samples: Original contiguous mono PCM16 window.
    ///   faces: Ordered distinct real face crops.
    ///   startedAt: First model-frame uptime.
    ///   captureFrameInterval: Model interval projected by this window's clock snapshot.
    ///   sourceEpoch: Source generation retained through asynchronous completion.
    ///   inputTiming: Feature cadence frozen before dispatch.
    ///   completion: Scalar probabilities or an explicit inference failure.
    func predict(samples: [Int16], faces: [[UInt8]], startedAt: TimeInterval,
                 captureFrameInterval: TimeInterval, sourceEpoch: Int, inputTiming: ActiveSpeakerInputTiming,
                 completion: @escaping @Sendable (Result<ActiveSpeakerPrediction, Error>) -> Void)
}

/// Owns local, synchronized face/audio inference without creating either capture device.
@MainActor
final class ActiveSpeakerMonitor {
    /// Bounded diagnostic categories never include device IDs, media or facial measurements.
    enum SourceResetReason: String, CaseIterable {
        case lifecycle, external, audioFrame, audioTime, audioContinuity
        case videoFrame, videoTrack, videoContinuity, faceFrameUnavailable, visualAnalysis
        case cameraUnavailable, cameraSource, modelFailure
    }
    var onAvailabilityChange: ((Bool) -> Void)?
    var onSpeakingPrediction: (() -> Void)?
    weak var standbyAudio: FocusStandbyAudio?
    private(set) var availability: Bool?
    private(set) var sourceGeneration = 0
    private(set) var evidenceNotBefore: TimeInterval = 0
    var authorizationEpoch: Int { gate.authorizationEpoch }
    private let worker: any ActiveSpeakerPredicting
    private let uptime: () -> TimeInterval
    private let ownerMouthEvidence: (TimeInterval) -> LookToSpeakMouthEvidence?
    private(set) var inputTiming = ActiveSpeakerInputTiming.standard25
    private var startupFrameInterval: TimeInterval?
    private var cameraDeviceID: String?
    private var gate = ActiveSpeakerEvidenceGate(expectedWindow: ActiveSpeakerTiming.modelWindow)
    private var running = false
    private var scoringEnabled = true
    private var predictingGeneration: Int?
    private var lastPredictionRequest: TimeInterval = 0
    private var audio: [Int16] = []
    private(set) var inferenceRMS = ActiveSpeakerTiming.minimumInferenceRMS
    private var audioWindowEnergy: (sourceEnd: TimeInterval, hasEnergy: Bool)?
    private var lastSubmittedAudioEnd: TimeInterval?
    private var readinessChecks = 0
    private var readyChecks = 0
    private var audioSourceEnd: TimeInterval?
    private var audioClockSnapshot: AudioCaptureClockSnapshot?
    private var audioClockEpoch = AudioCaptureClockEpochTracker()
    private(set) var evidenceClockSnapshot: AudioCaptureClockSnapshot?
    private(set) var evidenceInputTiming: ActiveSpeakerInputTiming?
    private var video: [ActiveSpeakerVideoFrame] = []
    private var videoInputReadiness = ActiveSpeakerInputSelection.VideoReadiness()
    private var cameraEpoch: Int?
    private var missingVideoWindows = 0
    private var sourceResets = 0
    private var sourceResetReasons: [SourceResetReason: Int] = [:]
    private var completedPredictions = 0
    private var lastInferenceMilliseconds = 0
    private var lastDiagnosticAt: TimeInterval = 0
    private var receivedAudioFrames = 0
    private var unknownAudioTimes = 0
    private var staleAudioFrames = 0
    private var futureAudioFrames = 0
    private var receivedVideoFrames = 0
    private var quietAudioWindows = 0
    private var noMouthChecks = 0

    /// Creates the production serial model worker without opening either capture device.
    convenience init(ownerMouthEvidence: @escaping (TimeInterval) -> LookToSpeakMouthEvidence?) {
        self.init(worker: ActiveSpeakerModelWorker(), uptime: { ProcessInfo.processInfo.systemUptime },
                  ownerMouthEvidence: ownerMouthEvidence)
    }

    /// Injects a bounded inference worker and clock for deterministic lifecycle verification.
    ///
    /// Args:
    ///   worker: Production-compatible prediction boundary; fixtures need no model or hardware.
    ///   uptime: Monotonic time source shared by synthetic captures and completion callbacks.
    ///   ownerMouthEvidence: Latest measured lip movement on the verified camera track.
    init(worker: any ActiveSpeakerPredicting, uptime: @escaping () -> TimeInterval,
         ownerMouthEvidence: @escaping (TimeInterval) -> LookToSpeakMouthEvidence?) {
        self.worker = worker
        self.uptime = uptime
        self.ownerMouthEvidence = ownerMouthEvidence
    }

    /// Freezes the actual selected camera's cadence before accepting its first frame.
    ///
    /// Args:
    ///   deviceID: Stable identity of the device that successfully started capture.
    ///   inputTiming: Explicit model profile; never inferred from recent callback arrival rates.
    func configureInput(deviceID: String, inputTiming: ActiveSpeakerInputTiming, captureFrameInterval: TimeInterval? = nil) {
        let sourceChanged = cameraDeviceID != deviceID || self.inputTiming != inputTiming
        cameraDeviceID = deviceID
        self.inputTiming = inputTiming
        updateCaptureFrameInterval(captureFrameInterval)
        if sourceChanged { invalidateSource(reason: .cameraSource) }
    }

    /// A live rate change on the same camera only changes the optional four-frame readiness grid.
    /// Stored crops, PCM, and model inference keep their original capture timestamps.
    func updateCaptureFrameInterval(_ interval: TimeInterval?) {
        startupFrameInterval = interval.flatMap {
            $0.isFinite && $0 > 0 && $0 < inputTiming.videoFrameInterval ? $0 : nil
        }
    }

    /// Checks video readiness without requiring speech energy or running the model.
    ///
    /// Args:
    ///   now: Current monotonic uptime shared with capture timestamps.
    /// Returns:
    ///   Whether the current microphone and owner crops supply fresh synchronized input.
    @discardableResult
    func hasUsableVideoInput(now: TimeInterval) -> Bool {
        guard running, availability == true else { return false }
        readinessChecks += 1
        // Check live capture in parallel with gaze voting while the first full model input fills.
        // Once both streams span a model window, only a full match can renew readiness.
        let fullSamples = inputTiming.sampleCount(for: ActiveSpeakerTiming.modelWindow)
        let captureSpan = (video.last?.timestamp ?? 0) - (video.first?.timestamp ?? 0)
        let fullSpan = audioClockSnapshot?.uptimeDuration(Double(fullSamples) / Double(ActiveSpeakerMFCC.sampleRate))
        let hasFullSpan = audio.count >= fullSamples && fullSpan.map { captureSpan >= $0 } == true
        let count = hasFullSpan ? ActiveSpeakerTiming.modelWindow.rawValue : ActiveSpeakerTiming.startupReadinessFrames
        // Use the faster negotiated cadence only when four actual crops and matching
        // PCM are present. Dropped frames can still satisfy the ordinary model grid.
        if hasFullSpan || startupFrameInterval == nil
            || !observeVideoWindow(now: now, frameCount: count, frameInterval: startupFrameInterval) {
            observeVideoWindow(now: now, frameCount: count)
        }
        let ready = hasRecentUsableInput(now: now)
        if ready { readyChecks += 1 }
        return ready
    }

    @discardableResult
    private func observeVideoWindow(now: TimeInterval, frameCount: Int, frameInterval: TimeInterval? = nil) -> Bool {
        guard let window = synchronizedWindow(now: now, frameCount: frameCount, frameInterval: frameInterval),
              ActiveSpeakerInputSelection.hasRecentVideoWindow(
                timestamps: video.map(\.timestamp), windowStartedAt: window.startedAt, now: now,
                maximumAge: ActiveSpeakerTiming.maximumCaptureAge, configuration: window.selection
              ) else { return false }
        videoInputReadiness.observeWindow(endedAt: window.endedAt, now: now,
                                         maximumAge: ActiveSpeakerTiming.maximumCaptureAge)
        return true
    }

    func hasRecentUsableInput(now: TimeInterval) -> Bool {
        running && availability == true
            && videoInputReadiness.isReady(now: now, maximumAge: ActiveSpeakerTiming.maximumCaptureAge)
    }

    /// Starts a fresh capture generation and loads only the bundled local model.
    func start() {
        guard !running else { return }
        running = true
        scoringEnabled = true
        audioClockEpoch = AudioCaptureClockEpochTracker()
        invalidateSource(reason: .lifecycle)
        worker.load { [weak self] available in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.availability = available
                self.onAvailabilityChange?(available)
            }
        }
    }

    /// Releases all retained media and rejects in-flight results from the old capture.
    func stop() {
        running = false
        invalidateSource(reason: .lifecycle)
    }

    /// Keeps bounded context while a claimed recording owns its original destination.
    func didClaimUtterance() { scoringEnabled = false }

    /// A new microphone lease must supply its own PCM and synchronized input.
    /// Fresh camera crops can continue to accumulate on the same owner track.
    func enterCameraStandby() {
        prepareForNextUtterance()
        scoringEnabled = false
        clearAudioInput()
        audioClockEpoch = AudioCaptureClockEpochTracker()
        videoInputReadiness = ActiveSpeakerInputSelection.VideoReadiness()
    }

    /// Re-arms with fresh evidence while retaining the warm model context.
    func prepareForNextUtterance(notBefore: TimeInterval? = nil) {
        sourceGeneration &+= 1
        let now = uptime()
        evidenceNotBefore = max(evidenceNotBefore, min(notBefore ?? now, now))
        gate.reset(notBefore: evidenceNotBefore)
        evidenceClockSnapshot = nil
        evidenceInputTiming = nil
        scoringEnabled = true
    }

    /// Revokes source ownership after a device, track, timestamp or capture discontinuity.
    ///
    /// Args:
    ///   reason: Fixed diagnostic category without source media or identifying details.
    func invalidateSource(reason: SourceResetReason = .external) {
        // No owner track exists before its first crop or after a loss already revoked it.
        // Repeated missing images must not discard the microphone's new capture on every callback.
        if reason == .faceFrameUnavailable, cameraEpoch == nil { return }
        sourceGeneration &+= 1
        sourceResets += 1
        sourceResetReasons[reason, default: 0] += 1
        evidenceNotBefore = uptime()
        gate.reset(notBefore: evidenceNotBefore)
        // An old result loses authorization immediately. Keep its worker slot
        // occupied until completion so repeated source resets cannot queue work.
        clearAudioInput()
        evidenceClockSnapshot = nil
        evidenceInputTiming = nil
        video.removeAll(keepingCapacity: true)
        videoInputReadiness = ActiveSpeakerInputSelection.VideoReadiness()
        cameraEpoch = nil
        lastPredictionRequest = 0
        logDiagnosticsIfNeeded(now: uptime())
    }

    private func clearAudioInput() {
        audio.removeAll(keepingCapacity: true)
        audioWindowEnergy = nil
        lastSubmittedAudioEnd = nil
        audioSourceEnd = nil
        audioClockSnapshot = nil
    }

    /// Appends actual mono PCM16 capture using its first-sample uptime.
    ///
    /// Args:
    ///   data: Existing 16 kHz PCM16 bytes from the shared monitor, never another microphone.
    ///   timing: Source PTS and capture-time correlation, preserved through actor delivery.
    func consumeAudio(_ data: Data, timing: CapturedAudioFrameTiming?, quietThreshold: Float? = nil,
                      precedingStandbyFrames: ArraySlice<FocusStandbyAudio.Frame> = []) {
        guard running else { return }
        receivedAudioFrames += 1
        let now = uptime()
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            invalidateSource(reason: .audioFrame)
            return
        }
        let startedAt = timing?.capturedAt ?? .nan
        guard fresh(startedAt, now: now), let timing else {
            if !startedAt.isFinite || startedAt < 0 { unknownAudioTimes += 1 }
            else if startedAt > now { futureAudioFrames += 1 }
            else { staleAudioFrames += 1 }
            invalidateSource(reason: .audioTime)
            return
        }
        // The inexpensive prescreen must also admit soft speech allowed by quiet mode.
        let defaultFloor = ActiveSpeakerTiming.minimumInferenceRMS
        let floor = min(defaultFloor, quietThreshold.map(Double.init) ?? defaultFloor)
        if inferenceRMS != floor {
            inferenceRMS = floor
            audioWindowEnergy = nil
        }
        switch audioClockEpoch.observe(timing.clock.id) {
        case .obsolete:
            invalidateSource(reason: .audioTime)
            return
        case .changed:
            invalidateSource(reason: .audioContinuity)
        case .initial, .unchanged:
            break
        }
        let firstPTS = precedingStandbyFrames.first?.timing.sourceStartedAt ?? timing.sourceStartedAt
        if let audioSourceEnd,
           abs(firstPTS - audioSourceEnd) > ActiveSpeakerTiming.audioContinuityTolerance {
            invalidateSource(reason: .audioContinuity)
        }
        // The ring has already verified the clock and continuity of these packets. Use the
        // fresh tail's original clock for the whole model window and schedule just once.
        for frame in precedingStandbyFrames { appendPCM(frame.data) }
        appendPCM(data)
        let sampleCount = data.count / MemoryLayout<Int16>.size
        self.audioSourceEnd = timing.sourceStartedAt + Double(sampleCount) / Double(ActiveSpeakerMFCC.sampleRate)
        audioClockSnapshot = timing.clock
        let duration = precedingStandbyFrames.isEmpty
            ? ActiveSpeakerTiming.contextDuration(for: inputTiming, newest: startedAt, otherStream: video.last?.timestamp)
            : ActiveSpeakerTiming.maximumContextDuration
        let limit = Int(ceil(duration * Double(ActiveSpeakerMFCC.sampleRate)))
        if audio.count > limit {
            audio.removeFirst(audio.count - limit)
        }
        schedulePrediction(now: now)
    }

    private func appendPCM(_ data: Data) {
        data.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count, by: MemoryLayout<Int16>.size) {
                audio.append(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            }
        }
    }

    /// Appends a real face crop and revokes old audio whenever the visible source changes.
    ///
    /// Args:
    ///   frame: Same-track grayscale crop carrying its actual video capture uptime.
    func consumeVideo(_ frame: ActiveSpeakerVideoFrame) {
        guard running else { return }
        receivedVideoFrames += 1
        let now = uptime()
        guard frame.grayscale.count == ActiveSpeakerVideoFrame.side * ActiveSpeakerVideoFrame.side,
              fresh(frame.timestamp, now: now), frame.sourceEpoch >= 0 else {
            invalidateSource(reason: .videoFrame)
            return
        }
        if cameraEpoch.map({ $0 != frame.sourceEpoch }) ?? false {
            invalidateSource(reason: .videoTrack)
        }
        cameraEpoch = frame.sourceEpoch
        if let previous = video.last,
           frame.timestamp <= previous.timestamp
            || frame.timestamp - previous.timestamp > ActiveSpeakerTiming.maximumVideoGap {
            invalidateSource(reason: .videoContinuity)
            cameraEpoch = frame.sourceEpoch
        }
        video.append(frame)
        let audioTail = audioSourceEnd.flatMap { audioClockSnapshot?.uptime(for: $0) }
        let standbyDuration = scoringEnabled ? nil : standbyAudio?.observeVideo(at: frame.timestamp, inputTiming: inputTiming)
        let duration = standbyDuration ?? ActiveSpeakerTiming.contextDuration(
            for: inputTiming, newest: frame.timestamp, otherStream: audioTail)
        video.removeAll { frame.timestamp - $0.timestamp > duration }
        if video.count > ActiveSpeakerTiming.maximumVideoFrames {
            // Very fast cameras can fill the bounded buffer within a single model
            // window. Thin its older frames while keeping the newest startup crops.
            let span = frame.timestamp - video[0].timestamp
            let modelSpan = Double(ActiveSpeakerTiming.modelWindow.rawValue) * inputTiming.videoFrameInterval
            let history = 1..<(video.count - ActiveSpeakerTiming.startupReadinessFrames)
            if span < modelSpan + ActiveSpeakerTiming.maximumCaptureAge,
               let redundant = history.first(where: {
                   video[$0 + 1].timestamp - video[$0 - 1].timestamp < inputTiming.videoFrameInterval
               }) {
                video.remove(at: redundant)
            } else {
                video.removeFirst()
            }
        }
        schedulePrediction(now: now)
    }

    func hasFreshOwnerCrop(now: TimeInterval) -> Bool {
        running && video.last.map { fresh($0.timestamp, now: now) } == true
    }

    /// Checks source continuity for an already proven utterance awaiting session claim.
    ///
    /// Args:
    ///   generation: Source generation frozen when audiovisual evidence admitted the request.
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   True while the same camera/audio source remains current, even after speech ends.
    func isSourceCurrent(generation: Int, now: TimeInterval) -> Bool {
        hasFreshOwnerCrop(now: now) && availability == true && sourceGeneration == generation
            && audioSourceEnd.flatMap({ audioClockSnapshot?.uptime(for: $0) })
                .map({ $0 >= now || fresh($0, now: now) }) == true
    }

    /// Returns an actual model-confirmed onset, including short phrases already completed.
    ///
    /// Args:
    ///   now: Current monotonic uptime, on the same clock as audio and video.
    ///   notBefore: Beginning of the current verified attention and focus interval.
    /// Returns:
    ///   A fresh audiovisual onset, or nil without a synchronized positive decision.
    func speechEvidenceStart(now: TimeInterval, notBefore: TimeInterval = 0) -> TimeInterval? {
        gate.expire(now: now)
        guard scoringEnabled, isSourceCurrent(generation: sourceGeneration, now: now) else { return nil }
        return gate.speechEvidenceStart(now: now, notBefore: notBefore)
    }

    /// Keeps the original model quorum while anchoring it to actual measured mouth motion.
    ///
    /// Args:
    ///   now: Shared monotonic query time.
    ///   notBefore: Hard focus, attention and reset boundary.
    ///   interval: Raw mouth interval clipped to that same boundary.
    /// Returns:
    ///   One contiguous run of positive frames matched to the measured lip motion.
    func speechEvidenceFrameTimes(now: TimeInterval, notBefore: TimeInterval,
                                  matchingMouth interval: ClosedRange<TimeInterval>,
                                  supportNotBefore: TimeInterval? = nil) -> [TimeInterval]? {
        gate.expire(now: now)
        guard scoringEnabled, isSourceCurrent(generation: sourceGeneration, now: now) else { return nil }
        return gate.speechEvidenceFrameTimes(now: now, notBefore: notBefore,
            mouthInterval: interval, registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance,
            supportNotBefore: supportNotBefore)
    }

    var latestSpeechAt: TimeInterval? { gate.latestSpeechAt }

    private struct SynchronizedWindow {
        let samples: Range<Int>
        let sourceEnd: TimeInterval
        let clock: AudioCaptureClockSnapshot
        let startedAt: TimeInterval
        let endedAt: TimeInterval
        let selection: ActiveSpeakerInputSelection.VideoConfiguration
    }

    /// Takes the latest overlapping capture interval. A camera callback can arrive several
    /// PCM packets behind the microphone while both streams still contain the same utterance.
    private func synchronizedWindow(now: TimeInterval, frameCount: Int = ActiveSpeakerTiming.modelWindow.rawValue,
                                    frameInterval captureInterval: TimeInterval? = nil,
                                    latestFrameAt limit: TimeInterval? = nil) -> SynchronizedWindow? {
        let modelSamples = inputTiming.sampleCount(forVideoFrames: frameCount)
        let scale = captureInterval.map { $0 / inputTiming.videoFrameInterval } ?? 1
        let sampleCount = max(1, Int(ceil(Double(modelSamples) * scale)))
        let sampleRate = Double(ActiveSpeakerMFCC.sampleRate)
        let packet = AudioCaptureEngine.samplesPerFrame
        guard audio.count >= sampleCount, let audioSourceEnd, let clock = audioClockSnapshot,
              let frameInterval = clock.uptimeDuration(captureInterval ?? inputTiming.videoFrameInterval),
              let tailStart = clock.uptime(for: audioSourceEnd - Double(sampleCount) / sampleRate),
              let latestVideo = video.last?.timestamp, fresh(latestVideo, now: now) else { return nil }
        let selection = ActiveSpeakerInputSelection.VideoConfiguration(
            frameCount: frameCount, frameInterval: frameInterval,
            maximumDeviation: captureInterval == nil ? ActiveSpeakerTiming.videoMatchTolerance
                : min(ActiveSpeakerTiming.videoMatchTolerance, frameInterval / 2),
            maximumBufferedFrames: ActiveSpeakerTiming.maximumVideoFrames
        )
        let videoSpan = Double(selection.frameCount - 1) * frameInterval
        let lag = tailStart + videoSpan - min(latestVideo, limit ?? latestVideo)
        var skip = 0
        if lag > selection.maximumDeviation {
            // Preserve the PCM packet grid and index the actual retained samples at that time.
            let packets = ceil(lag * clock.relativeRate * sampleRate / Double(packet))
            guard let count = Int(exactly: packets), count <= (audio.count - sampleCount) / packet else { return nil }
            skip = count * packet
        }
        let end = audio.endIndex - skip
        let sourceEnd = audioSourceEnd - Double(skip) / sampleRate
        guard let start = clock.uptime(for: sourceEnd - Double(sampleCount) / sampleRate),
              fresh(start + videoSpan, now: now) else { return nil }
        return .init(samples: end - sampleCount..<end, sourceEnd: sourceEnd, clock: clock,
                     startedAt: start, endedAt: start + videoSpan, selection: selection)
    }

    /// Builds one fixed model window from real timestamps and at most one queued inference.
    private func schedulePrediction(now: TimeInterval) {
        let inputTiming = self.inputTiming
        guard running, scoringEnabled, availability == true, predictingGeneration == nil,
              now - lastPredictionRequest >= ActiveSpeakerTiming.inferenceInterval else { return }
        defer { logDiagnosticsIfNeeded(now: now) }
        guard let mouth = ownerMouthEvidence(now), mouth.sourceEpoch == cameraEpoch,
              let motion = mouth.matchingInterval(now: now, notBefore: evidenceNotBefore, tolerance: 0) else {
            noMouthChecks += 1
            return
        }
        let tolerance = ActiveSpeakerTiming.videoMatchTolerance
        guard var window = synchronizedWindow(now: now) else { return }
        if window.startedAt > motion.upperBound + tolerance {
            // Focus resolution can outlast a short word. Revisit its original capture interval
            // only while a complete overlapping model window can still pass normal freshness.
            let span = window.endedAt - window.startedAt
            let recentEnd = now - ActiveSpeakerTiming.maximumCaptureAge + window.selection.frameInterval
            let desiredEnd = max(recentEnd, motion.upperBound + span / 2)
            guard let earlier = synchronizedWindow(now: now, latestFrameAt: desiredEnd) else { return }
            window = earlier
        }
        guard window.endedAt + tolerance >= motion.lowerBound,
              window.startedAt - tolerance <= motion.upperBound,
              lastSubmittedAudioEnd.map({ window.sourceEnd - $0 > 0.5 / Double(ActiveSpeakerMFCC.sampleRate) }) ?? true
        else { return }

        if audioWindowEnergy?.sourceEnd != window.sourceEnd {
            let hasEnergy = ActiveSpeakerInputSelection.hasSustainedEnergy(
                audio[window.samples], configuration: ActiveSpeakerTiming.energySelection(for: inputTiming, minimumRMS: inferenceRMS)
            )
            audioWindowEnergy = (window.sourceEnd, hasEnergy)
            if !hasEnergy {
                quietAudioWindows += 1
            }
        }
        guard audioWindowEnergy?.hasEnergy == true else { return }
        guard let indices = ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: video.map(\.timestamp), windowStartedAt: window.startedAt,
            configuration: window.selection
        ) else {
            missingVideoWindows += 1
            return
        }
        let samples = Array(audio[window.samples])
        let crops = indices.map { video[$0].grayscale }
        let generation = sourceGeneration
        predictingGeneration = generation
        lastPredictionRequest = now
        lastSubmittedAudioEnd = window.sourceEnd
        worker.predict(samples: samples, faces: crops, startedAt: window.startedAt,
                       captureFrameInterval: window.selection.frameInterval, sourceEpoch: generation, inputTiming: inputTiming) {
            [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.predictingGeneration == generation else { return }
                self.predictingGeneration = nil
                guard self.running, self.sourceGeneration == generation else { return }
                let completedAt = self.uptime()
                self.completedPredictions += 1
                self.lastInferenceMilliseconds = Int(max(0, completedAt - now) * 1_000)
                self.logDiagnosticsIfNeeded(now: completedAt)
                switch result {
                case .success(let prediction):
                    self.evidenceClockSnapshot = window.clock
                    self.evidenceInputTiming = inputTiming
                    self.gate.consume(prediction, now: completedAt)
                    if self.scoringEnabled, self.gate.isAuthorized(now: completedAt) {
                        self.onSpeakingPrediction?()
                    }
                case .failure:
                    self.availability = false
                    self.invalidateSource(reason: .modelFailure)
                    self.onAvailabilityChange?(false)
                    DebugFileLogger.log("active-speaker: local model prediction unavailable; automatic admission closed")
                }
            }
        }
    }

    /// Emits bounded scheduling diagnostics without media, device IDs, or face measurements.
    ///
    /// Args:
    ///   now: Current monotonic time used to limit diagnostic output frequency.
    private func logDiagnosticsIfNeeded(now: TimeInterval) {
        guard now - lastDiagnosticAt >= ActiveSpeakerTiming.diagnosticInterval else { return }
        lastDiagnosticAt = now
        let reasons = SourceResetReason.allCases.compactMap { reason -> String? in
            guard let count = sourceResetReasons[reason], count > 0 else { return nil }
            return "\(reason.rawValue):\(count)"
        }.joined(separator: ",")
        DebugFileLogger.log(
            "active-speaker: scheduling predictions=\(completedPredictions) audioFrames=\(receivedAudioFrames) unknownAudioTimes=\(unknownAudioTimes) staleAudioFrames=\(staleAudioFrames) futureAudioFrames=\(futureAudioFrames) videoFrames=\(receivedVideoFrames) quietAudioWindows=\(quietAudioWindows) missingVideoWindows=\(missingVideoWindows) sourceResets=\(sourceResets) resetReasons=[\(reasons)] readyChecks=\(readyChecks)/\(readinessChecks) lastInferenceMs=\(lastInferenceMilliseconds) noMouthChecks=\(noMouthChecks)"
        )
        readinessChecks = 0
        readyChecks = 0
        receivedAudioFrames = 0
        unknownAudioTimes = 0
        staleAudioFrames = 0
        futureAudioFrames = 0
        receivedVideoFrames = 0
        quietAudioWindows = 0
        noMouthChecks = 0
        missingVideoWindows = 0
        sourceResets = 0
        sourceResetReasons.removeAll(keepingCapacity: true)
        completedPredictions = 0
    }

    /// Validates an actual past capture timestamp without renewing it on delivery.
    ///
    /// Args:
    ///   timestamp: Actual monotonic capture time.
    ///   now: Current monotonic time.
    /// Returns:
    ///   Whether this capture is finite, in the past and sufficiently recent.
    private func fresh(_ timestamp: TimeInterval, now: TimeInterval) -> Bool {
        timestamp.isFinite && now.isFinite && timestamp >= 0 && now >= timestamp
            && now - timestamp <= ActiveSpeakerTiming.maximumCaptureAge
    }
}

/// Runs Core ML and exact MFCC preprocessing on a single bounded background worker.
private final class ActiveSpeakerModelWorker: ActiveSpeakerPredicting, @unchecked Sendable {
    private enum Failure: Error { case modelMissing, invalidOutput }
    private let queue = DispatchQueue(label: "com.mytype.active-speaker", qos: .userInitiated)
    private var model: MLModel?
    private var mfcc: ActiveSpeakerMFCC?

    /// Loads the compiled application resource without any download or Python service.
    ///
    /// Args:
    ///   completion: Callback reporting whether both the model and audio transform are ready.
    func load(completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            do {
                if model == nil {
                    guard let url = Bundle.main.url(forResource: "ActiveSpeaker", withExtension: "mlmodelc",
                                                    subdirectory: "ActiveSpeaker") else { throw Failure.modelMissing }
                    let configuration = MLModelConfiguration()
                    configuration.computeUnits = .cpuOnly
                    let loadedModel = try MLModel(contentsOf: url, configuration: configuration)
                    let window = ActiveSpeakerTiming.modelWindow
                    guard loadedModel.modelDescription.inputDescriptionsByName["audio_features"]?
                        .multiArrayConstraint?.shape.map(\.intValue) == [1, window.audioFrameCount, ActiveSpeakerMFCC.coefficientCount],
                          loadedModel.modelDescription.inputDescriptionsByName["face_frames"]?
                        .multiArrayConstraint?.shape.map(\.intValue) == [1, window.rawValue, ActiveSpeakerVideoFrame.side, ActiveSpeakerVideoFrame.side]
                    else { throw Failure.invalidOutput }
                    let features = try ActiveSpeakerMFCC(window: window)
                    model = loadedModel
                    mfcc = features
                }
                completion(model != nil && mfcc != nil)
            } catch {
                DebugFileLogger.log("active-speaker: bundled model unavailable; automatic admission closed")
                completion(false)
            }
        }
    }

    /// Evaluates synchronized fixed-size inputs and returns only per-frame probabilities.
    ///
    /// Args:
    ///   samples: Contiguous raw PCM16 samples covering the configured MFCC window.
    ///   faces: Matched grayscale face crops, each 112 by 112 pixels.
    ///   startedAt: First frame's monotonic window time.
    ///   captureFrameInterval: Model cadence projected by the window's frozen clock snapshot.
    ///   sourceEpoch: Source ownership token used to reject obsolete queued results.
    ///   inputTiming: Immutable cadence selected for the actual camera source.
    ///   completion: Callback containing scalar decisions or a fail-closed error.
    func predict(samples: [Int16], faces: [[UInt8]], startedAt: TimeInterval,
                 captureFrameInterval: TimeInterval, sourceEpoch: Int, inputTiming: ActiveSpeakerInputTiming,
                 completion: @escaping @Sendable (Result<ActiveSpeakerPrediction, Error>) -> Void) {
        queue.async { [self] in
            do {
                guard let model else { throw Failure.modelMissing }
                let window = ActiveSpeakerTiming.modelWindow
                if mfcc?.inputTiming != inputTiming {
                    mfcc = try ActiveSpeakerMFCC(window: window, inputTiming: inputTiming)
                }
                guard let mfcc else { throw Failure.modelMissing }
                guard faces.count == window.rawValue,
                      faces.allSatisfy({ $0.count == ActiveSpeakerVideoFrame.side * ActiveSpeakerVideoFrame.side })
                else { throw Failure.invalidOutput }
                let features = try mfcc.extract(samples)
                let audio = try MLMultiArray(shape: [1, NSNumber(value: window.audioFrameCount), 13], dataType: .float32)
                try features.withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress, features.count == audio.count else { throw Failure.invalidOutput }
                    audio.dataPointer.assumingMemoryBound(to: Float.self).update(from: base, count: features.count)
                }
                let video = try MLMultiArray(shape: [1, NSNumber(value: window.rawValue), 112, 112], dataType: .float32)
                let output = video.dataPointer.assumingMemoryBound(to: Float.self)
                var offset = 0
                for face in faces {
                    for value in face { output[offset] = Float(value); offset += 1 }
                }
                guard offset == video.count else { throw Failure.invalidOutput }
                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "audio_features": MLFeatureValue(multiArray: audio),
                    "face_frames": MLFeatureValue(multiArray: video),
                ])
                let result = try model.prediction(from: provider)
                guard let av = result.featureValue(for: "av_speaking")?.multiArrayValue,
                      let visual = result.featureValue(for: "visual_speaking")?.multiArrayValue,
                      av.count == window.rawValue,
                      visual.count == window.rawValue else { throw Failure.invalidOutput }
                completion(.success(ActiveSpeakerPrediction(
                    windowStartedAt: startedAt,
                    avSpeaking: (0..<av.count).map { av[$0].floatValue },
                    visualSpeaking: (0..<visual.count).map { visual[$0].floatValue },
                    analyzedAt: ProcessInfo.processInfo.systemUptime, sourceEpoch: sourceEpoch,
                    window: window, captureFrameInterval: captureFrameInterval
                )))
            } catch { completion(.failure(error)) }
        }
    }
}
