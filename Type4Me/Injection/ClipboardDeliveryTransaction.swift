import AppKit
import Foundation
import os

enum TextDeliveryObservation: Equatable { case inserted, unchanged, unavailable, changed, selectionChanged, targetChanged }
enum TextDeliveryAttempt: Equatable {
    case unavailable, rejected, dispatched, partiallyDispatched, uncertain

    /// Prevents a second delivery after any possible write, including an AX timeout.
    var mayHaveDispatched: Bool {
        switch self {
        case .unavailable, .rejected: return false
        case .dispatched, .partiallyDispatched, .uncertain: return true
        }
    }
}
enum TextDeliveryResult: Equatable {
    case inserted, pasteAttempted, clipboardOnly, clipboardChanged, clipboardWriteFailed, clipboardBackupUnavailable
    case inputDispatched, inputAttempted, notDelivered
    case inputUnchanged, inputTargetChanged, inputChanged, inputPartiallyDispatched, inputRejected
}

protocol TextDeliveryTarget {
    func isCurrent() -> Bool
    func observation() -> TextDeliveryObservation
    func pasteUsingMenu(shouldDispatch: () -> Bool) -> TextDeliveryAttempt
    func pasteUsingShortcut(shouldDispatch: () -> Bool) -> Bool
}

struct TextDeliveryConfiguration: Codable, Sendable {
    var pasteboardSettleSeconds = 0.03
    var verificationTimeoutSeconds = 0.8
    var verificationPollIntervalSeconds = 0.04
    var accessibilityTimeoutSeconds = 0.05
    var maximumValueUTF16Length = 100_000
    var maximumMenuNodes = 128
    var maximumMenuDepth = 4
    var maximumMenuSearchSeconds = 0.2
    var unicodeChunkUTF16Length = 20
    var unicodeChunkIntervalSeconds = 0.001
    var maximumUnicodeDeliverySeconds = 3.0
    var maximumFocusWindowCandidates = 16
    var maximumFocusResolutionSeconds = 0.2
    var maximumFocusSearchNodes = 128
    var maximumFocusSearchDepth = 12
    var maximumAccessibilityActivationAttempts = 2
    var accessibilityActivationRetrySeconds = 1.0
    var maximumAccessibilityActivationEntries = 64
    var minimumFloatingWindowDimension = 48.0
    var focusWindowMatchTolerance = 1.0
    var maximumClipboardSnapshotBytes = 16_777_216
    var maximumClipboardSnapshotItems = 64
    var clipboardSnapshotTimeoutSeconds = 0.3

    /// Loads bounded delivery timings from the application resource, or development defaults.
    static func bundled(in bundle: Bundle = .main) throws -> Self {
        let value: Self
        if let url = bundle.url(forResource: "TextDeliveryConfig", withExtension: "json") {
            value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        } else { value = Self() }
        guard value.pasteboardSettleSeconds.isFinite, (0...0.2).contains(value.pasteboardSettleSeconds),
              value.verificationTimeoutSeconds.isFinite, (0.1...2).contains(value.verificationTimeoutSeconds),
              value.verificationPollIntervalSeconds.isFinite, (0.01...0.2).contains(value.verificationPollIntervalSeconds),
              value.accessibilityTimeoutSeconds.isFinite, (0.01...0.2).contains(value.accessibilityTimeoutSeconds),
              value.maximumMenuSearchSeconds.isFinite, (0.05...0.5).contains(value.maximumMenuSearchSeconds),
              (2...20).contains(value.unicodeChunkUTF16Length),
              value.unicodeChunkIntervalSeconds.isFinite, (0.001...0.02).contains(value.unicodeChunkIntervalSeconds),
              value.maximumUnicodeDeliverySeconds.isFinite, (0.5...5).contains(value.maximumUnicodeDeliverySeconds),
              (1...32).contains(value.maximumFocusWindowCandidates),
              value.maximumFocusResolutionSeconds.isFinite, (0.05...0.5).contains(value.maximumFocusResolutionSeconds),
              (1...512).contains(value.maximumFocusSearchNodes),
              (1...20).contains(value.maximumFocusSearchDepth),
              (1...3).contains(value.maximumAccessibilityActivationAttempts),
              value.accessibilityActivationRetrySeconds.isFinite, (0.1...10).contains(value.accessibilityActivationRetrySeconds),
              (1...256).contains(value.maximumAccessibilityActivationEntries),
              value.minimumFloatingWindowDimension.isFinite, (16...256).contains(value.minimumFloatingWindowDimension),
              value.focusWindowMatchTolerance.isFinite, (0...4).contains(value.focusWindowMatchTolerance),
              (1...67_108_864).contains(value.maximumClipboardSnapshotBytes),
              (1...256).contains(value.maximumClipboardSnapshotItems),
              value.clipboardSnapshotTimeoutSeconds.isFinite, (0.05...1).contains(value.clipboardSnapshotTimeoutSeconds),
              (1...1_000_000).contains(value.maximumValueUTF16Length),
              (1...256).contains(value.maximumMenuNodes), (1...6).contains(value.maximumMenuDepth)
        else { throw CocoaError(.coderInvalidValue) }
        return value
    }
}

struct TextDeliveryClipboardReceipt {
    let changeCount: Int
    let identifier: String
}

protocol TextDeliveryClipboard {
    var changeCount: Int { get }
    func capture() -> ClipboardSnapshot
    func write(
        _ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot?, ifUnchangedSince generation: Int
    ) -> TextDeliveryClipboardReceipt?
    func owns(_ text: String, receipt: TextDeliveryClipboardReceipt) -> Bool
    func restore(_ snapshot: ClipboardSnapshot, changeCount: Int)
}

extension TextDeliveryClipboard {
    func write(_ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot? = nil) -> TextDeliveryClipboardReceipt? {
        write(text, transient: transient, restoring: snapshot, ifUnchangedSince: snapshot?.changeCount ?? changeCount)
    }
}

final class SystemTextDeliveryClipboard: TextDeliveryClipboard {
    private static let deliveryIdentifierType = NSPasteboard.PasteboardType("com.mytype.text-delivery-id")
    let pasteboard: NSPasteboard
    var changeCount: Int { pasteboard.changeCount }
    private let configuration: TextDeliveryConfiguration

    /// Uses a supplied pasteboard so isolated checks never touch the user's clipboard.
    init(pasteboard: NSPasteboard = .general, configuration: TextDeliveryConfiguration = .init()) {
        self.pasteboard = pasteboard
        self.configuration = configuration
    }
    /// Captures all available formats, rejecting incomplete or oversized snapshots.
    func capture() -> ClipboardSnapshot { ClipboardSnapshot.capture(from: pasteboard, configuration: configuration) }

    /// Publishes text and its transient marker together, then verifies the stored text.
    func write(
        _ text: String, transient: Bool, restoring snapshot: ClipboardSnapshot?, ifUnchangedSince generation: Int
    ) -> TextDeliveryClipboardReceipt? {
        let item = NSPasteboardItem()
        let identifier = UUID().uuidString
        guard item.setString(text, forType: .string),
              item.setString(identifier, forType: Self.deliveryIdentifierType) else { return nil }
        if transient { PasteboardHistoryPolicy.markTransient(item) }
        if let snapshot {
            guard snapshot.isComplete, snapshot.changeCount == generation else { return nil }
        }
        guard changeCount == generation else { return nil }
        let clearedGeneration = pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            if let snapshot {
                snapshot.restore(to: pasteboard, expectedChangeCount: clearedGeneration)
            }
            return nil
        }
        let receipt = TextDeliveryClipboardReceipt(changeCount: pasteboard.changeCount, identifier: identifier)
        return owns(text, receipt: receipt) ? receipt : nil
    }

    /// Checks both text and generation before sending or restoring clipboard content.
    func owns(_ text: String, receipt: TextDeliveryClipboardReceipt) -> Bool {
        pasteboard.changeCount == receipt.changeCount
            && pasteboard.string(forType: Self.deliveryIdentifierType) == receipt.identifier
            && pasteboard.string(forType: .string) == text
            && pasteboard.changeCount == receipt.changeCount
    }

    /// Restores a snapshot only while the pasteboard generation still belongs to this write.
    func restore(_ snapshot: ClipboardSnapshot, changeCount: Int) {
        snapshot.restore(to: pasteboard, expectedChangeCount: changeCount)
    }
}

final class ClipboardDeliveryTransaction {
    private let clipboard: TextDeliveryClipboard
    private let configuration: TextDeliveryConfiguration
    private let wait: (TimeInterval) -> Void

    /// Supplies the clipboard, delivery bounds, and a replaceable wait for isolated checks.
    init(clipboard: TextDeliveryClipboard = SystemTextDeliveryClipboard(),
         configuration: TextDeliveryConfiguration = .init(),
         wait: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.clipboard = clipboard
        self.configuration = configuration
        self.wait = wait
    }

    /// Sends once, then restores a temporary clipboard after a receipt or the bounded settle period.
    ///
    /// Args:
    ///   text: Final dictated text to publish.
    ///   target: Original application and focused input control.
    ///   restoreOriginal: Whether every exit should restore this operation's clipboard write.
    ///   canVerifyInsertion: Whether the editor can supply a receipt for the dispatched paste.
    ///   onDispatch: Reports dispatch immediately; clipboard cleanup continues on the delivery lane.
    /// Returns:
    ///   An observed result; posting an event alone never counts as inserted.
    func deliver(
        _ text: String, to target: TextDeliveryTarget, restoreOriginal: Bool,
        canVerifyInsertion: Bool = true, onDispatch: ((TextDeliveryResult) -> Void)? = nil
    ) -> TextDeliveryResult {
        guard target.isCurrent() else { return .notDelivered }
        let snapshot = restoreOriginal ? clipboard.capture() : nil
        if snapshot?.isComplete == false {
            DebugFileLogger.log("injection: clipboard snapshot unavailable before paste")
            return .clipboardBackupUnavailable
        }
        let unavailableResult: TextDeliveryResult = restoreOriginal ? .notDelivered : .clipboardOnly
        guard let receipt = clipboard.write(text, transient: restoreOriginal, restoring: snapshot) else {
            DebugFileLogger.log("injection: clipboard write unverified before paste")
            return .clipboardWriteFailed
        }
        let ownsClipboard = { self.clipboard.owns(text, receipt: receipt) }
        defer {
            if let snapshot, ownsClipboard() {
                clipboard.restore(snapshot, changeCount: receipt.changeCount)
            }
        }
        let shouldDispatch = {
            guard target.isCurrent(), ownsClipboard() else { return false }
            switch target.observation() {
            case .unchanged, .unavailable: return ownsClipboard()
            case .inserted, .changed, .selectionChanged, .targetChanged: return false
            }
        }
        wait(configuration.pasteboardSettleSeconds)
        guard shouldDispatch() else {
            DebugFileLogger.log("injection: preflight blocked current=\(target.isCurrent()) observation=\(target.observation()) ownsClipboard=\(ownsClipboard())")
            return ownsClipboard() ? unavailableResult : .clipboardChanged
        }

        // The proven system event path must run before AX actions that may report success but do nothing.
        // Fall through only when no action was sent. Unconfirmed dispatch is never a retry signal.
        var route = "systemShortcut"
        var dispatch: TextDeliveryAttempt = target.pasteUsingShortcut(shouldDispatch: shouldDispatch) ? .dispatched : .unavailable
        if !dispatch.mayHaveDispatched {
            guard shouldDispatch() else { return ownsClipboard() ? unavailableResult : .clipboardChanged }
            route = "nativeMenu"
            dispatch = target.pasteUsingMenu(shouldDispatch: shouldDispatch)
        }
        guard dispatch.mayHaveDispatched else { return ownsClipboard() ? unavailableResult : .clipboardChanged }
        DebugFileLogger.log("injection: dispatched route=\(route)")
        let dispatchResult: TextDeliveryResult = switch dispatch {
        case .dispatched: .inputDispatched
        case .partiallyDispatched: .inputPartiallyDispatched
        default: .inputAttempted
        }
        onDispatch?(dispatchResult)
        if !restoreOriginal, !canVerifyInsertion { return .pasteAttempted }

        let deadline = ProcessInfo.processInfo.systemUptime + configuration.verificationTimeoutSeconds
        let maximumPolls = Int(ceil(configuration.verificationTimeoutSeconds / configuration.verificationPollIntervalSeconds))
        for attempt in 0...maximumPolls {
            let observation = target.observation()
            switch observation {
            case .inserted:
                return .inserted
            default: break
            }
            guard ownsClipboard() else { return .clipboardChanged }
            guard attempt < maximumPolls, ProcessInfo.processInfo.systemUptime < deadline else { break }
            wait(configuration.verificationPollIntervalSeconds)
        }
        return restoreOriginal ? dispatchResult : .pasteAttempted
    }
}

/// Serializes final input and temporary clipboard cleanup without delaying dispatch feedback.
final class TextDeliveryCoordinator {
    private static let sharedQueue = DispatchQueue(label: "com.mytype.text-delivery", qos: .userInitiated)
    private static let preferredPasteBundleIdentifiers = Set([
        "com.sublimetext.4",
        "com.tencent.xinWeChat",
        "com.alibaba.DingTalkMac",
        "com.microsoft.Excel",
        "com.kingsoft.wpsoffice.mac",
        "dev.zed.Zed",
        "com.meta.endo",
        "dev.herdr.app",
        "com.madda.ghostex.host",
    ].map { $0.lowercased() })
    private static let preferredPastePagePaths = [
        "docs.google.com": ["/document/d/"],
        "docs.qq.com": ["/doc/", "/sheet/"],
    ]

    private let queue: DispatchQueue
    private let clipboard: TextDeliveryClipboard
    private let configuration: TextDeliveryConfiguration
    private let wait: (TimeInterval) -> Void

    /// Supplies one delivery lane and replaceable clipboard/timing for isolated tests.
    ///
    /// Args:
    ///   clipboard: Clipboard implementation, defaulting to the system pasteboard.
    ///   configuration: Existing delivery timing and snapshot bounds.
    ///   queue: Serial lane; production instances share one lane.
    ///   wait: Wait implementation used only during pasteboard settling.
    init(
        clipboard: TextDeliveryClipboard? = nil, configuration: TextDeliveryConfiguration = .init(),
        queue: DispatchQueue = TextDeliveryCoordinator.sharedQueue,
        wait: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.clipboard = clipboard ?? SystemTextDeliveryClipboard(configuration: configuration)
        self.configuration = configuration
        self.queue = queue
        self.wait = wait
    }

    /// Selects paste for preferred applications, web editors, and text containing line breaks.
    ///
    /// Args:
    ///   text: Final dictated text.
    ///   bundleIdentifier: Bundle identifier of the resolved delivery application.
    ///   pageURL: URL of the web area containing the focused control.
    /// Returns:
    ///   Whether to send a paste command instead of Unicode keyboard events.
    static func requiresPaste(_ text: String, bundleIdentifier: String? = nil, pageURL: URL? = nil) -> Bool {
        if let bundleIdentifier, preferredPasteBundleIdentifiers.contains(bundleIdentifier.lowercased()) {
            return true
        }
        return text.rangeOfCharacter(from: .newlines) != nil || prefersPaste(on: pageURL)
    }

    static func prefersPaste(on pageURL: URL?) -> Bool {
        guard let pageURL, let components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host?.lowercased(), let paths = preferredPastePagePaths[host]
        else { return false }
        return paths.contains { components.percentEncodedPath.hasPrefix($0) }
    }

    /// Keeps a failed result after any earlier temporary clipboard has been restored.
    ///
    /// Args:
    ///   text: Complete result to make available for manual paste.
    /// Returns:
    ///   A verified copy or a copy failure. Call from the recognition worker.
    func copyForManualPaste(_ text: String) -> TextDeliveryResult {
        guard !Thread.isMainThread, !text.isEmpty else { return .clipboardWriteFailed }
        return queue.sync { retainForManualPaste(text) }
    }

    /// Writes a permanent copy on the delivery lane, without sending another input action.
    ///
    /// Args:
    ///   text: Complete result, including any portion already dispatched.
    ///   generation: Protect any newer copy made while preparing the temporary paste.
    /// Returns:
    ///   Success only when the new clipboard contents have been verified.
    private func retainForManualPaste(_ text: String, ifUnchangedSince generation: Int? = nil) -> TextDeliveryResult {
        let current = clipboard.changeCount
        if let generation, generation != current { return .clipboardChanged }
        let receipt = clipboard.write(text, transient: false, restoring: nil, ifUnchangedSince: current)
        return receipt == nil ? .clipboardWriteFailed : .clipboardOnly
    }

    /// Converts a failed delivery into a manual-paste fallback on the same serial lane.
    ///
    /// Args:
    ///   outcome: Result after the delivery transaction has finished its cleanup.
    ///   text: Complete result retained when automatic input did not finish.
    ///   originalChangeCount: Clipboard generation before a potentially slow snapshot.
    /// Returns:
    ///   The completed delivery or the verified clipboard fallback.
    private func recoverFailure(
        _ outcome: TextDeliveryResult, text: String, originalChangeCount: Int? = nil
    ) -> TextDeliveryResult {
        switch outcome {
        case .inserted, .inputDispatched, .clipboardOnly, .pasteAttempted, .clipboardChanged:
            return outcome
        case .clipboardBackupUnavailable, .clipboardWriteFailed:
            // A failed temporary paste may still allow a permanent copy. Never
            // retry the input action or overwrite a copy made during preparation.
            guard let originalChangeCount else { return outcome }
            return retainForManualPaste(text, ifUnchangedSince: originalChangeCount)
        default:
            return retainForManualPaste(text)
        }
    }

    /// Tries one paste after an explicit recording and retains the text when no receipt can be read.
    func pasteIntoUnverifiableEditor(_ text: String, prepareTarget: () -> TextDeliveryTarget) -> TextDeliveryResult {
        guard !Thread.isMainThread, !text.isEmpty else { return .notDelivered }
        return queue.sync {
            let target = prepareTarget()
            let transaction = ClipboardDeliveryTransaction(clipboard: clipboard, configuration: configuration, wait: wait)
            let outcome = transaction.deliver(text, to: target, restoreOriginal: false, canVerifyInsertion: false)
            return recoverFailure(outcome, text: text)
        }
    }

    /// Returns after dispatch while the lane finishes restoring a temporary clipboard.
    ///
    /// Args:
    ///   text: Text to deliver once.
    ///   retainResult: Explicit user preference to keep a normal result on the clipboard.
    ///   bundleIdentifier: Bundle identifier of the resolved delivery application.
    ///   pageURL: URL of the web area containing the focused control.
    ///   prepareTarget: Captures the original destination's current value after prior delivery cleanup.
    /// Returns:
    ///   Dispatch completion or a verified manual-paste fallback. Call from the recognition worker.
    func deliver(
        _ text: String, retainResult: Bool, bundleIdentifier: String? = nil, pageURL: URL? = nil,
        prepareTarget: @escaping () -> (TextDeliveryTarget & ClipboardFreeTextDeliveryTarget)
    ) -> TextDeliveryResult {
        // Focus resolution may synchronously consult AppKit on the main thread.
        guard !Thread.isMainThread else { return .notDelivered }
        let ready = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<TextDeliveryResult?>(initialState: nil)
        let publish: (TextDeliveryResult) -> Void = { value in
            let first = result.withLock { stored in
                guard stored == nil else { return false }
                stored = value
                return true
            }
            if first { ready.signal() }
        }
        queue.async { [self] in
            let target = prepareTarget()
            if Self.requiresPaste(text, bundleIdentifier: bundleIdentifier, pageURL: pageURL) {
                let originalChangeCount = retainResult ? nil : clipboard.changeCount
                let transaction = ClipboardDeliveryTransaction(clipboard: clipboard, configuration: configuration, wait: wait)
                let outcome = transaction.deliver(text, to: target, restoreOriginal: !retainResult) { dispatch in
                    if dispatch == .inputDispatched { publish(dispatch) }
                }
                // A completed send already returned to the user. Its later cleanup
                // must not overwrite a newer clipboard or change that feedback.
                if result.withLock({ $0 == nil }) {
                    publish(recoverFailure(outcome, text: text, originalChangeCount: originalChangeCount))
                }
            } else {
                let outcome = ClipboardFreeDeliveryTransaction(configuration: configuration).deliver(to: target)
                if retainResult, outcome == .inputDispatched {
                    guard clipboard.write(text, transient: false, restoring: nil) != nil else {
                        publish(.clipboardWriteFailed)
                        return
                    }
                }
                publish(recoverFailure(outcome, text: text))
            }
        }
        ready.wait()
        return result.withLock { $0 ?? .notDelivered }
    }
}
