import Foundation

/// Preserves PCM sample positions and checks continuity only on the source clock.
struct AudioFrameTimestampTimeline {
    private struct SourceSpan {
        let startOffset: TimeInterval
        let endOffset: TimeInterval
        let capturedAt: TimeInterval?
        let continuity: Int
        let clockID: AudioCaptureClockID
    }

    private struct FrameSpan {
        var byteCount: Int
        var startedAt: TimeInterval?
        let continuity: Int
        let clockID: AudioCaptureClockID
    }

    /// Allows clock-conversion rounding within two target samples, not a new frame.
    private static let continuityTolerance = 2 / AudioCaptureEngine.sampleRate
    private static let discontinuityGuard = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    private static let maximumSourceSpans = 128
    private static let bytesPerSample = MemoryLayout<Int16>.size

    private var sourceSpans: [SourceSpan] = []
    private var frameSpans: [FrameSpan] = []
    private var inputOffset: TimeInterval = 0
    private var outputSampleCount: Int64 = 0
    private var previousInputEnd: TimeInterval?
    private var previousClockID: AudioCaptureClockID?
    private var untrustedUntilOffset: TimeInterval = 0
    private var continuity = 0
    private var suppressed = false

    /// Resets metadata at start/stop/format changes, preserving unknown partial bytes.
    ///
    /// Args:
    ///   bufferedByteCount: Existing PCM partial frame whose old timing is discarded.
    ///   suppressUntilConverterReset: Whether converter state has become untraceable.
    mutating func reset(bufferedByteCount: Int = 0, suppressUntilConverterReset: Bool = false) {
        sourceSpans.removeAll(keepingCapacity: true)
        frameSpans.removeAll(keepingCapacity: true)
        inputOffset = 0
        outputSampleCount = 0
        previousInputEnd = nil
        previousClockID = nil
        untrustedUntilOffset = 0
        continuity &+= 1
        suppressed = suppressUntilConverterReset
        if bufferedByteCount > 0 {
            frameSpans.append(FrameSpan(byteCount: bufferedByteCount, startedAt: nil,
                                        continuity: continuity, clockID: .uptime))
        }
    }

    /// Records only audio actually handed to the converter's input callback.
    ///
    /// Args:
    ///   sampleCount: Input samples in this source buffer.
    ///   sampleRate: Actual input format rate, before resampling.
    ///   capturedAt: Original source PTS of its first sample, before host-clock conversion.
    ///   clockID: Capture graph and monotonic source-clock epoch owning these samples.
    ///   historyDuration: Converter filter context that can cross a source discontinuity.
    mutating func appendInput(sampleCount: Int, sampleRate: Double, capturedAt: TimeInterval?,
                              historyDuration: TimeInterval, clockID: AudioCaptureClockID = .uptime) {
        guard !suppressed else { return }
        guard sampleCount > 0, sampleRate.isFinite, sampleRate > 0,
              historyDuration.isFinite, historyDuration >= 0 else {
            suppressed = true
            sourceSpans.removeAll(keepingCapacity: true)
            return
        }
        let duration = Double(sampleCount) / sampleRate
        let timestamp = capturedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let followsPrevious = previousClockID == clockID && (timestamp.flatMap { time in
            previousInputEnd.map { abs(time - $0) <= Self.continuityTolerance }
        } ?? false)
        if inputOffset > 0, !followsPrevious {
            continuity &+= 1
            untrustedUntilOffset = inputOffset + max(historyDuration, Self.discontinuityGuard)
        }
        let endOffset = inputOffset + duration
        guard endOffset.isFinite else {
            suppressed = true
            sourceSpans.removeAll(keepingCapacity: true)
            return
        }
        sourceSpans.append(SourceSpan(startOffset: inputOffset, endOffset: endOffset,
                                      capturedAt: timestamp, continuity: continuity, clockID: clockID))
        inputOffset = endOffset
        previousInputEnd = timestamp.map { $0 + duration }
        previousClockID = clockID
        if sourceSpans.count > Self.maximumSourceSpans {
            // A converter that keeps accepting input without output cannot grow metadata forever.
            sourceSpans.removeAll(keepingCapacity: true)
            suppressed = true
        }
    }

    /// Associates converted samples with their original source interval, including backlog.
    ///
    /// Args:
    ///   sampleCount: Actual samples emitted by this conversion, after resampling.
    mutating func appendOutput(sampleCount: Int) {
        guard sampleCount > 0 else { return }
        let startOffset = Double(outputSampleCount) / AudioCaptureEngine.sampleRate
        let addition = outputSampleCount.addingReportingOverflow(Int64(sampleCount))
        if addition.overflow { suppressed = true }
        let endOffset = addition.overflow
            ? startOffset : Double(addition.partialValue) / AudioCaptureEngine.sampleRate
        let stamp = suppressed ? nil : timestamp(startOffset: startOffset, endOffset: endOffset)
        frameSpans.append(FrameSpan(byteCount: sampleCount * Self.bytesPerSample,
                                   startedAt: stamp?.time, continuity: stamp?.continuity ?? continuity,
                                   clockID: stamp?.clockID ?? previousClockID ?? .uptime))
        if !addition.overflow { outputSampleCount = addition.partialValue }
        sourceSpans.removeAll { $0.endOffset <= endOffset }
    }

    /// Consumes the exact same bytes as a complete PCM frame without joining time gaps.
    ///
    /// Args:
    ///   byteCount: Complete 20ms frame size consumed from the existing audio buffer.
    /// Returns:
    ///   Its original source PTS only when every part belongs to one continuous clock epoch.
    mutating func takeFrame(byteCount: Int) -> AudioSourceTimestamp? {
        var remaining = byteCount
        var firstTime: TimeInterval?
        var expectedTime: TimeInterval?
        var expectedContinuity: Int?
        var clockID: AudioCaptureClockID?
        var valid = true
        while remaining > 0 {
            guard !frameSpans.isEmpty else {
                suppressed = true
                return nil
            }
            var span = frameSpans[0]
            let consumed = min(remaining, span.byteCount)
            let duration = Double(consumed / Self.bytesPerSample) / AudioCaptureEngine.sampleRate
            if let time = span.startedAt {
                if remaining == byteCount { firstTime = time }
                if let expectedTime, abs(time - expectedTime) > Self.continuityTolerance { valid = false }
                expectedTime = time + duration
                span.startedAt = time + duration
            } else {
                valid = false
            }
            if let expectedContinuity, expectedContinuity != span.continuity { valid = false }
            if let clockID, clockID != span.clockID { valid = false }
            clockID = span.clockID
            expectedContinuity = span.continuity
            span.byteCount -= consumed
            remaining -= consumed
            if span.byteCount == 0 { frameSpans.removeFirst() }
            else { frameSpans[0] = span }
        }
        guard valid, let firstTime, let clockID else { return nil }
        return AudioSourceTimestamp(time: firstTime, clockID: clockID)
    }

    /// Looks up output positions in the bounded source timeline rather than callback time.
    ///
    /// Args:
    ///   startOffset: Cumulative output start, in seconds from converter initialization.
    ///   endOffset: Cumulative output end on that same virtual sample timeline.
    /// Returns:
    ///   Capture start and continuity marker, or nil across unknown/gapped input.
    private func timestamp(startOffset: TimeInterval, endOffset: TimeInterval)
        -> (time: TimeInterval, continuity: Int, clockID: AudioCaptureClockID)? {
        guard startOffset >= untrustedUntilOffset, endOffset > startOffset,
              endOffset <= inputOffset + Self.continuityTolerance else { return nil }
        var firstTime: TimeInterval?
        var intervalContinuity: Int?
        var clockID: AudioCaptureClockID?
        var coveredUntil = startOffset
        for span in sourceSpans where span.endOffset > startOffset && span.startOffset < endOffset {
            guard span.startOffset <= coveredUntil + Self.continuityTolerance,
                  let capturedAt = span.capturedAt else { return nil }
            let overlapStart = max(startOffset, span.startOffset)
            let captureTime = capturedAt + overlapStart - span.startOffset
            if firstTime == nil { firstTime = captureTime - (overlapStart - startOffset) }
            if let intervalContinuity, intervalContinuity != span.continuity { return nil }
            if let clockID, clockID != span.clockID { return nil }
            if let firstTime,
               abs(captureTime - (firstTime + overlapStart - startOffset)) > Self.continuityTolerance { return nil }
            intervalContinuity = span.continuity
            clockID = span.clockID
            coveredUntil = min(span.endOffset, endOffset)
        }
        guard coveredUntil >= endOffset - Self.continuityTolerance,
              let firstTime, let intervalContinuity, let clockID else { return nil }
        return (time: firstTime, continuity: intervalContinuity, clockID: clockID)
    }
}
