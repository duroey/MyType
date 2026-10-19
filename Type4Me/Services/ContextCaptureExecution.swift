import AppKit
import ApplicationServices
import Foundation
import os

/// Result of admission and bounded execution, independent from an AX read's own outcome.
enum ContextCaptureExecutionResult<Value: Sendable>: Sendable {
    case value(Value)
    case timedOut
    case busy
    case cancelled
}

/// One monotonic deadline shared by focus resolution, all reads, and final revalidation.
final class ContextCaptureBudget: @unchecked Sendable {
    let configuration: ContextCaptureConfiguration
    let deadline: TimeInterval
    var remainingSeconds: TimeInterval { max(0, deadline - ProcessInfo.processInfo.systemUptime) }
    var expired: Bool { remainingSeconds <= 0 }
    var reader: ContextAXReader { ContextAXReader(budget: self) }

    /// Starts a budget or continues an earlier operation without extending its deadline.
    ///
    /// Args:
    ///   configuration: Per-request and total limits.
    ///   deadline: Optional existing monotonic deadline.
    init(configuration: ContextCaptureConfiguration, deadline: TimeInterval? = nil) {
        self.configuration = configuration
        self.deadline = deadline ?? (ProcessInfo.processInfo.systemUptime + configuration.totalTimeoutSeconds)
    }

    /// Reuses delivery focus checks while charging them to this operation's remaining budget.
    var focusConfiguration: TextDeliveryConfiguration {
        var value = (try? TextDeliveryConfiguration.bundled()) ?? .init()
        value.accessibilityTimeoutSeconds = min(configuration.accessibilityTimeoutSeconds, remainingSeconds)
        value.maximumFocusResolutionSeconds = remainingSeconds
        return value
    }
}

/// Keeps AX failure status available to callers deciding whether copy fallback is permitted.
struct ContextAXAttributeResult {
    let status: AXError
    let value: CFTypeRef?
}

/// Synchronous AX access; callers must use the shared executor and retain the same budget.
struct ContextAXReader {
    let budget: ContextCaptureBudget

    /// Reads one attribute with a timeout no longer than the remaining common deadline.
    ///
    /// Args:
    ///   name: Accessibility attribute name.
    ///   element: Exact element selected by the input resolver.
    /// Returns:
    ///   The original AX status and value, preserving unsupported versus timeout failures.
    func readAttribute(_ name: String, from element: AXUIElement) -> ContextAXAttributeResult {
        guard prepare(element) else { return .init(status: .cannotComplete, value: nil) }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard !budget.expired else { return .init(status: .cannotComplete, value: nil) }
        return .init(status: status, value: status == .success ? value : nil)
    }

    /// Returns only successful values; use readAttribute when a fallback depends on status.
    func attribute(_ name: String, from element: AXUIElement) -> CFTypeRef? {
        readAttribute(name, from: element).value
    }

    /// Reads a string without treating other accessibility value types as text.
    func string(_ name: String, from element: AXUIElement) -> String? {
        attribute(name, from: element) as? String
    }

    /// Returns a genuine accessibility element with no unchecked type coercion.
    func element(_ name: String, from element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, from: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    /// Reads a nonnegative selection whose endpoint can be represented without overflow.
    func selectedRange(from element: AXUIElement) -> CFRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, from: element),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range), ContextUTF16Window.valid(range) else { return nil }
        return range
    }

    /// Reads only the requested text range and never falls back to an entire value implicitly.
    func stringForRange(_ range: CFRange, from element: AXUIElement) -> String? {
        readStringForRange(range, from: element).value as? String
    }

    /// Preserves range-read failure status for callers deciding whether copy fallback is safe.
    ///
    /// Args:
    ///   range: Bounded, validated UTF-16 selection or nearby text range.
    ///   element: Exact original control.
    /// Returns:
    ///   AX status and value; expired reads return cannotComplete, never unsupported.
    func readStringForRange(_ range: CFRange, from element: AXUIElement) -> ContextAXAttributeResult {
        guard ContextUTF16Window.valid(range) else { return .init(status: .illegalArgument, value: nil) }
        if range.length == 0 { return .init(status: .success, value: "" as CFString) }
        guard prepare(element) else { return .init(status: .cannotComplete, value: nil) }
        var range = range
        guard let parameter = AXValueCreate(.cfRange, &range) else { return .init(status: .illegalArgument, value: nil) }
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value
        )
        guard !budget.expired else { return .init(status: .cannotComplete, value: nil) }
        return .init(status: status, value: status == .success ? value : nil)
    }

    /// Applies a finite IPC timeout; expired operations do not issue another request.
    private func prepare(_ element: AXUIElement) -> Bool {
        let remaining = budget.remainingSeconds
        guard remaining > 0 else { return false }
        let timeout = max(Double(Float.leastNormalMagnitude), min(remaining, budget.configuration.accessibilityTimeoutSeconds))
        return AXUIElementSetMessagingTimeout(element, Float(timeout)) == .success
    }
}

/// Bounds admitted work, including timed-out AX calls that have not returned yet.
enum ContextCaptureExecutor {
    private static let activeReads = OSAllocatedUnfairLock(initialState: 0)
    private static let queue = DispatchQueue(label: "com.type4me.context-capture", qos: .userInitiated, attributes: .concurrent)

    /// Executes one synchronous read without queuing work when all reader slots are occupied.
    ///
    /// Args:
    ///   configuration: Validated shared admission and timing limits.
    ///   timeout: Optional smaller caller budget; it cannot extend the configured deadline.
    ///   operation: Synchronous work which must use the supplied reader and deadline.
    /// Returns:
    ///   A value or explicit admission, timeout, or cancellation result.
    static func run<Value: Sendable>(
        configuration: ContextCaptureConfiguration,
        timeout: Duration? = nil,
        operation: @escaping @Sendable (ContextCaptureBudget) -> Value
    ) async -> ContextCaptureExecutionResult<Value> {
        guard !Task.isCancelled else { return .cancelled }
        let seconds = min(configuration.totalTimeoutSeconds, timeout.map(durationSeconds) ?? configuration.totalTimeoutSeconds)
        guard seconds > 0 else { return .timedOut }
        guard acquire(configuration.maximumConcurrentReads) else { return .busy }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        let budget = ContextCaptureBudget(configuration: configuration, deadline: deadline)
        let completion = Completion<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                completion.install(continuation)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                    completion.finish(.timedOut)
                }
                queue.async {
                    defer { release() }
                    guard !completion.isFinished else { return }
                    let value = operation(budget)
                    completion.finish(budget.expired ? .timedOut : .value(value))
                }
            }
        } onCancel: {
            completion.finish(.cancelled)
        }
    }

    /// Performs a final delivery check under the same global AX concurrency limit.
    ///
    /// Args:
    ///   configuration: Timing and admission limits captured with the original context.
    ///   operation: Synchronous validation that respects its fresh bounded deadline.
    /// Returns:
    ///   Nil when busy; otherwise the operation's result.
    static func synchronously<Value>(
        configuration: ContextCaptureConfiguration,
        operation: (ContextCaptureBudget) -> Value
    ) -> Value? {
        guard acquire(configuration.maximumConcurrentReads) else { return nil }
        defer { release() }
        return operation(ContextCaptureBudget(configuration: configuration))
    }

    /// Admits a reader atomically without leaving tasks waiting for capacity.
    private static func acquire(_ limit: Int) -> Bool {
        activeReads.withLock { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
    }

    /// Releases capacity only after the underlying synchronous work has actually returned.
    private static func release() { activeReads.withLock { $0 -= 1 } }

    /// Converts a caller duration without truncating subsecond precision.
    private static func durationSeconds(_ value: Duration) -> Double {
        Double(value.components.seconds) + Double(value.components.attoseconds) / 1_000_000_000_000_000_000
    }

    private final class Completion<Value: Sendable>: @unchecked Sendable {
        private struct State {
            var result: ContextCaptureExecutionResult<Value>?
            var continuation: CheckedContinuation<ContextCaptureExecutionResult<Value>, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var isFinished: Bool { state.withLock { $0.result != nil } }

        /// Registers the sole caller, including cancellation that arrived before registration.
        func install(_ continuation: CheckedContinuation<ContextCaptureExecutionResult<Value>, Never>) {
            let result = state.withLock { state -> ContextCaptureExecutionResult<Value>? in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let result { continuation.resume(returning: result) }
        }

        /// Completes the caller once while allowing late AX work to release its own slot.
        func finish(_ result: ContextCaptureExecutionResult<Value>) {
            let continuation = state.withLock { state in
                guard state.result == nil else { return nil as CheckedContinuation<ContextCaptureExecutionResult<Value>, Never>? }
                state.result = result
                let continuation = state.continuation
                state.continuation = nil
                return continuation
            }
            continuation?.resume(returning: result)
        }
    }
}

/// UTF-16 window operations that never manufacture a replacement character at a cut boundary.
enum ContextUTF16Window {
    /// Validates a range before adding its offset and length.
    static func valid(_ range: CFRange) -> Bool {
        range.location >= 0 && range.length >= 0 && !range.location.addingReportingOverflow(range.length).overflow
    }

    /// Clips inward to Unicode scalar boundaries and fails when the source cannot cover the range.
    ///
    /// Args:
    ///   value: Source string returned by AX or its bounded fallback.
    ///   range: UTF-16 range relative to this source string.
    /// Returns:
    ///   A valid string with at most the requested number of UTF-16 code units.
    static func slice(_ value: String, range: CFRange) -> String? {
        guard valid(range) else { return nil }
        let units = Array(value.utf16)
        guard range.location <= units.count, range.length <= units.count - range.location else { return nil }
        var start = range.location
        var end = start + range.length
        if start < end, (0xDC00...0xDFFF).contains(units[start]) { start += 1 }
        if end > start, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
        return String(decoding: units[start..<end], as: UTF16.self)
    }
}
