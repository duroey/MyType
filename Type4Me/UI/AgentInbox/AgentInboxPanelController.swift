import AppKit
import Combine
import SwiftUI

enum AgentInboxPresentation: Equatable {
    case userRequested
    /// Manual reveal that preserves the editor's existing keyboard focus.
    case companionRequested
    case taskCompleted
    case needsResponse
    case taskFailed

    var requestsKeyboardFocus: Bool { self == .userRequested }
    var isUserInitiated: Bool { self == .userRequested || self == .companionRequested }

    /// Hides an automatic notification only after every reason to keep reading is cleared.
    ///
    /// Args:
    ///   items: Complete current queue after a store mutation has finished.
    ///   configurationError: Whether invalid configuration prevents live monitoring.
    ///   isOpening: Whether native navigation is in progress.
    ///   hasOpenFailure: Whether the user needs to see a navigation error.
    ///   hasSourceIssue: Whether a source warning still needs to remain visible.
    ///
    /// Returns:
    ///   True for a quiet automatic panel; manually opened panels always stay visible.
    func shouldHideWhenQuiet(
        items: [AgentInboxItem], configurationError: Bool = false,
        isOpening: Bool = false, hasOpenFailure: Bool = false, hasSourceIssue: Bool = false
    ) -> Bool {
        !isUserInitiated && !configurationError && !hasSourceIssue && !isOpening && !hasOpenFailure
            && !items.contains(where: \.needsAttention)
    }
}

/// Shared sizing configuration for the native panel and its measured SwiftUI content.
struct AgentInboxPanelLayout {
    var preferredWidth: CGFloat = 380
    var maximumVisibleItems = 3
    var estimatedHeaderHeight: CGFloat = 88
    var estimatedRowHeight: CGFloat = 160
    var estimatedEmptyHeight: CGFloat = 144
    var screenInset: CGFloat = 0
    var rowSpacing: CGFloat = TF.spacingSM
    var listBottomInset: CGFloat = TF.spacingMD

    /// Fits the current content while capping the viewport at the first three rows.
    ///
    /// Args:
    ///   itemIDs: Queue identities in their current presentation order.
    ///   measurements: Intrinsic heights from the current language, width, and row content.
    ///
    /// Returns:
    ///   The desired panel height before clamping to the available display area.
    func contentHeight(itemIDs: [String], measurements: [AgentInboxMeasuredElement: CGFloat]) -> CGFloat {
        let header = measurements[.header] ?? estimatedHeaderHeight
        let warning = measurements[.warning] ?? 0
        guard !itemIDs.isEmpty else {
            return ceil(header + warning + (measurements[.empty] ?? estimatedEmptyHeight))
        }
        let visibleIDs = itemIDs.prefix(max(1, maximumVisibleItems))
        let rows = CGFloat(visibleIDs.count) * minimumRowHeight(itemIDs: itemIDs, measurements: measurements)
        return ceil(header + warning + rows + CGFloat(max(0, visibleIDs.count - 1)) * rowSpacing + listBottomInset)
    }

    /// Gives every row enough space to prevent shorter later cards exceeding the three-row limit.
    ///
    /// Args:
    ///   itemIDs: Ordered queue identities, with only the visible prefix used for sizing.
    ///   measurements: Natural content heights measured before applying the minimum row height.
    ///
    /// Returns:
    ///   The tallest natural height in the visible prefix; longer later rows remain unconstrained.
    func minimumRowHeight(itemIDs: [String], measurements: [AgentInboxMeasuredElement: CGFloat]) -> CGFloat {
        itemIDs.prefix(max(1, maximumVisibleItems)).map { measurements[.row($0)] ?? estimatedRowHeight }.max()
            ?? estimatedRowHeight
    }

    /// Anchors every presentation to the display's upper-right usable corner.
    ///
    /// Args:
    ///   contentHeight: Measured content height, including header and list padding.
    ///   visibleFrame: Usable display area, excluding the menu bar and Dock.
    ///
    /// Returns:
    ///   A display-bounded frame whose upper-right corner stays fixed as content changes.
    func frame(contentHeight: CGFloat, visibleFrame: NSRect) -> NSRect {
        let inset = screenInset
        let width = min(max(0, preferredWidth), max(0, visibleFrame.width - inset * 2))
        let height = min(max(0, contentHeight), max(0, visibleFrame.height - inset * 2))
        let right = visibleFrame.maxX - inset
        let top = visibleFrame.maxY - inset
        return NSRect(x: right - width, y: top - height, width: width, height: height)
    }
}

enum AgentInboxMeasuredElement: Hashable {
    case header, warning, empty
    case row(String)
}

@MainActor
private final class AgentInboxPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AgentInboxPanelController: NSObject, NSWindowDelegate {
    static let shared = AgentInboxPanelController()

    private let layout: AgentInboxPanelLayout
    private let storeProvider: @MainActor () -> AgentInboxStore
    private let presentOverride: ((AgentInboxPresentation) -> Void)?
    private let dismissOverride: (() -> Void)?
    private var panel: AgentInboxPanel?
    private var model: AgentInboxViewModel?
    private var contentHeight: CGFloat?
    private var storeObserver: AnyCancellable?
    private var navigationObserver: AnyCancellable?
    private(set) var presentation: AgentInboxPresentation?

    /// Creates a persistent queue without a window, timers, or global interaction observers.
    ///
    /// Args:
    ///   layout: Shared content sizing and screen margins.
    ///   storeProvider: Supplies the shared inbox only when native presentation needs it.
    ///   present: Optional window-free presentation observer for isolated checks.
    ///   dismiss: Optional window-free counterpart for explicit dismissal.
    init(
        layout: AgentInboxPanelLayout = AgentInboxPanelLayout(),
        storeProvider: @escaping @MainActor () -> AgentInboxStore = { AgentInboxStore.shared },
        present: ((AgentInboxPresentation) -> Void)? = nil,
        dismiss: (() -> Void)? = nil
    ) {
        self.layout = layout
        self.storeProvider = storeProvider
        presentOverride = present
        dismissOverride = dismiss
        super.init()
    }

    /// Opens the persistent queue from its menu entry, allowing keyboard interaction.
    func show() {
        present(.userRequested)
    }

    /// Toggles the shared queue without moving keyboard focus away from the editor.
    /// An automatic notification becomes a persistent manual presentation.
    func toggle() {
        if presentation?.isUserInitiated == true {
            close()
            return
        }
        present(.companionRequested)
    }

    /// Shows a fresh completion without taking focus from the user's current work.
    ///
    /// Args:
    ///   item: Verified completed session snapshot after store deduplication.
    func showCompletion(_ item: AgentInboxItem) {
        guard item.status == .completed else { return }
        present(.taskCompleted)
    }

    /// Shows an unresolved question or approval without taking keyboard focus.
    ///
    /// Args:
    ///   item: Current queue snapshot containing a native pending request.
    func showRequest(_ item: AgentInboxItem) {
        guard !item.pendingRequests.isEmpty else { return }
        present(.needsResponse)
    }

    /// Shows a newly failed task while the current editor keeps keyboard focus.
    func showFailure(_ item: AgentInboxItem) {
        guard item.status == .failed else { return }
        present(.taskFailed)
    }

    /// Hiding the panel also silences the optional prompts currently shown.
    /// Blocking requests and unread results retain their normal lifecycle.
    func close() {
        if presentation != nil {
            let store = storeProvider()
            for item in store.items.prefix(layout.maximumVisibleItems) where item.hasOnlyOptionalQuestions {
                store.quietQuestions(in: item.id, matching: Set(item.pendingRequests.map(\.id)))
            }
        }
        presentation = nil
        model?.resetPresentation()
        if let dismissOverride { dismissOverride() } else { panel?.orderOut(nil) }
    }

    /// Releases the panel during application shutdown without consuming messages.
    func stop() {
        storeObserver = nil
        navigationObserver = nil
        close()
        panel?.delegate = nil
        panel?.contentView = nil
        panel = nil
        model = nil
        contentHeight = nil
    }

    /// Presents attention updates automatically, or keeps a manually opened queue visible.
    ///
    /// Args:
    ///   reason: Only the original status-menu reveal requests keyboard focus.
    private func present(_ reason: AgentInboxPresentation) {
        if reason.isUserInitiated || presentation?.isUserInitiated != true { presentation = reason }
        observeStoreIfNeeded()
        if let presentOverride {
            presentOverride(reason)
            return
        }
        if panel == nil { createPanel() }
        guard let panel else { return }
        resizeToContent()
        if reason.requestsKeyboardFocus {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// Consume the exact snapshot, including when a native receipt beat the navigation callback.
    /// An intentional visit to an already empty inbox should still show its empty state.
    func acknowledgeOpened(_ selected: AgentInboxItem) {
        storeProvider().acknowledgeOpened(selected)
        closeIfEmpty()
    }

    private func closeIfEmpty() {
        let store = storeProvider()
        guard presentation != nil, store.items.isEmpty,
              !store.configurationError, store.sourceIssues.isEmpty else { return }
        close()
    }

    /// Observe the same navigation state that drives the visible rows.
    func bindNavigation(_ model: AgentInboxViewModel) {
        self.model = model
        navigationObserver = model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcileVisibility() }
    }

    /// Hosts the persistent queue and its native navigation callbacks.
    private func createPanel() {
        let store = storeProvider()
        let model = AgentInboxViewModel(markRead: { [weak self] selected in
            self?.acknowledgeOpened(selected)
        })
        let panel = AgentInboxPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        // Float above app windows while leaving the system menu bar and menus unobscured.
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // Keep the panel in desktop Spaces so a full-screen switch preserves its open state.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenNone]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        bindNavigation(model)
        self.panel = panel
        contentHeight = layout.contentHeight(itemIDs: store.items.map(\.id), measurements: [:])
        let hosting = NSHostingView(rootView: AgentInboxView(
            store: store, model: model, layout: layout,
            onClose: { [weak self] in self?.close() },
            onContentHeightChange: { [weak self] height in
                guard let self, height.isFinite, height > 0, self.contentHeight != height else { return }
                self.contentHeight = height
                self.resizeToContent()
            }
        ))
        // Only measured content controls the panel size; scrolling never expands it past three rows.
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
    }

    /// Reapplies display bounds when the queue moves to a different screen.
    ///
    /// Args:
    ///   notification: AppKit notification identifying the panel whose display changed.
    func windowDidChangeScreen(_ notification: Notification) {
        guard let panel, (notification.object as? NSWindow) === panel else { return }
        resizeToContent()
    }

    /// Observes completed queue mutations without polling.
    private func observeStoreIfNeeded() {
        guard storeObserver == nil else { return }
        storeObserver = storeProvider().objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcileVisibility() }
    }

    /// Reconciles the latest state after remove/append notifications settle on the main queue.
    ///
    /// Returns:
    ///   Nothing. Quiet automatic presentations close without consuming or deleting any row.
    private func reconcileVisibility() {
        guard let presentation else { return }
        let store = storeProvider()
        // A native read can remove the selected row while its opener is still waiting for
        // window confirmation. Retire only that obsolete operation, never a replacement row.
        if let id = model?.openingID ?? model?.failedID, !store.items.contains(where: { $0.id == id }) {
            closeIfEmpty()
            guard self.presentation != nil else { return }
            model?.resetPresentation()
        }
        if presentation.shouldHideWhenQuiet(
            items: store.items, configurationError: store.configurationError,
            isOpening: model?.openingID != nil,
            hasOpenFailure: model?.failure != nil,
            hasSourceIssue: !store.sourceIssues.isEmpty
        ) {
            close()
        }
    }

    /// Fits the measured message viewport without revealing a hidden panel.
    private func resizeToContent() {
        guard let panel, let contentHeight else { return }
        guard let screen = (panel.isVisible ? panel.screen : nil)
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = layout.frame(contentHeight: contentHeight, visibleFrame: screen.visibleFrame)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: panel.isVisible)
    }
}
