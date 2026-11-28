import Foundation

/// Selects real synchronized model inputs without opening devices or authorizing speech.
enum ActiveSpeakerInputSelection {
    /// Retains one proven input window only until its original capture time expires.
    struct VideoReadiness {
        private var latestWindowEndedAt: TimeInterval?

        /// Records a usable input without letting repeated display polls renew stale evidence.
        ///
        /// Args:
        ///   endedAt: Last model-frame capture time, projected with the window's audio clock.
        ///   now: Current monotonic uptime.
        ///   maximumAge: Existing model input freshness limit.
        mutating func observeWindow(endedAt: TimeInterval, now: TimeInterval, maximumAge: TimeInterval) {
            guard endedAt.isFinite, endedAt >= 0, now.isFinite, now >= endedAt,
                  maximumAge.isFinite, maximumAge > 0, now - endedAt <= maximumAge else { return }
            latestWindowEndedAt = max(latestWindowEndedAt ?? endedAt, endedAt)
        }

        /// Checks the captured window's age independently of the current audio/video callback phase.
        ///
        /// Args:
        ///   now: Current monotonic uptime; backwards and invalid clocks cannot claim readiness.
        ///   maximumAge: Existing model capture-age limit.
        /// Returns:
        ///   Whether a real recent input was observed, without proving speech.
        func isReady(now: TimeInterval, maximumAge: TimeInterval) -> Bool {
            guard let latestWindowEndedAt, now.isFinite, now >= latestWindowEndedAt,
                  maximumAge.isFinite, maximumAge > 0 else { return false }
            return now - latestWindowEndedAt <= maximumAge
        }
    }

    /// Bounds both alignment work and the accepted capture-time error.
    struct VideoConfiguration: Equatable, Sendable {
        let frameCount: Int
        let frameInterval: TimeInterval
        let maximumDeviation: TimeInterval
        let maximumBufferedFrames: Int

        var isValid: Bool {
            frameCount > 0 && maximumBufferedFrames >= frameCount
                && frameInterval.isFinite && frameInterval > 0
                && maximumDeviation.isFinite && maximumDeviation >= 0
                && maximumDeviation < frameInterval
        }
    }

    /// Requires several complete energetic subframes, excluding isolated sample spikes.
    struct EnergyConfiguration: Equatable, Sendable {
        let frameSampleCount: Int
        let minimumConsecutiveFrames: Int
        let minimumFrameRMS: Double
        let maximumSamples: Int

        var isValid: Bool {
            frameSampleCount > 1 && minimumConsecutiveFrames >= 2
                && maximumSamples / frameSampleCount >= minimumConsecutiveFrames
                && minimumFrameRMS.isFinite && minimumFrameRMS > 0
        }
    }

    /// Checks input readiness using the same distinct-frame assignment required for inference.
    ///
    /// Args:
    ///   timestamps: Original face-crop times retained by the current source generation.
    ///   windowStartedAt: Actual audio-window start projected with its single capture-clock snapshot.
    ///   now: Current uptime, used to reject stale or future windows.
    ///   maximumAge: Existing model capture-age limit.
    ///   configuration: Actual model cadence, frame count, and alignment tolerance.
    /// Returns:
    ///   Whether a fresh complete video window exists; this never proves speech or admits capture.
    static func hasRecentVideoWindow(
        timestamps: [TimeInterval], windowStartedAt: TimeInterval,
        now: TimeInterval, maximumAge: TimeInterval,
        configuration: VideoConfiguration
    ) -> Bool {
        guard configuration.isValid, now.isFinite, now >= 0,
              maximumAge.isFinite, maximumAge > 0,
              let latest = timestamps.last, latest.isFinite, latest <= now,
              now - latest <= maximumAge else { return false }
        let end = windowStartedAt + Double(configuration.frameCount - 1) * configuration.frameInterval
        guard end.isFinite, end <= now, now - end <= maximumAge else { return false }
        return videoFrameIndices(timestamps: timestamps, windowStartedAt: windowStartedAt,
                                 configuration: configuration) != nil
    }

    /// Finds a complete ordered assignment with the smallest total capture-time error.
    ///
    /// Args:
    ///   timestamps: Strictly increasing original capture times from one source generation.
    ///   windowStartedAt: Capture time of the first requested model frame.
    ///   configuration: Fixed model cadence, error tolerance, and buffer bound.
    /// Returns:
    ///   Distinct source indices in model order, or nil when no complete valid assignment exists.
    ///   Every chosen frame remains within the configured error; no frame is synthesized.
    static func videoFrameIndices(
        timestamps: [TimeInterval], windowStartedAt: TimeInterval,
        configuration: VideoConfiguration
    ) -> [Int]? {
        guard configuration.isValid,
              timestamps.count >= configuration.frameCount,
              timestamps.count <= configuration.maximumBufferedFrames,
              windowStartedAt.isFinite, windowStartedAt >= 0,
              timestamps.allSatisfy({ $0.isFinite && $0 >= 0 }),
              zip(timestamps, timestamps.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else { return nil }
        let lastDesired = windowStartedAt
            + Double(configuration.frameCount - 1) * configuration.frameInterval
        guard lastDesired.isFinite else { return nil }

        let rowWidth = timestamps.count + 1
        var previousCosts = Array(repeating: 0.0, count: rowWidth)
        var selections = Array(
            repeating: Array(repeating: false, count: rowWidth), count: configuration.frameCount
        )
        for targetIndex in 0..<configuration.frameCount {
            let desired = windowStartedAt + Double(targetIndex) * configuration.frameInterval
            var costs = Array(repeating: Double.infinity, count: rowWidth)
            for sourceCount in 1...timestamps.count {
                costs[sourceCount] = costs[sourceCount - 1]
                let deviation = abs(timestamps[sourceCount - 1] - desired)
                guard deviation <= configuration.maximumDeviation,
                      previousCosts[sourceCount - 1].isFinite else { continue }
                let matchingCost = previousCosts[sourceCount - 1] + deviation
                if matchingCost < costs[sourceCount] {
                    costs[sourceCount] = matchingCost
                    selections[targetIndex][sourceCount] = true
                }
            }
            previousCosts = costs
        }
        guard previousCosts[timestamps.count].isFinite else { return nil }

        var indices: [Int] = []
        indices.reserveCapacity(configuration.frameCount)
        var remainingTargets = configuration.frameCount
        var remainingSources = timestamps.count
        while remainingTargets > 0, remainingSources > 0 {
            if selections[remainingTargets - 1][remainingSources] {
                indices.append(remainingSources - 1)
                remainingTargets -= 1
            }
            remainingSources -= 1
        }
        guard remainingTargets == 0 else { return nil }
        return indices.reversed()
    }

    /// Screens quiet model windows without diluting a short phrase in surrounding silence.
    ///
    /// Args:
    ///   samples: Contiguous original mono PCM16 samples from one inference window.
    ///   configuration: Complete subframe size, RMS floor, continuity requirement, and input bound.
    /// Returns:
    ///   Whether enough consecutive complete subframes contain energy to attempt inference.
    ///   This result never authorizes recording; audiovisual and recording-energy checks still apply.
    static func hasSustainedEnergy<Samples: RandomAccessCollection>(
        _ samples: Samples, configuration: EnergyConfiguration
    ) -> Bool where Samples.Element == Int16 {
        guard configuration.isValid, samples.count <= configuration.maximumSamples,
              samples.count / configuration.frameSampleCount >= configuration.minimumConsecutiveFrames
        else { return false }
        let requiredEnergy = configuration.minimumFrameRMS * configuration.minimumFrameRMS
            * Double(configuration.frameSampleCount)
        guard requiredEnergy.isFinite else { return false }
        var consecutiveFrames = 0
        var start = samples.startIndex
        for _ in 0..<(samples.count / configuration.frameSampleCount) {
            let end = samples.index(start, offsetBy: configuration.frameSampleCount)
            let energy = samples[start..<end].reduce(0.0) {
                $0 + Double($1) * Double($1)
            }
            consecutiveFrames = energy >= requiredEnergy ? consecutiveFrames + 1 : 0
            if consecutiveFrames >= configuration.minimumConsecutiveFrames { return true }
            start = end
        }
        return false
    }
}
