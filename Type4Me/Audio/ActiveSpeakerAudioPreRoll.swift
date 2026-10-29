import Foundation

/// Selects original PCM by capture time without dropping the frame containing onset.
enum ActiveSpeakerAudioPreRoll {
    /// Trims only samples preceding the authorized attention and speech boundary.
    ///
    /// Args:
    ///   data: Original mono PCM16 little-endian bytes from one monitor frame.
    ///   startedAt: Actual first-sample uptime, rather than callback delivery time.
    ///   notBefore: Earliest authorized sample time for this utterance.
    ///   notAfter: Optional exclusive capture boundary for a speaking energy check.
    /// Returns:
    ///   The original eligible samples, or nil for invalid or wholly earlier audio.
    static func audio(
        _ data: Data, startedAt: TimeInterval, notBefore: TimeInterval, notAfter: TimeInterval? = nil
    ) -> Data? {
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size),
              startedAt.isFinite, startedAt >= 0, notBefore.isFinite, notBefore >= 0 else { return nil }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        let sampleOffset = max(0, (notBefore - startedAt) * Double(ActiveSpeakerMFCC.sampleRate))
        guard sampleOffset < Double(sampleCount) else { return nil }
        let firstSample = Int(ceil(sampleOffset))
        let endSample: Int
        if let notAfter {
            guard notAfter.isFinite, notAfter > startedAt else { return nil }
            endSample = Int(min(Double(sampleCount), floor((notAfter - startedAt) * Double(ActiveSpeakerMFCC.sampleRate))))
        } else { endSample = sampleCount }
        guard firstSample < endSample else { return nil }
        return Data(data.dropFirst(firstSample * MemoryLayout<Int16>.size)
            .prefix((endSample - firstSample) * MemoryLayout<Int16>.size))
    }
}
