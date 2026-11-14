import AppKit
import SwiftUI

enum CorrectionLearningPanelStatus: Equatable {
    case candidate
    case learned
    case automaticallyLearned
    case undone
    case saveFailed
    case undoFailed

    var allowsUndo: Bool {
        self == .automaticallyLearned || self == .undoFailed
    }

    var isConfirmation: Bool {
        self == .learned || self == .undone
    }

    /// Returns a status label for the currently selected app language.
    ///
    /// Args:
    ///   language: Language used by the visible panel.
    ///
    /// Returns:
    ///   The status label, without implying that a failed operation succeeded.
    func title(language: AppLanguage) -> String {
        switch self {
        case .candidate:
            return language == .zh
                ? "\(AppIdentity.displayName) 发现了一次纠正"
                : "\(AppIdentity.displayName) detected a correction"
        case .learned: return language == .zh ? "已学习" : "Learned"
        case .automaticallyLearned: return language == .zh ? "已记住" : "Remembered"
        case .undone: return language == .zh ? "已撤销" : "Undone"
        case .saveFailed: return language == .zh ? "保存失败，请重试" : "Couldn’t save. Try again"
        case .undoFailed: return language == .zh ? "撤销失败，请重试" : "Couldn’t undo. Try again"
        }
    }

    /// Returns the action available for this status in the chosen language.
    ///
    /// Args:
    ///   language: Language used by the visible panel.
    ///
    /// Returns:
    ///   An action label, or nil for a completed confirmation.
    func actionTitle(language: AppLanguage) -> String? {
        switch self {
        case .candidate: return language == .zh ? "添加" : "Add"
        case .saveFailed: return language == .zh ? "重试" : "Retry"
        case .automaticallyLearned: return language == .zh ? "撤销" : "Undo"
        case .undoFailed: return language == .zh ? "重试撤销" : "Retry undo"
        case .learned, .undone: return nil
        }
    }

    /// Builds the single-line notice without presenting a failed save as learned.
    ///
    /// Args:
    ///   correctedText: The full spelling saved by the learning service.
    ///   language: Language currently selected in the app.
    ///
    /// Returns:
    ///   A localized message; the view truncates only its visual presentation.
    func message(correctedText: String, language: AppLanguage) -> String {
        let label = title(language: language)
        switch self {
        case .candidate, .learned, .automaticallyLearned, .undone:
            return correctedText.isEmpty ? label : "\(label) \(correctedText)"
        case .saveFailed, .undoFailed:
            return label
        }
    }
}

private enum CorrectionLearningToastLayout {
    /// Measures one line within the existing recording bar's size limits.
    ///
    /// Args:
    ///   status: The operation's actual persistence state.
    ///   correctedText: The full spelling to display.
    ///   language: Current app language.
    ///   style: Current recording bar style.
    ///
    /// Returns:
    ///   The capsule size, excluding the shared floating-panel shadow margin.
    static func contentSize(
        status: CorrectionLearningPanelStatus,
        correctedText: String,
        language: AppLanguage,
        style: RecordingIndicatorStyle
    ) -> NSSize {
        let message = status.message(correctedText: correctedText, language: language)
        let textWidth = (message as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: TF.correctionToastFontSize, weight: .medium),
        ]).width
        let actionWidth = status.actionTitle(language: language).map {
            ($0 as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: TF.correctionToastFontSize, weight: .semibold),
            ]).width + TF.correctionToastItemGap * 3
        } ?? 0
        let width = TF.correctionToastHorizontalInset * 2
            + TF.correctionToastIconSize + TF.correctionToastItemGap + textWidth + actionWidth
        return NSSize(
            width: min(TF.barWidth, max(TF.barWidthCompact, ceil(width))),
            height: style == .compact ? TF.compactIndicatorHeight : TF.barHeight
        )
    }
}

@MainActor
private final class CorrectionLearningPanelState: ObservableObject {
    @Published var candidate: CorrectionCandidate?
    @Published var status: CorrectionLearningPanelStatus = .candidate
    var onLearn: (@MainActor () -> Void)?
    var onIgnore: (@MainActor () -> Void)?
    var onUndo: (@MainActor () -> Void)?
}

private final class CorrectionLearningPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        // The controller owns the one opacity transition. AppKit must not add
        // a separate window zoom while the notice is appearing or disappearing.
        animationBehavior = .none
        updateAppearance()
    }

    /// Applies the user's current recording-bar appearance without taking focus.
    func updateAppearance() {
        let themeRaw = UserDefaults.standard.string(forKey: RecordingTheme.storageKey)
            ?? RecordingTheme.defaultValue.rawValue
        let theme = RecordingTheme(rawValue: themeRaw) ?? .dark
        appearance = theme == .light ? NSAppearance(named: .aqua) : NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

}

@MainActor
final class CorrectionLearningPanelController {
    private let panel: CorrectionLearningPanel
    private let state = CorrectionLearningPanelState()
    private var lifecycleTask: Task<Void, Never>?
    private var generation = 0

    init() {
        let size = FloatingBarPanelLayout.fallback(for: .regular).panelSize
        let frame = NSRect(origin: .zero, size: size)
        panel = CorrectionLearningPanel(contentRect: frame)
        let hosting = NSHostingView(rootView: CorrectionLearningToastView(
            state: state,
            onSizeChange: { [weak self] size in self?.updateLayout(contentSize: size) }
        ))
        // Match the recording panel: the controller owns the window size.
        // Intrinsic hosting constraints otherwise compete with setFrame.
        hosting.sizingOptions = []
        hosting.frame = frame
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.setFrame(frame, display: false)
    }

    /// Presents a correction requiring explicit confirmation for legacy callers.
    ///
    /// Args:
    ///   candidate: Detected correction to display.
    ///   onLearn: Action that persists the correction.
    ///   onIgnore: Notification after the candidate is dismissed or times out.
    func show(
        candidate: CorrectionCandidate,
        onLearn: @escaping () -> Void,
        onIgnore: @escaping () -> Void
    ) {
        present(
            candidate: candidate,
            status: .candidate,
            onLearn: onLearn,
            onIgnore: onIgnore,
            onUndo: nil
        )
    }

    /// Shows a successfully saved automatic correction without stealing focus.
    ///
    /// Args:
    ///   candidate: Correction already persisted by the learning service.
    ///   onUndo: Main-actor action that reverses the saved correction. The caller
    ///     reports its result with showUndone or showUndoFailure.
    ///   onDismiss: Notification after this notice is closed or times out.
    func showAutomaticLearning(
        candidate: CorrectionCandidate,
        onUndo: @escaping @MainActor () -> Void,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        present(
            candidate: candidate,
            status: .automaticallyLearned,
            onLearn: nil,
            onIgnore: onDismiss,
            onUndo: onUndo
        )
    }

    /// Presents one correction and resets callbacks from any previous notice.
    ///
    /// Args:
    ///   candidate: Correction shown in the notice.
    ///   status: Initial state, matching the actual persistence result.
    ///   onLearn: Optional legacy save action.
    ///   onIgnore: Notification when the notice is dismissed.
    ///   onUndo: Optional main-actor action for a saved automatic correction.
    private func present(
        candidate: CorrectionCandidate,
        status: CorrectionLearningPanelStatus,
        onLearn: (@MainActor () -> Void)?,
        onIgnore: @escaping @MainActor () -> Void,
        onUndo: (@MainActor () -> Void)?
    ) {
        generation &+= 1
        lifecycleTask?.cancel()
        let wasVisible = panel.isVisible
        state.candidate = candidate
        state.status = status
        state.onLearn = onLearn
        state.onIgnore = onIgnore
        state.onUndo = onUndo
        panel.updateAppearance()
        refreshLayout()
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.ignoresMouseEvents = false
        if !wasVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        // A newer word replaces the visible notice in place. Never replay the
        // entrance by first clearing its opacity, including during a fade-out.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = transitionDuration(TF.correctionToastFadeInSeconds)
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        scheduleDismissal()
    }

    /// Confirms a successful explicit save for legacy callers.
    func showLearned() {
        showConfirmation(.learned)
    }

    /// Confirms an undo only after the caller has successfully restored storage.
    func showUndone() {
        showConfirmation(.undone)
    }

    /// Shows a completed operation briefly, removing all actionable callbacks.
    ///
    /// Args:
    ///   status: Successful save or undo confirmation to display.
    private func showConfirmation(_ status: CorrectionLearningPanelStatus) {
        state.status = status
        state.onLearn = nil
        state.onIgnore = nil
        state.onUndo = nil
        refreshLayout()
        scheduleDismissal()
    }

    /// Keeps a failed legacy save visible with its original retry action.
    func showSaveFailure() {
        state.status = .saveFailed
        state.onUndo = nil
        refreshLayout()
        scheduleDismissal()
    }

    /// Keeps a failed undo visible with the saved correction and retry action.
    func showUndoFailure() {
        guard state.onUndo != nil else { return }
        state.status = .undoFailed
        refreshLayout()
        scheduleDismissal()
    }

    /// Keeps completed notices on their existing timer when the observed field is left or submitted.
    ///
    /// Args:
    ///   reason: Original observation boundary; recording and policy changes still dismiss immediately.
    func hideAfterObservationEnds(reason: UserEditObservationEndReason) {
        switch reason {
        case .timeout, .valueCleared, .structureChanged, .elementDestroyed, .readFailure, .appTerminated:
            if state.status.allowsUndo || state.status.isConfirmation { return }
        case .nextRecording, .settingsDisabled, .appBlacklisted, .cancelled, .reviseStarted, .reviseApplied:
            break
        }
        hide()
    }

    /// Dismisses the current notice without changing the saved dictionary.
    func hide() {
        generation &+= 1
        lifecycleTask?.cancel()
        lifecycleTask = nil
        state.onLearn = nil
        state.onIgnore = nil
        state.onUndo = nil
        panel.ignoresMouseEvents = true
        guard panel.isVisible else { return }
        let expectedGeneration = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = transitionDuration(TF.correctionToastFadeOutSeconds)
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == expectedGeneration else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    /// Closes the current notice and then notifies its owner on the main actor.
    private func dismiss() {
        let onIgnore = state.onIgnore
        hide()
        onIgnore?()
    }

    /// Removes this presentation after three seconds without a visible countdown.
    private func scheduleDismissal() {
        lifecycleTask?.cancel()
        let expectedGeneration = generation
        lifecycleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(TF.correctionToastVisibleSeconds))
            guard !Task.isCancelled, let self, self.generation == expectedGeneration else { return }
            self.dismiss()
        }
    }

    /// Resolves the single window fade using the current accessibility preference.
    ///
    /// Args:
    ///   duration: Normal fade duration from the shared design tokens.
    /// Returns:
    ///   Zero when the user has requested reduced motion, otherwise the duration.
    private func transitionDuration(_ duration: TimeInterval) -> TimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : duration
    }

    /// Sizes a newly presented notice using the current language and bar style.
    private func refreshLayout() {
        updateLayout(contentSize: CorrectionLearningToastLayout.contentSize(
            status: state.status,
            correctedText: state.candidate?.correctedText ?? "",
            language: .current,
            style: .current()
        ))
    }

    /// Keeps the notice on the same baseline as the normal dictation capsule.
    ///
    /// Args:
    ///   contentSize: Measured capsule size, before the standard shadow margin.
    private func updateLayout(contentSize: NSSize) {
        let screen = panel.isVisible ? panel.screen : FloatingBarPanel.screenUnderMouse()
        guard let screen else { return }
        let size = FloatingBarPanelLayout(contentSize: contentSize).panelSize
        let frame = FloatingBarPanel.bottomCenteredFrame(size: size, visibleFrame: screen.visibleFrame)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: panel.isVisible, animate: false)
    }
}

private struct CorrectionLearningToastView: View {
    @ObservedObject var state: CorrectionLearningPanelState
    let onSizeChange: @MainActor (NSSize) -> Void
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault
    @AppStorage(RecordingTheme.storageKey) private var theme = RecordingTheme.defaultValue
    @AppStorage(RecordingIndicatorStyle.storageKey) private var styleRaw = RecordingIndicatorStyle.defaultValue

    private var language: AppLanguage { AppLanguage(rawValue: languageRaw) ?? .current }
    private var style: RecordingIndicatorStyle { RecordingIndicatorStyle(rawValue: styleRaw) ?? .regular }
    private var message: String {
        state.status.message(correctedText: state.candidate?.correctedText ?? "", language: language)
    }
    private var contentSize: NSSize {
        CorrectionLearningToastLayout.contentSize(
            status: state.status,
            correctedText: state.candidate?.correctedText ?? "",
            language: language,
            style: style
        )
    }

    var body: some View {
        HStack(spacing: TF.correctionToastItemGap) {
            Image(systemName: statusIcon)
                .font(.system(size: TF.correctionToastIconSize, weight: .semibold))
                .frame(width: TF.correctionToastIconSize)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: TF.correctionToastFontSize, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(message)
                .accessibilityLabel(message)
            if let action = state.status.actionTitle(language: language) {
                Button(action) {
                    if state.status.allowsUndo {
                        state.onUndo?()
                    } else {
                        state.onLearn?()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: TF.correctionToastFontSize, weight: .semibold))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, TF.correctionToastItemGap)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
        }
        .foregroundStyle(theme == .light ? TF.floatingTextLight : TF.floatingText)
        .padding(.horizontal, TF.correctionToastHorizontalInset)
        .frame(width: contentSize.width, height: contentSize.height)
        .background {
            Capsule()
                .fill(theme == .light ? TF.floatingBackgroundLight : TF.floatingBackground)
                .overlay {
                    Capsule().strokeBorder(
                        theme == .light ? TF.floatingBorderLight : TF.floatingBorder,
                        lineWidth: TF.correctionToastBorderWidth
                    )
                }
                .shadow(
                    color: .black.opacity(theme == .light
                        ? TF.correctionToastLightShadowOpacity
                        : TF.correctionToastDarkShadowOpacity),
                    radius: TF.correctionToastShadowRadius,
                    y: TF.correctionToastShadowOffset
                )
        }
        .padding(TF.floatingPanelShadowInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .environment(\.colorScheme, theme == .light ? .light : .dark)
        .onChange(of: contentSize) { _, size in onSizeChange(size) }
    }

    private var statusIcon: String {
        switch state.status {
        case .candidate: return "sparkles"
        case .learned, .automaticallyLearned: return "checkmark.circle.fill"
        case .undone: return "arrow.uturn.backward.circle.fill"
        case .saveFailed, .undoFailed: return "exclamationmark.triangle.fill"
        }
    }
}
