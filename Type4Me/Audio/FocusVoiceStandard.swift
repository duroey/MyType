import Foundation

/// One confirmed normal speaking level for each microphone, in PCM16 RMS units.
enum FocusVoiceStandard {
    struct Sample: Sendable {
        let deviceUID: String
        let rms: Float
    }

    private static let storageKey = "tf_focusVoiceStandardByDevice"
    private static let onsetRatio: Float = 0.6

    static func openingThreshold(
        deviceUID: String?, acousticMode: FocusAcousticMode, defaults: UserDefaults = .standard
    ) -> Float? {
        guard let deviceUID, let value = defaults.dictionary(forKey: storageKey)?[deviceUID] as? NSNumber else { return nil }
        let level = value.floatValue
        guard isValid(level) else { return nil }
        let minimum = acousticMode == .quiet
            ? QuietWakeupConfiguration.minimumThreshold : RecognitionSession.autoStopMinRMSThreshold
        return max(minimum, level * onsetRatio)
    }

    @MainActor @discardableResult
    static func record(_ sample: Sample, defaults: UserDefaults = .standard) -> Bool {
        guard !sample.deviceUID.isEmpty, isValid(sample.rms) else { return false }
        var saved = defaults.dictionary(forKey: storageKey) ?? [:]
        if let value = saved[sample.deviceUID] as? NSNumber, isValid(value.floatValue) { return false }
        saved[sample.deviceUID] = Double(sample.rms)
        defaults.set(saved, forKey: storageKey)
        return true
    }

    /// Averages the utterance's active frames using its own energy distribution as the reference.
    /// Each original PCM frame is counted once, even when buffered chunks split a frame.
    static func speechLevel(in chunks: [Data]) -> Float? {
        var levels: [Float] = []
        var tail = Data()
        let frameBytes = AudioCaptureEngine.frameByteSize
        for chunk in chunks {
            if tail.isEmpty {
                appendLevels(from: chunk, frameBytes: frameBytes, levels: &levels, tail: &tail)
            } else {
                tail.append(chunk)
                let joined = tail
                appendLevels(from: joined, frameBytes: frameBytes, levels: &levels, tail: &tail)
            }
        }
        let sorted = levels.sorted()
        guard !sorted.isEmpty else { return nil }
        let strong = sorted[Int(Double(sorted.count - 1) * 0.90)]
        let minimum = max(QuietWakeupConfiguration.minimumThreshold, strong * 0.5)
        let active = sorted.drop { $0 < minimum }
        // A click or a few unusually loud frames cannot establish the standard.
        guard active.count >= 12 else { return nil }
        let central = active.dropLast(active.count / 20)
        return central.reduce(0, +) / Float(central.count)
    }

    private static func appendLevels(
        from data: Data, frameBytes: Int, levels: inout [Float], tail: inout Data
    ) {
        var offset = data.startIndex
        while data.endIndex - offset >= frameBytes {
            let end = offset + frameBytes
            levels.append(AudioCaptureEngine.pcm16FrameStats(from: data[offset..<end]).rms)
            offset = end
        }
        tail = Data(data[offset...])
    }

    private static func isValid(_ rms: Float) -> Bool {
        rms.isFinite && rms > 0 && rms <= Float(Int16.max) + 1
    }
}
