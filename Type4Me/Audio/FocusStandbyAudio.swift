import Foundation

/// Keeps as much microphone context as the camera, without waking the main actor in standby.
final class FocusStandbyAudio: @unchecked Sendable {
    struct Frame {
        let data: Data
        let timing: CapturedAudioFrameTiming
    }

    struct Promotion {
        let frames: [Frame]
        /// Older original PCM retained only for one pending click, never passed to the model.
        let earlierUtteranceFrames: [Frame]
        /// Only a matching click on this capture route can include speech preceding focus.
        let clickAudioStart: TimeInterval?
    }

    static let frameCount = Int(ceil(ActiveSpeakerTiming.maximumContextDuration / ActiveSpeakerTiming.packetDuration))
    static let clickLifetime = ActiveSpeakerTiming.pendingUtteranceDuration
    static let clickLeadIn: TimeInterval = 0.080
    private let lock = NSLock()
    private var owner: Int?
    private var standby = false
    private var route = 0
    private var ring = [Frame?](repeating: nil, count: frameCount)
    private var next = 0
    private var count = 0
    private var inputTiming = ActiveSpeakerInputTiming.standard25
    private var latestVideo: TimeInterval?
    private var click: TimeInterval?
    private var evictedClickFrames: [Frame] = []
    private var lastArrival: Date?

    var lastFrameAt: Date? { lock.withLock { lastArrival } }

    /// Only capture times cross between the two streams. Standby PCM stays on the capture queue.
    func observeVideo(at time: TimeInterval, inputTiming: ActiveSpeakerInputTiming) -> TimeInterval? {
        lock.withLock {
            self.inputTiming = inputTiming
            guard standby else { return nil }
            latestVideo = time
            let latestAudio = ring[(next + Self.frameCount - 1) % Self.frameCount]?.timing.capturedAt
            return ActiveSpeakerTiming.contextDuration(for: inputTiming, newest: time, otherStream: latestAudio, click: click)
        }
    }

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
            guard let timing, let captureTime = timing.capturedAt,
                  data.count == AudioCaptureEngine.samplesPerFrame * MemoryLayout<Int16>.size else {
                clearFrames()
                return nil
            }
            let previous = ring[(next + Self.frameCount - 1) % Self.frameCount]
            if let previous, previous.timing.clock.id != timing.clock.id
                || abs(timing.sourceStartedAt - previous.timing.sourceStartedAt - ActiveSpeakerTiming.packetDuration)
                    > ActiveSpeakerTiming.audioContinuityTolerance {
                clearFrames()
            }
            if let click, captureTime - click > Self.clickLifetime {
                self.click = nil
                evictedClickFrames.removeAll()
            }
            let duration = ActiveSpeakerTiming.contextDuration(for: inputTiming, newest: captureTime,
                                                               otherStream: latestVideo, click: click)
            let capacity = min(Self.frameCount, Int(ceil(duration / ActiveSpeakerTiming.packetDuration)))
            while count >= capacity {
                let oldest = (next + Self.frameCount - count) % Self.frameCount
                if let click, let evicted = ring[oldest],
                   let end = timing.clock.uptime(for: evicted.timing.sourceStartedAt + ActiveSpeakerTiming.packetDuration),
                   end > click - Self.clickLeadIn {
                    evictedClickFrames.append(evicted)
                }
                ring[oldest] = nil
                count -= 1
            }
            let frame = Frame(data: data, timing: timing)
            ring[next] = frame
            next = (next + 1) % Self.frameCount
            count += 1
            lastArrival = Date()
            return nil
        }
    }

    func mayDeliver(_ token: Int) -> Bool { lock.withLock { route == token && !standby } }

    func pinClick(at time: TimeInterval) {
        lock.withLock {
            guard standby else { return }
            click = time
            evictedClickFrames.removeAll()
        }
    }

    /// Transfers one bounded capture interval. Model context and the eligible utterance start
    /// have independent bounds; a keyboard focus or superseded click only gets model context.
    func resume(clickAt: TimeInterval?, now: TimeInterval) -> Promotion {
        lock.withLock {
            let empty = Promotion(frames: [], earlierUtteranceFrames: [], clickAudioStart: nil)
            guard standby else { return empty }
            let clickStart = clickAt.flatMap { time -> TimeInterval? in
                guard time == click, (0...Self.clickLifetime).contains(now - time) else { return nil }
                return max(0, time - Self.clickLeadIn)
            }
            let frames = orderedFrames()
            var earlier = clickStart == nil ? [] : evictedClickFrames
            standby = false
            route &+= 1
            clearFrames()
            guard let clock = frames.last?.timing.clock, let last = frames.last?.timing.capturedAt,
                  (0...ActiveSpeakerTiming.maximumCaptureAge).contains(now - last) else {
                return empty
            }
            var context: [Frame] = []
            for frame in frames {
                guard let start = frame.timing.capturedAt(using: clock), start <= now,
                      let end = clock.uptime(for: frame.timing.sourceStartedAt + ActiveSpeakerTiming.packetDuration) else { continue }
                if end > now - ActiveSpeakerTiming.maximumContextDuration {
                    context.append(frame)
                } else if let clickStart, end > clickStart {
                    earlier.append(frame)
                }
            }
            return Promotion(frames: context, earlierUtteranceFrames: earlier, clickAudioStart: clickStart)
        }
    }

    private func orderedFrames() -> [Frame] {
        (0..<Self.frameCount).compactMap { ring[(next + $0) % Self.frameCount] }
    }

    private func clearFrames() {
        ring = Array(repeating: nil, count: Self.frameCount)
        next = 0
        count = 0
        latestVideo = nil
        click = nil
        evictedClickFrames.removeAll()
        lastArrival = nil
    }
}
