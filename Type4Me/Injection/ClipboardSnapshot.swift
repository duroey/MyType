import AppKit
import Foundation
import os

struct ClipboardSnapshot: Sendable {
    struct Item: Sendable {
        let types: [NSPasteboard.PasteboardType]
        let data: [NSPasteboard.PasteboardType: Data]
    }
    let items: [Item]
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

    /// Reads formats on the bounded reader's worker; this operation never modifies the pasteboard.
    private static func materialize(
        from pb: NSPasteboard, configuration: TextDeliveryConfiguration
    ) -> ClipboardSnapshot {
        let changeCount = pb.changeCount
        if #available(macOS 15.4, *), pb.accessBehavior == .alwaysDeny {
            return ClipboardSnapshot(items: [], changeCount: changeCount, isComplete: false)
        }
        var items: [Item] = []
        var byteCount = 0
        let originalItems = pb.pasteboardItems ?? []
        guard originalItems.count <= configuration.maximumClipboardSnapshotItems else {
            return ClipboardSnapshot(items: [], changeCount: changeCount, isComplete: false)
        }
        for pbItem in originalItems {
            // File promises represent a future transfer, not materialized clipboard data.
            guard !pbItem.types.contains(where: { $0.rawValue.localizedCaseInsensitiveContains("promise") }) else {
                return ClipboardSnapshot(items: [], changeCount: changeCount, isComplete: false)
            }
            var dataMap: [NSPasteboard.PasteboardType: Data] = [:]
            for type in pbItem.types {
                guard let data = pbItem.data(forType: type),
                      data.count <= configuration.maximumClipboardSnapshotBytes - byteCount else {
                    return ClipboardSnapshot(items: [], changeCount: changeCount, isComplete: false)
                }
                byteCount += data.count
                dataMap[type] = data
            }
            items.append(Item(types: pbItem.types, data: dataMap))
        }
        return ClipboardSnapshot(items: items, changeCount: changeCount, isComplete: pb.changeCount == changeCount)
    }

    /// Restores a complete snapshot only while this delivery still owns the clipboard.
    ///
    /// Args:
    ///   pb: Clipboard that held the temporary text.
    ///   expectedChangeCount: Generation owned by the temporary write.
    func restore(
        to pb: NSPasteboard = .general,
        expectedChangeCount: Int
    ) {
        guard isComplete, pb.changeCount == expectedChangeCount else { return }
        let restoredItems = items.map { item in
            let pbItem = NSPasteboardItem()
            for type in item.types {
                if let data = item.data[type] {
                    pbItem.setData(data, forType: type)
                }
            }
            PasteboardHistoryPolicy.markTransient(pbItem)
            return pbItem
        }
        guard pb.changeCount == expectedChangeCount else { return }
        pb.clearContents()
        guard !restoredItems.isEmpty else { return }
        pb.writeObjects(restoredItems)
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
