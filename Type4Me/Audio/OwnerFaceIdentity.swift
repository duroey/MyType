import CoreGraphics
import Foundation

/// One explicitly enrolled identity, represented only by bounded model embeddings.
struct OwnerFaceProfile: Codable, Equatable, Sendable {
    let modelVersion: String
    let embeddings: [[Float]]

    enum Failure: Error { case invalidTemplate }

    /// Validates and normalizes an explicit enrollment before it can be stored.
    ///
    /// Args:
    ///   embeddings: Distinct capture samples belonging to the enrollment subject.
    ///   modelVersion: Exact preprocessing and embedding model contract.
    /// Throws:
    ///   Invalid-template failure for incompatible, unbounded or nonfinite data.
    init(embeddings: [[Float]], modelVersion: String = OwnerFaceSettings.modelVersion) throws {
        guard modelVersion == OwnerFaceSettings.modelVersion,
              (1...OwnerFaceSettings.enrollmentSampleCount).contains(embeddings.count) else {
            throw Failure.invalidTemplate
        }
        let normalized = embeddings.compactMap(Self.normalized)
        guard normalized.count == embeddings.count else { throw Failure.invalidTemplate }
        self.modelVersion = modelVersion
        self.embeddings = normalized
    }

    var isValid: Bool {
        modelVersion == OwnerFaceSettings.modelVersion
            && (1...OwnerFaceSettings.enrollmentSampleCount).contains(embeddings.count)
            && embeddings.allSatisfy { Self.normalized($0) != nil }
    }

    /// Rejects invalid decoded data instead of treating decoding as authorization.
    ///
    /// Args:
    ///   decoder: Decoder reading the protected template, never a camera image.
    /// Throws:
    ///   Decoding errors or an invalid-template failure.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(embeddings: container.decode([[Float]].self, forKey: .embeddings),
                      modelVersion: container.decode(String.self, forKey: .modelVersion))
    }

    /// Converts a model vector to a finite unit vector without accepting zero features.
    ///
    /// Args:
    ///   values: One model output with the exact supported dimension.
    /// Returns:
    ///   Unit features, or nil when the input cannot identify a face.
    static func normalized(_ values: [Float]) -> [Float]? {
        guard values.count == OwnerFaceSettings.dimension, values.allSatisfy(\.isFinite) else { return nil }
        let norm = sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard norm.isFinite, norm > Double.ulpOfOne else { return nil }
        return values.map { Float(Double($0) / norm) }
    }

    /// Computes cosine similarity for already validated unit embeddings.
    ///
    /// Args:
    ///   lhs: First normalized embedding.
    ///   rhs: Second normalized embedding with the same dimension.
    /// Returns:
    ///   Similarity in minus one to one, or minus one for an incompatible pair.
    static func similarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == OwnerFaceSettings.dimension, rhs.count == lhs.count else { return -1 }
        return min(1, max(-1, zip(lhs, rhs).reduce(Float(0)) { $0 + $1.0 * $1.1 }))
    }
}

/// Selects only a unique enrolled person; face detection order has no identity meaning.
enum OwnerFaceMatcher {
    /// Matches all measured candidates against multiple enrollment views.
    ///
    /// Args:
    ///   candidates: Embeddings in the same order as this frame's face observations.
    ///   profile: Protected, explicitly enrolled template.
    /// Returns:
    ///   A unique matching index, or nil for absent, ambiguous or invalid evidence.
    static func match(_ candidates: [[Float]], profile: OwnerFaceProfile) -> Int? {
        guard profile.isValid, !candidates.isEmpty,
              candidates.count <= OwnerFaceSettings.maximumFaces else { return nil }
        let scores = candidates.enumerated().compactMap { index, embedding -> (Int, Float)? in
            guard let vector = OwnerFaceProfile.normalized(embedding) else { return nil }
            let similarities = profile.embeddings.map { OwnerFaceProfile.similarity(vector, $0) }.sorted(by: >)
            let support = similarities.prefix(min(3, similarities.count))
            return (index, support.reduce(0, +) / Float(support.count))
        }.sorted { $0.1 > $1.1 }
        guard let best = scores.first, best.1 >= OwnerFaceSettings.minimumSimilarity,
              scores.count == 1 || best.1 - scores[1].1 >= OwnerFaceSettings.minimumSimilarityMargin else { return nil }
        return best.0
    }
}

/// A bounded enrollment attempt whose first subject cannot silently become another person.
struct OwnerFaceEnrollment: Sendable {
    enum SampleResult: Equatable { case accepted, replacedFirstSample, rejectedIdentity, ignored }

    private var anchor: [Float]?
    // A single embedding can be distorted by focus or exposure settling. Only the same
    // uninterrupted camera track may replace it, and only until a second embedding agrees.
    private var unconfirmedSourceEpoch: Int?
    private var samples: [[Float]] = []
    private var firstAt: TimeInterval?
    private var lastAt: TimeInterval?

    var progress: Double {
        guard let firstAt, let lastAt else { return 0 }
        return min(1, Double(samples.count) / Double(OwnerFaceSettings.enrollmentSampleCount),
                   (lastAt - firstAt) / OwnerFaceSettings.enrollmentMinimumDuration)
    }

    var profile: OwnerFaceProfile? {
        guard samples.count == OwnerFaceSettings.enrollmentSampleCount, progress >= 1 else { return nil }
        return try? OwnerFaceProfile(embeddings: samples)
    }

    /// Discards interrupted samples while preserving the attempt's original subject.
    mutating func interrupt() {
        unconfirmedSourceEpoch = nil
        samples.removeAll(keepingCapacity: true)
        firstAt = nil
        lastAt = nil
    }

    /// Accumulates separate, consistent frames only during explicit enrollment.
    ///
    /// Args:
    ///   embedding: Model features from the single currently visible face.
    ///   timestamp: Original capture uptime, not inference completion time.
    ///   faceCount: Total scene population; enrollment requires one person.
    ///   sourceEpoch: Continuous face track verified by the camera. Unassociated samples cannot replace the first subject.
    @discardableResult
    mutating func consume(_ embedding: [Float], timestamp: TimeInterval, faceCount: Int,
                          sourceEpoch: Int? = nil) -> SampleResult {
        guard faceCount == 1, timestamp.isFinite, timestamp >= 0,
              let vector = OwnerFaceProfile.normalized(embedding) else { interrupt(); return .ignored }
        if let lastAt {
            guard timestamp - lastAt >= OwnerFaceSettings.enrollmentSampleInterval else { return .ignored }
            if timestamp - lastAt > OwnerFaceSettings.enrollmentMaximumGap { interrupt() }
        }
        var result = SampleResult.accepted
        if let anchor, OwnerFaceProfile.similarity(anchor, vector) < OwnerFaceSettings.enrollmentSimilarity {
            let canReplace = unconfirmedSourceEpoch != nil && unconfirmedSourceEpoch == sourceEpoch
            interrupt()
            guard canReplace else { return .rejectedIdentity }
            self.anchor = nil
            result = .replacedFirstSample
        }
        if anchor == nil {
            anchor = vector
            unconfirmedSourceEpoch = sourceEpoch
        } else {
            unconfirmedSourceEpoch = nil
        }
        if firstAt == nil { firstAt = timestamp }
        if samples.count == OwnerFaceSettings.enrollmentSampleCount { samples.removeFirst() }
        samples.append(vector)
        lastAt = timestamp
        return result
    }
}

/// Holds a completed identity only while its single-person calibration source stays current.
struct OwnerFaceEnrollmentHandoff: Sendable {
    private var sourceEpoch: Int?
    private var candidate: OwnerFaceProfile?
    private(set) var progress: Double = 0

    /// Invalidates completed identity evidence when its source or visible enrollment subject changes.
    ///
    /// Args:
    ///   epoch: Current camera source generation.
    ///   hasSingleUsableFace: Whether this frame is still suitable for one-person enrollment.
    mutating func observeSource(epoch: Int, hasSingleUsableFace: Bool) {
        guard epoch >= 0, hasSingleUsableFace else { reset(); return }
        if sourceEpoch != epoch { reset() }
        sourceEpoch = epoch
    }

    /// Applies progress only from the same camera source, clearing any interrupted candidate.
    ///
    /// Args:
    ///   value: Real sample progress from the worker.
    ///   epoch: Worker source attached to that progress event.
    mutating func updateProgress(_ value: Double, epoch: Int) {
        guard sourceEpoch == epoch, value.isFinite else { return }
        progress = min(1, max(0, value))
        if progress < 1 { candidate = nil }
    }

    /// Retains an explicitly generated profile only for the current enrollment source.
    ///
    /// Args:
    ///   profile: Complete, validated enrollment candidate.
    ///   epoch: Camera source that produced all of its samples.
    mutating func accept(_ profile: OwnerFaceProfile, epoch: Int) {
        guard sourceEpoch == epoch, profile.isValid else { return }
        candidate = profile
        progress = 1
    }

    /// Returns a candidate only when direction and identity still describe the same current source.
    ///
    /// Args:
    ///   epoch: Latest camera source, or nil after capture failure.
    /// Returns:
    ///   Ready protected-template contents, or nil after interruption or replacement.
    func profile(for epoch: Int?) -> OwnerFaceProfile? {
        guard let epoch, epoch == sourceEpoch, progress == 1 else { return nil }
        return candidate
    }

    /// Discards an interrupted handoff without touching the previously saved keychain item.
    mutating func reset() {
        sourceEpoch = nil
        candidate = nil
        progress = 0
    }
}

/// Short-lived identity lease carried by one continuously observed face rectangle.
struct OwnerFaceTracker: Sendable {
    private var box: CGRect?
    private var lastObservedAt: TimeInterval?
    private var verifiedAt: TimeInterval?
    private var invalidatedAt: TimeInterval = 0
    private var latestIdentityAt: TimeInterval = 0
    private var lastMissAt: TimeInterval?
    private(set) var epoch = 0

    /// Applies a completed recognition to the live track. A single tracked face whose landmarks
    /// could not be encoded gets no new lease. Geometry and the last positive match still expire.
    mutating func applyRecognition(
        _ candidates: [(CGRect, [Float])], profile: OwnerFaceProfile, capturedSingleTrackedOwner: Bool,
        currentFaces: [CGRect], capturedAt: TimeInterval, observedAt: TimeInterval, now: TimeInterval
    ) {
        if candidates.isEmpty, capturedSingleTrackedOwner, currentFaces.count == 1 { return }
        if let match = OwnerFaceMatcher.match(candidates.map(\.1), profile: profile) {
            _ = confirm(candidates[match].0, candidates: currentFaces, capturedAt: capturedAt,
                        observedAt: observedAt, now: now)
        } else {
            reject(capturedAt: capturedAt, now: now)
        }
    }

    /// Associates a fresh identity result with the current scene before accepting it.
    ///
    /// Args:
    ///   matchedBox: Face rectangle from the frame actually encoded by the model.
    ///   candidates: Current camera detections, potentially in a different order.
    ///   capturedAt: Model input capture time.
    ///   observedAt: Capture time of the current detections, when different from delivery time.
    ///   now: Current capture-clock uptime.
    /// Returns:
    ///   Current scene index of the confirmed owner, or nil without a safe association.
    mutating func confirm(_ matchedBox: CGRect, candidates: [CGRect], capturedAt: TimeInterval,
                          observedAt: TimeInterval? = nil,
                          now: TimeInterval) -> Int? {
        let observationTime = observedAt ?? now
        guard fresh(capturedAt, now: now), capturedAt >= invalidatedAt, capturedAt >= latestIdentityAt,
              observationTime.isFinite, observationTime >= capturedAt, observationTime <= now else { return nil }
        guard let index = association(matchedBox, candidates: candidates) else {
            // A fresh identity match elsewhere cannot leave a purely geometric old track authorized.
            reject(capturedAt: capturedAt, now: now)
            return nil
        }
        if let box, association(box, candidates: candidates) != index { invalidate(now: now) }
        self.box = candidates[index]
        verifiedAt = capturedAt
        lastMissAt = nil
        latestIdentityAt = capturedAt
        lastObservedAt = observationTime
        return index
    }

    /// Lets intervening video frames use a verified face without renewing either timestamp.
    func isCurrent(at timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite, let verifiedAt, let lastObservedAt else { return false }
        return timestamp >= lastObservedAt && timestamp >= verifiedAt
            && timestamp - lastObservedAt <= OwnerFaceSettings.maximumTrackingGap
            && timestamp - verifiedAt <= OwnerFaceSettings.identityLease
    }

    /// Only a completed, fresh lookup can count against the owner when faces
    /// are visible. Losing a track while recognition is pending is inconclusive.
    func hasRecentMiss(at timestamp: TimeInterval) -> Bool {
        guard let lastMissAt else { return false }
        return fresh(lastMissAt, now: timestamp)
    }

    /// Tracks only an unambiguous owner while its original identity lease is fresh.
    ///
    /// Args:
    ///   candidates: All current face rectangles.
    ///   timestamp: Current frame's original uptime.
    /// Returns:
    ///   Selected owner index, or nil after loss, overlap, expiry or discontinuity.
    mutating func observe(_ candidates: [CGRect], timestamp: TimeInterval) -> Int? {
        guard let box else { return nil }
        guard isCurrent(at: timestamp), let index = association(box, candidates: candidates) else {
            invalidate(now: timestamp)
            return nil
        }
        self.box = candidates[index]
        self.lastObservedAt = timestamp
        return index
    }

    /// Revokes a contradictory identity result without accepting obsolete callbacks.
    ///
    /// Args:
    ///   capturedAt: Capture time of a negative or ambiguous identity result.
    ///   now: Current uptime at delivery.
    mutating func reject(capturedAt: TimeInterval, now: TimeInterval) {
        guard fresh(capturedAt, now: now), capturedAt >= latestIdentityAt,
              capturedAt >= invalidatedAt else { return }
        latestIdentityAt = capturedAt
        invalidate(now: now)
        lastMissAt = capturedAt
    }

    /// Clears track ownership and makes in-flight evidence older than this boundary unusable.
    ///
    /// Args:
    ///   now: Monotonic time of the source invalidation.
    mutating func invalidate(now: TimeInterval) {
        if box != nil { epoch &+= 1 }
        box = nil
        verifiedAt = nil
        lastMissAt = nil
        lastObservedAt = nil
        if now.isFinite { invalidatedAt = max(invalidatedAt, now) }
    }

    /// Checks freshness without permitting future or nonfinite model timestamps.
    private func fresh(_ capturedAt: TimeInterval, now: TimeInterval) -> Bool {
        capturedAt.isFinite && now.isFinite && capturedAt >= 0 && now >= capturedAt
            && now - capturedAt <= OwnerFaceSettings.maximumResultAge
    }

    /// Finds a unique geometric continuation; overlapping candidates require re-identification.
    private func association(_ source: CGRect, candidates: [CGRect]) -> Int? {
        guard !candidates.isEmpty, candidates.count <= OwnerFaceSettings.maximumFaces else { return nil }
        let ranked = candidates.enumerated().map { ($0.offset, Self.overlap(source, $0.element)) }
            .sorted { $0.1 > $1.1 }
        guard let best = ranked.first, best.1 >= OwnerFaceSettings.minimumTrackOverlap,
              ranked.count == 1 || best.1 - ranked[1].1 >= OwnerFaceSettings.minimumOverlapMargin else { return nil }
        return best.0
    }

    /// Measures finite positive-area rectangle overlap in normalized camera coordinates.
    private static func overlap(_ lhs: CGRect, _ rhs: CGRect) -> Double {
        guard [lhs.minX, lhs.minY, lhs.width, lhs.height, rhs.minX, rhs.minY, rhs.width, rhs.height]
            .allSatisfy(\.isFinite), lhs.width > 0, lhs.height > 0, rhs.width > 0, rhs.height > 0 else { return 0 }
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        let area = intersection.width * intersection.height
        let union = lhs.width * lhs.height + rhs.width * rhs.height - area
        return union > 0 ? Double(area / union) : 0
    }
}
