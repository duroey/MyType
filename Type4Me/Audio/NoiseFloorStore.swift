import Foundation
import os

struct NoiseFloorSnapshot: Sendable {
    let noiseFloor: Float
    let threshold: Float
    let samples: Int
    let source: String
    let measuredAt: Date
}

struct NoiseFloorCalibrationResult: Sendable {
    let success: Bool
    let enabled: Bool
    let samples: Int
    let noiseFloor: Float?
    let threshold: Float
    let duration: TimeInterval
    let message: String?
    let error: String?
    var run: NoiseFloorCalibrationRun?
}

enum NoiseFloorStore {
    private struct SourceSnapshot {
        let measurement: NoiseFloorSnapshot
        let companionDeviceUID: String?
    }
    private static let state = OSAllocatedUnfairLock<SourceSnapshot?>(initialState: nil)

    /// Returns the latest shared noise-floor snapshot.
    ///
    /// Returns:
    ///   The most recent calibrated noise floor, or nil when no calibration has
    ///   completed for the current source mode and companion device in this process.
    static func snapshot() -> NoiseFloorSnapshot? {
        guard let snapshot = state.withLock({ $0 }) else { return nil }
        if HardwareCompanionInputConfiguration.isEnabled() {
            guard let uid = snapshot.companionDeviceUID,
                  uid == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid else { return nil }
        } else if snapshot.companionDeviceUID != nil {
            return nil
        }
        return snapshot.measurement
    }

    /// Drops the shared baseline after an explicit hardware source change.
    static func invalidate() {
        state.withLock { $0 = nil }
    }

    /// Stores a shared noise-floor snapshot for wakeup and silence decisions.
    ///
    /// Args:
    ///   noiseFloor: Median ambient RMS measured from 20ms audio frames.
    ///   threshold: Effective RMS threshold derived from the measured floor.
    ///   samples: Number of frames used by the measurement.
    ///   source: Short label identifying the calibration caller.
    ///   companionDeviceUID: Frozen hardware UID, or nil for an ordinary capture.
    static func update(
        noiseFloor: Float, threshold: Float, samples: Int, source: String,
        companionDeviceUID: String? = nil
    ) {
        let snapshot = NoiseFloorSnapshot(
            noiseFloor: noiseFloor,
            threshold: threshold,
            samples: samples,
            source: source,
            measuredAt: Date()
        )
        state.withLock { $0 = SourceSnapshot(measurement: snapshot, companionDeviceUID: companionDeviceUID) }
        DebugFileLogger.log(
            "noise floor updated source=\(source) floor=\(Int(noiseFloor)) threshold=\(Int(threshold)) samples=\(samples)"
        )
    }
}

enum NoiseFloorCalibrator {
    /// Optional app-owned barrier for the Focus monitor's asynchronous teardown.
    @MainActor static var waitForFocusAudioRelease: (@MainActor () async -> Bool)?
    private struct Runs {
        var active: NoiseFloorCalibrationRun?
        var latest: NoiseFloorCalibrationRun?
    }
    private static let runs = OSAllocatedUnfairLock(initialState: Runs())
    private static let fallbackThreshold: Float = 500
    private static let medianNoiseMargin: Float = 180
    private static let percentileNoiseMargin: Float = 80
    private static let madMultiplier: Float = 4
    private static let minThreshold: Float = 120

    /// Calibrates ambient RMS once if no process-local snapshot exists yet.
    ///
    /// Args:
    ///   duration: Time window in seconds used to sample ambient audio.
    ///   minSamples: Minimum number of 20ms frames required to accept the result.
    ///
    /// Returns:
    ///   Calibration result using the Python MyType response shape.
    @discardableResult
    static func calibrateIfNeeded(
        duration: TimeInterval = NoiseFloorCalibrationConfiguration.duration,
        minSamples: Int = NoiseFloorCalibrationConfiguration.requiredFrames
    ) async -> NoiseFloorCalibrationResult {
        guard FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
            return cancelledResult(duration: duration)
        }
        if let snapshot = NoiseFloorStore.snapshot() {
            return NoiseFloorCalibrationResult(
                success: true,
                enabled: true,
                samples: snapshot.samples,
                noiseFloor: snapshot.noiseFloor,
                threshold: snapshot.threshold,
                duration: duration,
                message: "底噪校准完成",
                error: nil
            )
        }
        return await calibrate(duration: duration, minSamples: minSamples, source: "startup")
    }

    /// Measures ambient RMS with a short one-shot capture session.
    ///
    /// Args:
    ///   duration: Time window in seconds used to sample ambient audio.
    ///   minSamples: Minimum number of 20ms frames required to accept the result.
    ///   source: Short label written to diagnostic logs.
    ///   acousticMode: Algorithm whose threshold is being calibrated; quiet leaves legacy learning untouched.
    ///
    /// Returns:
    ///   Calibration result using the Python MyType response shape.
    @discardableResult
    static func calibrate(
        duration: TimeInterval,
        minSamples: Int,
        source: String,
        acousticMode: FocusAcousticMode = .noisy
    ) async -> NoiseFloorCalibrationResult {
        guard FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
            return cancelledResult(duration: duration)
        }
        let run = NoiseFloorCalibrationRun()
        let started = runs.withLock { current in
            guard current.active == nil else { return false }
            current.active = run
            current.latest = run
            return true
        }
        guard started else {
            return NoiseFloorCalibrationResult(
                success: false,
                enabled: true,
                samples: 0,
                noiseFloor: nil,
                threshold: configuredFallbackThreshold(),
                duration: duration,
                message: nil,
                error: "底噪校准正在进行"
            )
        }
        defer {
            runs.withLock { current in
                if current.active === run { current.active = nil }
            }
        }

        return await withTaskCancellationHandler {
            await measure(duration: duration, minSamples: minSamples, source: source,
                          acousticMode: acousticMode, run: run)
        } onCancel: {
            run.cancel()
        }
    }

    /// Cancels the current run without racing capture setup or blocking the main actor.
    static func cancel() {
        let run = runs.withLock { $0.latest }
        run?.cancel()
    }

    /// Reports capture ownership until its cleanup has actually returned.
    static var isCalibrating: Bool { runs.withLock { $0.active != nil } }

    /// Rejects a completed result after opt-out or a newer calibration request.
    ///
    /// Args:
    ///   result: Metadata returned by this process's calibration service.
    /// Returns:
    ///   True only for the latest successful run while Auto Focus remains enabled.
    static func canApply(_ result: NoiseFloorCalibrationResult) -> Bool {
        guard result.success, FocusWakeupSettings.isEnabled(), let run = result.run else { return false }
        let isLatest = runs.withLock { $0.latest === run }
        return isLatest && run.isActive
    }

    /// Waits for calibration cleanup before another feature may take the microphone.
    ///
    /// Args:
    ///   timeout: Optional deadline capped by the existing audio lifecycle configuration.
    /// Returns:
    ///   True after the capture owner has released its device, never merely after cancellation.
    @MainActor
    static func waitUntilStopped(timeout: TimeInterval? = nil) async -> Bool {
        let configuration = FocusAudioMonitor.Configuration.load()
        let requested = timeout ?? configuration.operationTimeout
        guard requested.isFinite, requested > 0 else { return false }
        let deadline = ContinuousClock.now + .seconds(min(requested, configuration.operationTimeout))
        while isCalibrating {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: configuration.releasePollInterval) }
            catch { return false }
        }
        return !Task.isCancelled
    }

    /// Measures one owned run and rejects disabled or cancelled results at every await boundary.
    ///
    /// Args:
    ///   duration: Requested ambient sample duration.
    ///   minSamples: Required complete PCM frames.
    ///   source: Fixed diagnostic label used by the caller.
    ///   acousticMode: Algorithm captured for this calibration.
    ///   run: Cancellation owner retained until the local capture has stopped.
    /// Returns:
    ///   Measurement metadata, or a failure without applying calibration state.
    private static func measure(
        duration: TimeInterval, minSamples: Int, source: String,
        acousticMode: FocusAcousticMode, run: NoiseFloorCalibrationRun
    ) async -> NoiseFloorCalibrationResult {
        guard run.isActive, FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
            return cancelledResult(duration: duration)
        }

        if let waitForRelease = await waitForFocusAudioRelease,
           !(await waitForRelease()) {
            DebugFileLogger.log("noise floor calibration skipped: Focus microphone still busy source=\(source)")
            return NoiseFloorCalibrationResult(
                success: false,
                enabled: true,
                samples: 0,
                noiseFloor: nil,
                threshold: configuredFallbackThreshold(),
                duration: duration,
                message: nil,
                error: AudioCaptureError.converterCreationFailed.localizedDescription
            )
        }
        guard run.isActive, FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
            return cancelledResult(duration: duration)
        }

        let requiredSamples = max(minSamples, Int(ceil(duration / NoiseFloorCalibrationConfiguration.frameDuration)))
        let samples = OSAllocatedUnfairLock(initialState: [Float]())
        let captureFailure = OSAllocatedUnfairLock<AudioCaptureError?>(initialState: nil)
        let requiresCompanion = HardwareCompanionInputConfiguration.isEnabled()
        let engine = AudioCaptureEngine()
        engine.selectedDeviceUID = AudioInputDevicePreferenceStore.resolvedCachedDeviceUID()
        engine.onCaptureFailure = { error in
            captureFailure.withLock { $0 = error }
            run.cancel()
        }
        engine.onAudioFrame = { frame in
            guard run.isActive,
                  frame.count == AudioCaptureEngine.samplesPerFrame * MemoryLayout<Int16>.size else { return }
            let rms = rms16(frame)
            samples.withLock { values in
                if values.count < requiredSamples { values.append(rms) }
            }
        }
        var captureStopped = false
        let capturedDeviceUID: String?
        defer { if !captureStopped { engine.stop() } }

        do {
            guard run.isActive, FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
                return cancelledResult(duration: duration)
            }
            try engine.start()
            capturedDeviceUID = engine.capturedDeviceUID
            guard HardwareCompanionInputConfiguration.isEnabled() == requiresCompanion else {
                return cancelledResult(duration: duration)
            }
            DebugFileLogger.log("noise floor calibration started source=\(source) duration=\(duration)s")
        } catch {
            DebugFileLogger.log("noise floor calibration failed to start source=\(source): \(error)")
            return NoiseFloorCalibrationResult(
                success: false,
                enabled: true,
                samples: 0,
                noiseFloor: nil,
                threshold: configuredFallbackThreshold(),
                duration: duration,
                message: nil,
                error: L("底噪校准失败：", "Ambient calibration failed: ") + error.localizedDescription
            )
        }

        let completedWait = await run.waitForSamples(
            requiredCount: requiredSamples,
            timeout: duration + NoiseFloorCalibrationConfiguration.audioInterruptionDelay,
            sampleCount: { samples.withLock { $0.count } }
        )
        engine.stop()
        captureStopped = true
        if let failure = captureFailure.withLock({ $0 }) {
            return NoiseFloorCalibrationResult(
                success: false, enabled: true, samples: samples.withLock { $0.count }, noiseFloor: nil,
                threshold: configuredFallbackThreshold(), duration: duration,
                message: nil, error: failure.localizedDescription
            )
        }
        guard run.isActive, FocusWakeupSettings.isEnabled(), !Task.isCancelled else {
            return cancelledResult(duration: duration)
        }
        guard HardwareCompanionInputConfiguration.isEnabled() == requiresCompanion,
              !requiresCompanion || (capturedDeviceUID != nil
                && capturedDeviceUID == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid) else {
            return cancelledResult(duration: duration)
        }

        let values = samples.withLock { $0 }
        guard completedWait, values.count >= requiredSamples else {
            DebugFileLogger.log("noise floor calibration skipped source=\(source) samples=\(values.count)")
            return NoiseFloorCalibrationResult(
                success: false,
                enabled: true,
                samples: values.count,
                noiseFloor: nil,
                threshold: configuredFallbackThreshold(),
                duration: duration,
                message: nil,
                error: "采样帧不足，已继续使用配置默认阈值"
            )
        }
        let calibration = calibrationStatistics(for: values)
        let floor = calibration.noiseFloor
        let threshold = acousticMode == .quiet
            ? (QuietWakeupGate.calibratedThreshold(samples: values) ?? calibration.threshold) : calibration.threshold
        // Serialize committing metadata with the main-actor setting change. A
        // cancelled run stays revoked even if Auto Focus is immediately enabled again.
        let committed = await MainActor.run {
            guard FocusWakeupSettings.isEnabled(), !Task.isCancelled,
                  HardwareCompanionInputConfiguration.isEnabled() == requiresCompanion,
                  !requiresCompanion || (capturedDeviceUID != nil
                    && capturedDeviceUID == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid) else {
                return false
            }
            return run.commitIfActive {
                if acousticMode == .noisy {
                    FocusWakeupLearningStore.resetForNoiseCalibration()
                    NoiseFloorStore.update(
                        noiseFloor: floor, threshold: threshold, samples: values.count, source: source,
                        companionDeviceUID: requiresCompanion ? capturedDeviceUID : nil
                    )
                }
            }
        }
        guard committed, run.isActive, !Task.isCancelled else { return cancelledResult(duration: duration) }
        DebugFileLogger.log(
            "noise floor stats source=\(source) median=\(Int(calibration.noiseFloor)) p95=\(Int(calibration.p95)) mad=\(Int(calibration.mad)) threshold=\(Int(threshold))"
        )
        return NoiseFloorCalibrationResult(
            success: true,
            enabled: true,
            samples: values.count,
            noiseFloor: floor,
            threshold: threshold,
            duration: duration,
            message: "底噪校准完成",
            error: nil,
            run: run
        )
    }

    /// Returns fixed failure metadata without opening a device or altering saved thresholds.
    ///
    /// Args:
    ///   duration: Requested measurement duration retained for the calling UI.
    /// Returns:
    ///   A cancelled result suitable for a hidden or disabled child control.
    private static func cancelledResult(duration: TimeInterval) -> NoiseFloorCalibrationResult {
        NoiseFloorCalibrationResult(
            success: false, enabled: false, samples: 0, noiseFloor: nil,
            threshold: configuredFallbackThreshold(), duration: duration,
            message: nil, error: L("校准已取消", "Calibration cancelled")
        )
    }

    /// Computes robust ambient calibration statistics from RMS samples.
    ///
    /// Args:
    ///   values: RMS samples collected during calibration.
    ///
    /// Returns:
    ///   Noise floor, p95, MAD, and effective threshold.
    nonisolated static func calibrationStatistics(
        for values: [Float]
    ) -> (noiseFloor: Float, p95: Float, mad: Float, threshold: Float) {
        let stats = noiseStats(values)
        let threshold = max(
            stats.median + medianNoiseMargin,
            stats.p95 + percentileNoiseMargin,
            stats.median + stats.mad * madMultiplier,
            minThreshold
        )
        return (
            noiseFloor: stats.median,
            p95: stats.p95,
            mad: stats.mad,
            threshold: threshold
        )
    }

    /// Reads the configured fallback threshold used when calibration fails.
    ///
    /// Returns:
    ///   Configured focus/silence RMS fallback, preserving the Python fallback of 500.
    private static func configuredFallbackThreshold() -> Float {
        let defaults = UserDefaults.standard
        return Float(defaults.object(forKey: "tf_focusAutoStopRMSThreshold") as? Double ?? Double(fallbackThreshold))
    }

    /// Calculates median RMS from collected frame values.
    ///
    /// Args:
    ///   values: RMS samples collected during calibration.
    ///
    /// Returns:
    ///   Median value, or zero for an empty list.
    private static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    /// Computes robust ambient-noise statistics from RMS samples.
    ///
    /// Args:
    ///   values: RMS samples collected during calibration.
    ///
    /// Returns:
    ///   Median, high percentile, and median absolute deviation.
    private static func noiseStats(_ values: [Float]) -> (median: Float, p95: Float, mad: Float) {
        guard !values.isEmpty else {
            return (0, 0, 0)
        }
        let medianValue = median(values)
        let deviations = values.map { abs($0 - medianValue) }
        return (
            median: medianValue,
            p95: percentile(values, rank: 0.95),
            mad: median(deviations)
        )
    }

    /// Reads a percentile from RMS samples.
    ///
    /// Args:
    ///   values: RMS samples collected during calibration.
    ///   rank: Percentile rank in the range 0...1.
    ///
    /// Returns:
    ///   The nearest-rank percentile value.
    private static func percentile(_ values: [Float], rank: Float) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clampedRank = min(max(rank, 0), 1)
        let index = Int((Float(sorted.count - 1) * clampedRank).rounded())
        return sorted[index]
    }

    /// Calculates RMS from PCM16 audio bytes.
    ///
    /// Args:
    ///   data: PCM16 little-endian audio bytes.
    ///
    /// Returns:
    ///   Root mean square amplitude in Int16 sample units.
    private static func rms16(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sum: Float = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for index in 0..<sampleCount {
                let value = Float(base[index])
                sum += value * value
            }
        }
        return sqrt(sum / Float(sampleCount))
    }
}
