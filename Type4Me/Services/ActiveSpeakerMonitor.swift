import CoreML
import Foundation

/// A small face crop kept only in the bounded audiovisual inference window.
struct ActiveSpeakerVideoFrame: Sendable {
    static let side = 112
    let timestamp: TimeInterval
    let grayscale: [UInt8]
    let sourceEpoch: Int
}

/// Fixed timing and storage limits shared by capture and the pretrained model.
enum ActiveSpeakerTiming {
    static let framesPerSecond = 25.0
    static let contextDuration = 1.8
    static let audioContinuityTolerance = 0.003
    static let videoMatchTolerance = 0.026
    static let maximumCaptureAge = 0.45
    static let maximumVideoGap = 0.12
    static let inferenceInterval = 0.20
    static let audioLeadIn = 0.12
    static let minimumInferenceRMS = 60.0
    static let maximumVideoFrames = 128
    static let maximumAudioSamples = Int(contextDuration * Double(ActiveSpeakerMFCC.sampleRate))
    static let minimumPreRollFrames = Int(ceil(contextDuration / 0.02))
    static let attentionLookupLead = 0.04
    static let attentionMaximumOffset = 0.15
    static let minimumTrackOverlap = 0.5
    static let faceCropSideFraction = 0.7
    static let faceCropDownwardFraction = 0.2
    static let paddingGray: UInt8 = 110
}

/// Owns local, synchronized face/audio inference without creating either capture device.
@MainActor
final class ActiveSpeakerMonitor {
    var onAvailabilityChange: ((Bool) -> Void)?
    private(set) var availability: Bool?
    private(set) var sourceGeneration = 0
    private let worker = ActiveSpeakerModelWorker()
    private var gate = ActiveSpeakerEvidenceGate()
    private var running = false
    private var scoringEnabled = true
    private var predictingGeneration: Int?
    private var lastPredictionRequest: TimeInterval = 0
    private var audio: [Int16] = []
    private var audioEnd: TimeInterval?
    private var video: [ActiveSpeakerVideoFrame] = []
    private var cameraEpoch: Int?

    /// Starts a fresh capture generation and loads only the bundled local model.
    func start() {
        guard !running else { return }
        running = true
        scoringEnabled = true
        invalidateSource()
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
        invalidateSource()
    }

    /// Keeps bounded context while a claimed recording owns its original destination.
    func didClaimUtterance() { scoringEnabled = false }

    /// Re-arms with fresh evidence while retaining the warm model context.
    func prepareForNextUtterance() {
        sourceGeneration &+= 1
        gate.reset(notBefore: ProcessInfo.processInfo.systemUptime)
        predictingGeneration = nil
        scoringEnabled = true
    }

    /// Revokes source ownership after a device, track, timestamp or capture discontinuity.
    func invalidateSource() {
        sourceGeneration &+= 1
        gate.reset(notBefore: ProcessInfo.processInfo.systemUptime)
        predictingGeneration = nil
        audio.removeAll(keepingCapacity: true)
        audioEnd = nil
        video.removeAll(keepingCapacity: true)
        cameraEpoch = nil
        lastPredictionRequest = 0
    }

    /// Appends actual mono PCM16 capture using its first-sample uptime.
    ///
    /// Args:
    ///   data: Existing 16 kHz PCM16 bytes from the shared monitor, never another microphone.
    ///   startedAt: Capture time of the first sample, preserved through actor delivery.
    func consumeAudio(_ data: Data, startedAt: TimeInterval) {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size),
              fresh(startedAt, now: now) else { invalidateSource(); return }
        let samples = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: MemoryLayout<Int16>.size).map {
                Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))
            }
        }
        if let audioEnd, abs(startedAt - audioEnd) > ActiveSpeakerTiming.audioContinuityTolerance {
            invalidateSource()
        }
        audio.append(contentsOf: samples)
        self.audioEnd = startedAt + Double(samples.count) / Double(ActiveSpeakerMFCC.sampleRate)
        if audio.count > ActiveSpeakerTiming.maximumAudioSamples {
            audio.removeFirst(audio.count - ActiveSpeakerTiming.maximumAudioSamples)
        }
        schedulePrediction(now: now)
    }

    /// Appends a real face crop and revokes old audio whenever the visible source changes.
    ///
    /// Args:
    ///   frame: Same-track grayscale crop carrying its actual video capture uptime.
    func consumeVideo(_ frame: ActiveSpeakerVideoFrame) {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard frame.grayscale.count == ActiveSpeakerVideoFrame.side * ActiveSpeakerVideoFrame.side,
              fresh(frame.timestamp, now: now), frame.sourceEpoch >= 0 else {
            invalidateSource()
            return
        }
        if cameraEpoch.map({ $0 != frame.sourceEpoch }) ?? false {
            invalidateSource()
        }
        cameraEpoch = frame.sourceEpoch
        if let previous = video.last,
           frame.timestamp <= previous.timestamp
            || frame.timestamp - previous.timestamp > ActiveSpeakerTiming.maximumVideoGap {
            invalidateSource()
            cameraEpoch = frame.sourceEpoch
        }
        video.append(frame)
        video.removeAll { frame.timestamp - $0.timestamp > ActiveSpeakerTiming.contextDuration }
        if video.count > ActiveSpeakerTiming.maximumVideoFrames {
            video.removeFirst(video.count - ActiveSpeakerTiming.maximumVideoFrames)
        }
        schedulePrediction(now: now)
    }

    /// Checks source continuity for an already proven utterance awaiting session claim.
    ///
    /// Args:
    ///   generation: Source generation frozen when audiovisual evidence admitted the request.
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   True while the same camera/audio source remains current, even after speech ends.
    func isSourceCurrent(generation: Int, now: TimeInterval) -> Bool {
        running && availability == true && sourceGeneration == generation
            && video.last.map({ fresh($0.timestamp, now: now) }) == true
            && audioEnd.map({ $0 >= now || fresh($0, now: now) }) == true
    }

    /// Returns an actual model-confirmed onset, including short phrases already completed.
    ///
    /// Args:
    ///   now: Current monotonic uptime, on the same clock as audio and video.
    /// Returns:
    ///   A fresh audiovisual onset, or nil without a synchronized positive decision.
    func speechEvidenceStart(now: TimeInterval) -> TimeInterval? {
        gate.expire(now: now)
        guard scoringEnabled, isSourceCurrent(generation: sourceGeneration, now: now) else { return nil }
        return gate.speechEvidenceStart(now: now)
    }

    var latestSpeechAt: TimeInterval? { gate.latestSpeechAt }

    /// Builds one fixed model window from real timestamps and at most one queued inference.
    ///
    /// Args:
    ///   now: Current monotonic uptime used to bound dispatch cadence.
    private func schedulePrediction(now: TimeInterval) {
        guard running, scoringEnabled, availability == true, predictingGeneration == nil,
              now - lastPredictionRequest >= ActiveSpeakerTiming.inferenceInterval,
              audio.count >= ActiveSpeakerMFCC.requiredSampleCount, let audioEnd else { return }
        let samples = Array(audio.suffix(ActiveSpeakerMFCC.requiredSampleCount))
        let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        guard rms >= ActiveSpeakerTiming.minimumInferenceRMS else { return }
        let start = audioEnd - Double(samples.count) / Double(ActiveSpeakerMFCC.sampleRate)
        var crops: [[UInt8]] = []
        var previousIndex = -1
        for frameIndex in 0..<ActiveSpeakerPrediction.frameCount {
            let desired = start + Double(frameIndex) * ActiveSpeakerPrediction.frameInterval
            guard let index = video.indices.min(by: {
                abs(video[$0].timestamp - desired) < abs(video[$1].timestamp - desired)
            }), index > previousIndex,
            abs(video[index].timestamp - desired) <= ActiveSpeakerTiming.videoMatchTolerance else { return }
            crops.append(video[index].grayscale)
            previousIndex = index
        }
        let generation = sourceGeneration
        predictingGeneration = generation
        lastPredictionRequest = now
        worker.predict(samples: samples, faces: crops, startedAt: start, sourceEpoch: generation) {
            [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.running, self.sourceGeneration == generation,
                      self.predictingGeneration == generation else { return }
                self.predictingGeneration = nil
                switch result {
                case .success(let prediction):
                    self.gate.consume(prediction, now: ProcessInfo.processInfo.systemUptime)
                case .failure:
                    self.availability = false
                    self.invalidateSource()
                    self.onAvailabilityChange?(false)
                    DebugFileLogger.log("active-speaker: local model prediction unavailable; automatic admission closed")
                }
            }
        }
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
private final class ActiveSpeakerModelWorker: @unchecked Sendable {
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
                    let features = try ActiveSpeakerMFCC()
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
    ///   samples: Contiguous raw PCM16 samples covering the model's 100 MFCC frames.
    ///   faces: Twenty-five matched grayscale face crops, each 112 by 112 pixels.
    ///   startedAt: First frame's monotonic window time.
    ///   sourceEpoch: Source ownership token used to reject obsolete queued results.
    ///   completion: Callback containing scalar decisions or a fail-closed error.
    func predict(samples: [Int16], faces: [[UInt8]], startedAt: TimeInterval, sourceEpoch: Int,
                 completion: @escaping @Sendable (Result<ActiveSpeakerPrediction, Error>) -> Void) {
        queue.async { [self] in
            do {
                guard let model, let mfcc else { throw Failure.modelMissing }
                guard faces.count == ActiveSpeakerPrediction.frameCount,
                      faces.allSatisfy({ $0.count == ActiveSpeakerVideoFrame.side * ActiveSpeakerVideoFrame.side })
                else { throw Failure.invalidOutput }
                let features = try mfcc.extract(samples)
                let audio = try MLMultiArray(shape: [1, 100, 13], dataType: .float32)
                try features.withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress, features.count == audio.count else { throw Failure.invalidOutput }
                    audio.dataPointer.assumingMemoryBound(to: Float.self).update(from: base, count: features.count)
                }
                let video = try MLMultiArray(shape: [1, 25, 112, 112], dataType: .float32)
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
                      av.count == ActiveSpeakerPrediction.frameCount,
                      visual.count == ActiveSpeakerPrediction.frameCount else { throw Failure.invalidOutput }
                completion(.success(ActiveSpeakerPrediction(
                    windowStartedAt: startedAt,
                    avSpeaking: (0..<av.count).map { av[$0].floatValue },
                    visualSpeaking: (0..<visual.count).map { visual[$0].floatValue },
                    analyzedAt: ProcessInfo.processInfo.systemUptime, sourceEpoch: sourceEpoch
                )))
            } catch { completion(.failure(error)) }
        }
    }
}
