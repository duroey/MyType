import AppKit
import ApplicationServices
import Foundation
import os

struct ClipboardSnapshot: Sendable {
    struct Flavor: Sendable {
        let name: String
        let bytes: Data
        let flags: PasteboardFlavorFlags
    }
    let items: [[Flavor]]
    let changeCount: Int
    var isComplete = true

    /// Captures every readable format before allowing a temporary paste to replace it.
    ///
    /// Args:
    ///   pb: Clipboard to snapshot; tests supply a private pasteboard.
    ///   configuration: Bounds on snapshot item count and materialized data.
    /// Returns:
    ///   A complete snapshot, or an incomplete snapshot that must never authorize a write.
    static func capture(
        from pb: NSPasteboard = .general, configuration: TextDeliveryConfiguration = .init()
    ) -> ClipboardSnapshot {
        ClipboardSnapshotReader.shared.read(timeout: configuration.clipboardSnapshotTimeoutSeconds) {
            materialize(from: pb, configuration: configuration)
        }
    }

    /// AppKit and Pasteboard Manager use different standard names for the shared boards.
    private static func rawBoard(for pasteboard: NSPasteboard) -> Pasteboard? {
        let name = switch pasteboard.name {
        case .general: kPasteboardClipboard
        case .find: kPasteboardFind
        default: pasteboard.name.rawValue
        }
        var board: Pasteboard?
        guard PasteboardCreate(name as CFString, &board) == noErr, let board else { return nil }
        PasteboardSynchronize(board)
        return board
    }

    // File promises require a destination and a live sender. Other names are opaque.
    private static let filePromises: Set<String> = [
        kPasteboardTypeFileURLPromise, kPasteboardTypeFilePromiseContent, "NSFilesPromisePboardType",
    ]

    /// Read the owner's declared flavors, excluding implicit conversions offered by the OS.
    private static func materialize(
        from pb: NSPasteboard, configuration: TextDeliveryConfiguration
    ) -> ClipboardSnapshot {
        let changeCount = pb.changeCount
        let incomplete = ClipboardSnapshot(items: [], changeCount: changeCount, isComplete: false)
        if #available(macOS 15.4, *), pb.accessBehavior == .alwaysDeny { return incomplete }
        guard let board = rawBoard(for: pb) else { return incomplete }
        var count = 0
        guard PasteboardGetItemCount(board, &count) == noErr,
              count <= configuration.maximumClipboardSnapshotItems else { return incomplete }
        let declaredItems = pb.pasteboardItems ?? []
        guard count == declaredItems.count else { return incomplete }

        var items: [[Flavor]] = []
        var remainingBytes = configuration.maximumClipboardSnapshotBytes
        for (index, item) in declaredItems.enumerated() {
            // AppKit may advertise UTF-8 for UTF-16 data without a raw UTF-8 flavor.
            // Conversely, the raw API can append legacy conversions not declared by the owner.
            var id: PasteboardItemID?
            var rawNames: CFArray?
            let declaredNames = Set(item.types.map(\.rawValue))
            guard PasteboardGetItemIdentifier(board, index + 1, &id) == noErr, let id,
                  PasteboardCopyItemFlavors(board, id, &rawNames) == noErr,
                  let names = rawNames as? [String], filePromises.isDisjoint(with: declaredNames),
                  filePromises.isDisjoint(with: names) else { return incomplete }
            var flavors: [Flavor] = []
            for name in names where declaredNames.contains(name) {
                var flags: PasteboardFlavorFlags = []
                guard PasteboardGetItemFlavorFlags(board, id, name as CFString, &flags) == noErr else { return incomplete }
                // macOS regenerates these conversions from the original bytes on demand.
                if flags.contains(.systemTranslated) { continue }
                var bytes: CFData?
                guard PasteboardCopyItemFlavorData(board, id, name as CFString, &bytes) == noErr, let bytes,
                      CFDataGetLength(bytes) <= remainingBytes else { return incomplete }
                remainingBytes -= CFDataGetLength(bytes)
                // The OS owns the translated/promised status. We now hold the actual bytes.
                let writableFlags = flags.intersection([.senderOnly, .senderTranslated, .notSaved, .requestOnly])
                flavors.append(Flavor(name: name, bytes: bytes as Data, flags: writableFlags))
            }
            guard !flavors.isEmpty else { return incomplete }
            items.append(flavors)
        }
        guard pb.changeCount == changeCount else { return incomplete }
        return ClipboardSnapshot(items: items, changeCount: changeCount)
    }

    /// Restore only the temporary write owned by this operation. Keep both item and flavor order.
    func restore(to pb: NSPasteboard = .general, expectedChangeCount: Int) {
        guard isComplete else { return }
        ClipboardSnapshotReader.shared.restore {
            guard let board = Self.rawBoard(for: pb), pb.changeCount == expectedChangeCount,
                  PasteboardClear(board) == noErr else { return }
            let generation = pb.changeCount
            // A concurrent copy revokes ownership. Retry a failed write only on our own generation.
            if !publish(to: board),
               PasteboardSynchronize(board).contains(.clientIsOwner), pb.changeCount == generation,
               PasteboardClear(board) == noErr, !publish(to: board) {
                DebugFileLogger.log("injection: could not restore clipboard bytes")
            }
        }
    }

    private func publish(to board: Pasteboard) -> Bool {
        let marker = PasteboardHistoryPolicy.transientType.rawValue
        for (index, item) in items.enumerated() {
            // These are opaque item identities assigned by the new owner, indexed from one.
            let id = PasteboardItemID(bitPattern: index + 1)!
            for flavor in item {
                guard PasteboardPutItemFlavor(board, id, flavor.name as CFString, flavor.bytes as CFData,
                                             flavor.flags) == noErr else { return false }
            }
            if !item.contains(where: { $0.name == marker }),
               PasteboardPutItemFlavor(board, id, marker as CFString, Data() as CFData, []) != noErr { return false }
        }
        return true
    }
}

/// Keeps a slow clipboard data provider from blocking every subsequent dictation.
final class ClipboardSnapshotReader {
    static let shared = ClipboardSnapshotReader()
    private let queue: DispatchQueue
    private let available = DispatchSemaphore(value: 1)

    /// Uses one serial worker; tests can drain a private worker without reading the system clipboard.
    init(queue: DispatchQueue = DispatchQueue(label: "com.mytype.clipboard-snapshot", qos: .userInitiated)) {
        self.queue = queue
    }

    /// Serialize raw writes with reads. A stalled provider may delay cleanup, so the operation
    /// rechecks the expected clipboard generation on this queue before clearing anything.
    func restore(_ operation: @escaping () -> Void) {
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            operation()
            finished.signal()
        }
        _ = finished.wait(timeout: .now() + TextDeliveryConfiguration().clipboardSnapshotTimeoutSeconds)
    }

    /// Waits for at most one read, without queuing more reads behind a stalled provider.
    ///
    /// Args:
    ///   timeout: Maximum time the caller waits for clipboard data.
    ///   operation: Read-only materialization; a late completion must never write or paste.
    /// Returns:
    ///   A complete snapshot, or an incomplete snapshot when busy, timed out or unreadable.
    func read(timeout: TimeInterval, operation: @escaping () -> ClipboardSnapshot) -> ClipboardSnapshot {
        let unavailable = ClipboardSnapshot(items: [], changeCount: -1, isComplete: false)
        guard available.wait(timeout: .now()) == .success else { return unavailable }
        let ready = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<ClipboardSnapshot?>(initialState: nil)
        queue.async { [self] in
            let snapshot = operation()
            result.withLock { $0 = snapshot }
            available.signal()
            ready.signal()
        }
        guard ready.wait(timeout: .now() + timeout) == .success else { return unavailable }
        return result.withLock { $0 ?? unavailable }
    }
}
