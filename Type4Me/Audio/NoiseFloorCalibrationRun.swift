import Foundation
import os

/// Owns cancellation of one calibration without stopping hardware from another thread.
final class NoiseFloorCalibrationRun: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var wait: Task<Void, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isActive: Bool { state.withLock { !$0.cancelled } }

    /// Revokes this run and wakes its wait so the capture owner can release hardware.
    func cancel() {
        let wait = state.withLock { value in
            value.cancelled = true
            return value.wait
        }
        wait?.cancel()
    }

    /// Waits for ambient samples while supporting explicit and task cancellation.
    ///
    /// Args:
    ///   duration: Finite positive measurement duration in seconds.
    /// Returns:
    ///   True only when the wait completed while this run still owned calibration.
    func wait(duration: TimeInterval) async -> Bool {
        if Task.isCancelled { cancel(); return false }
        guard duration.isFinite, duration > 0, isActive else { return false }
        let wait = Task<Void, Error> { try await Task.sleep(for: .seconds(duration)) }
        let attached = state.withLock { value in
            guard !value.cancelled, value.wait == nil else { return false }
            value.wait = wait
            return true
        }
        guard attached else { wait.cancel(); return false }
        defer { state.withLock { $0.wait = nil } }
        return await withTaskCancellationHandler {
            do {
                try await wait.value
                return isActive && !Task.isCancelled
            } catch { return false }
        } onCancel: {
            self.cancel()
        }
    }

    /// Waits for actual audio rather than counting microphone startup time as samples.
    ///
    /// Args:
    ///   requiredCount: Minimum number of complete ambient frames to collect.
    ///   timeout: Maximum elapsed wait, including a short allowance for device startup.
    ///   sampleCount: Thread-safe count from the capture callback; never opens hardware.
    /// Returns:
    ///   True only after enough samples arrive, and false on timeout or cancellation.
    func waitForSamples(
        requiredCount: Int, timeout: TimeInterval, sampleCount: @Sendable () -> Int
    ) async -> Bool {
        guard requiredCount > 0, timeout.isFinite, timeout > 0 else { return false }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while isActive, !Task.isCancelled {
            guard ContinuousClock.now < deadline else { return false }
            if sampleCount() >= requiredCount { return true }
            guard await wait(duration: NoiseFloorCalibrationConfiguration.frameDuration) else { return false }
        }
        if Task.isCancelled { cancel() }
        return false
    }

    /// Commits only while this run still owns its result, serialized with cancellation.
    ///
    /// Args:
    ///   commit: Short metadata update; must not start or stop capture, or await work.
    /// Returns:
    ///   Whether the update ran before cancellation won ownership.
    @discardableResult
    func commitIfActive(_ commit: () -> Void) -> Bool {
        state.withLock { value in
            guard !value.cancelled else { return false }
            commit()
            return true
        }
    }
}
