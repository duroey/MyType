import Foundation

/// Routes one capture graph between a four-frame standby ring and live focus monitoring.
/// The capture queue can keep the clicked syllable while the main actor resolves its destination.
final class FocusStandbyAudio: @unchecked Sendable {
    struct Frame {
        let data: Data
        let timing: CapturedAudioFrameTiming
    }

    static let frameCount = 4 // 80 ms of 16 kHz PCM in 20 ms packets
    static let clickLifetime = ActiveSpeakerTiming.contextDuration
    private static let candidateLimit = frameCount + Int(ceil(clickLifetime / 0.02)) + 1
    private let lock = NSLock()
    private var owner: Int?
    private var standby = false
    private var route = 0
    private var ring = [Frame?](repeating: nil, count: frameCount)
    private var next = 0
    private var click: TimeInterval?
    private var candidate: [Frame] = []
    private var lastArrival: Date?

    var lastFrameAt: Date? { lock.withLock { lastArrival } }

    func configure(owner: Int?, standby: Bool) {
        lock.withLock {
            guard self.owner != owner || self.standby != standby else { return }
            self.owner = owner
            self.standby = standby
            route &+= 1
            clearFrames()
        }
    }

    /// A nil route consumes the callback on the capture queue without waking the main actor.
    func receive(_ data: Data, timing: CapturedAudioFrameTiming?, owner: Int) -> Int? {
        lock.withLock {
            guard self.owner == owner else { return nil }
            guard standby else { return route }
            guard let timing, let start = timing.capturedAt,
                  data.count == AudioCaptureEngine.samplesPerFrame * MemoryLayout<Int16>.size else {
                clearFrames()
                return nil
            }
            let previous = ring[(next + Self.frameCount - 1) % Self.frameCount]
            if let previous, previous.timing.clock.id != timing.clock.id
                || abs(timing.sourceStartedAt - previous.timing.sourceStartedAt - 0.02)
                    > ActiveSpeakerTiming.audioContinuityTolerance {
                clearFrames()
            }
            let frame = Frame(data: data, timing: timing)
            ring[next] = frame
            next = (next + 1) % Self.frameCount
            lastArrival = Date()
            if let click {
                if start <= click + Self.clickLifetime, candidate.count < Self.candidateLimit {
                    candidate.append(frame)
                } else {
                    self.click = nil
                    candidate.removeAll(keepingCapacity: true)
                }
            }
            return nil
        }
    }

    func mayDeliver(_ token: Int) -> Bool { lock.withLock { route == token && !standby } }

    func pinClick(at time: TimeInterval) {
        lock.withLock {
            guard standby else { return }
            click = time
            candidate = orderedFrames()
        }
    }

    /// Switches to live delivery atomically. Only the matching click can recover its longer history.
    func resume(clickAt: TimeInterval?, now: TimeInterval) -> [Frame] {
        lock.withLock {
            guard standby else { return [] }
            let matched = clickAt.map { $0 == click && (0...Self.clickLifetime).contains(now - $0) } ?? false
            let frames = matched ? candidate : orderedFrames()
            let maximumAge = matched ? Self.clickLifetime : ActiveSpeakerTiming.maximumCaptureAge
            standby = false
            route &+= 1
            clearFrames()
            return frames.filter {
                guard let start = $0.timing.capturedAt else { return false }
                return (0...maximumAge).contains(now - start)
            }
        }
    }

    private func orderedFrames() -> [Frame] {
        (0..<Self.frameCount).compactMap { ring[(next + $0) % Self.frameCount] }
    }

    private func clearFrames() {
        ring = Array(repeating: nil, count: Self.frameCount)
        next = 0
        click = nil
        candidate.removeAll(keepingCapacity: true)
        lastArrival = nil
    }
}
