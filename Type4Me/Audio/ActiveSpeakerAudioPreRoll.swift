import Foundation

/// Selects original PCM by capture time without dropping the frame containing onset.
enum ActiveSpeakerAudioPreRoll {
    /// A clipped positive interval can lose at most one sample at each rounded boundary.
    static let maximumRoundingSamplesPerSpeakingFrame = 2
    /// Selects only actual positive speaking-frame samples, excluding lead-in and negative holes.
    ///
    /// Args:
    ///   data: Original mono PCM16 bytes from one monitor frame.
    ///   startedAt: Actual capture uptime of this frame's first sample.
    ///   speakingFrameTimes: Ordered, distinct positive model-frame times from one window.
    ///   notBefore: Hard capture lower boundary for the current admitted utterance.
    ///   now: Current capture time, never a new timestamp for older samples.
    ///   samplesPerSecond: Source sample rate expressed in the evidence window's uptime clock.
    ///   frameInterval: Positive model-frame duration on that same uptime clock.
    /// Returns:
    ///   Original samples inside the union of positive model frames, or nil without eligible data.
    static func speakingAudio(
        _ data: Data, startedAt: TimeInterval, speakingFrameTimes: [TimeInterval],
        notBefore: TimeInterval, now: TimeInterval,
        samplesPerSecond: Double = Double(ActiveSpeakerMFCC.sampleRate),
        frameInterval: TimeInterval = ActiveSpeakerPrediction.frameInterval
    ) -> Data? {
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size),
              startedAt.isFinite, startedAt >= 0, notBefore.isFinite, notBefore >= 0,
              now.isFinite, now >= notBefore, !speakingFrameTimes.isEmpty,
              samplesPerSecond.isFinite, samplesPerSecond > 0,
              frameInterval.isFinite, frameInterval > 0,
              speakingFrameTimes.count <= ActiveSpeakerPrediction.maximumFrameCount,
              speakingFrameTimes.allSatisfy({ $0.isFinite && $0 >= notBefore && $0 <= now }),
              zip(speakingFrameTimes, speakingFrameTimes.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else { return nil }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        var selected = Data()
        var selectedThrough = 0
        for time in speakingFrameTimes {
            let startOffset = max(0, (max(notBefore, time) - startedAt) * samplesPerSecond)
            let endOffset = min(Double(sampleCount),
                (min(now, time + frameInterval) - startedAt) * samplesPerSecond)
            guard startOffset < Double(sampleCount), endOffset > 0 else { continue }
            let first = max(selectedThrough, Int(ceil(startOffset)))
            let end = Int(floor(endOffset))
            guard first < end else { continue }
            selected.append(data.subdata(in: first * MemoryLayout<Int16>.size..<end * MemoryLayout<Int16>.size))
            selectedThrough = end
        }
        return selected.isEmpty ? nil : selected
    }

    /// Trims only samples preceding the authorized attention and speech boundary.
    ///
    /// Args:
    ///   data: Original mono PCM16 little-endian bytes from one monitor frame.
    ///   startedAt: Actual first-sample uptime, rather than callback delivery time.
    ///   notBefore: Earliest authorized sample time for this utterance.
    ///   notAfter: Optional exclusive capture boundary for a speaking energy check.
    ///   samplesPerSecond: Source sample rate expressed in the evidence window's uptime clock.
    /// Returns:
    ///   The original eligible samples, or nil for invalid or wholly earlier audio.
    static func audio(
        _ data: Data, startedAt: TimeInterval, notBefore: TimeInterval, notAfter: TimeInterval? = nil,
        samplesPerSecond: Double = Double(ActiveSpeakerMFCC.sampleRate)
    ) -> Data? {
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size),
              startedAt.isFinite, startedAt >= 0, notBefore.isFinite, notBefore >= 0,
              samplesPerSecond.isFinite, samplesPerSecond > 0 else { return nil }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        let sampleOffset = max(0, (notBefore - startedAt) * samplesPerSecond)
        guard sampleOffset < Double(sampleCount) else { return nil }
        let firstSample = Int(ceil(sampleOffset))
        let endSample: Int
        if let notAfter {
            guard notAfter.isFinite, notAfter > startedAt else { return nil }
            endSample = Int(min(Double(sampleCount), floor((notAfter - startedAt) * samplesPerSecond)))
        } else { endSample = sampleCount }
        guard firstSample < endSample else { return nil }
        return Data(data.dropFirst(firstSample * MemoryLayout<Int16>.size)
            .prefix((endSample - firstSample) * MemoryLayout<Int16>.size))
    }
}
