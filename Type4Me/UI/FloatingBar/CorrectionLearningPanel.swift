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
}

@MainActor
private final class CorrectionLearningPanelState: ObservableObject {
    @Published var candidate: CorrectionCandidate?
    @Published var status: CorrectionLearningPanelStatus = .candidate
    @Published var remainingSeconds = 12
    @Published var isPresented = false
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
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        animationBehavior = .utilityWindow
        updateAppearance()
    }

    // Mirrors FloatingBarPanel's lookup rather than sharing one, so this file
    // stays clear of the recording-theme refactor in flight on PR #288.
    func updateAppearance() {
        let themeRaw = UserDefaults.standard.string(forKey: RecordingTheme.storageKey)
            ?? RecordingTheme.defaultValue.rawValue
        let theme = RecordingTheme(rawValue: themeRaw) ?? .dark
        appearance = theme == .light ? NSAppearance(named: .aqua) : NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func positionAboveFloatingBar() {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let x = visible.midX - frame.width / 2
        let y = visible.origin.y + TF.barBottomOffset + TF.barHeight + 18
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}

@MainActor
final class CorrectionLearningPanelController {
    private let panel: CorrectionLearningPanel
    private let state = CorrectionLearningPanelState()
    private var lifecycleTask: Task<Void, Never>?
    private var generation = 0

    init() {
        let frame = NSRect(x: 0, y: 0, width: 500, height: 200)
        panel = CorrectionLearningPanel(contentRect: frame)
        let hosting = NSHostingView(rootView: CorrectionLearningCardView(
            state: state,
            onDismiss: { [weak self] in self?.dismiss() }
        ))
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
    ///   candidate: Correction shown in the card.
    ///   status: Initial state, matching the actual persistence result.
    ///   onLearn: Optional legacy save action.
    ///   onIgnore: Notification when the card is dismissed.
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
        state.candidate = candidate
        state.status = status
        state.remainingSeconds = 12
        state.isPresented = true
        state.onLearn = onLearn
        state.onIgnore = onIgnore
        state.onUndo = onUndo
        panel.updateAppearance()
        panel.positionAboveFloatingBar()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        scheduleAutoIgnore()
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
        lifecycleTask?.cancel()
        lifecycleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    /// Keeps a failed legacy save visible with its original retry action.
    func showSaveFailure() {
        state.status = .saveFailed
        state.onUndo = nil
        state.remainingSeconds = 12
        scheduleAutoIgnore()
    }

    /// Keeps a failed undo visible with the saved correction and retry action.
    func showUndoFailure() {
        guard state.onUndo != nil else { return }
        state.status = .undoFailed
        state.remainingSeconds = 12
        scheduleAutoIgnore()
    }

    /// Dismisses the current notice without changing the saved dictionary.
    func hide() {
        generation &+= 1
        lifecycleTask?.cancel()
        lifecycleTask = nil
        state.onLearn = nil
        state.onIgnore = nil
        state.onUndo = nil
        state.isPresented = false
        guard panel.isVisible else { return }
        let expectedGeneration = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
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

    /// Starts the existing dismissal countdown for this presentation only.
    private func scheduleAutoIgnore() {
        lifecycleTask?.cancel()
        let expectedGeneration = generation
        lifecycleTask = Task { [weak self] in
            for remaining in stride(from: 11, through: 0, by: -1) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.generation == expectedGeneration
                else { return }
                self.state.remainingSeconds = remaining
            }
            guard let self, self.generation == expectedGeneration else { return }
            self.dismiss()
        }
    }
}

private struct CorrectionLearningCardView: View {
    @ObservedObject var state: CorrectionLearningPanelState
    let onDismiss: @MainActor () -> Void
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault
    @AppStorage(RecordingTheme.storageKey) private var storedTheme = RecordingTheme.defaultValue

    private var theme: RecordingTheme { storedTheme }
    private var language: AppLanguage { AppLanguage(rawValue: languageRaw) ?? .current }

    var body: some View {
        ZStack {
            if let candidate = state.candidate, !state.status.isConfirmation {
                HStack(spacing: 28) {
                    Text(candidate.wrongText)
                        .strikethrough()
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 165, alignment: .trailing)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(primaryText)
                    Text(candidate.correctedText)
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 165, alignment: .leading)
                }
                .font(.system(size: 20, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if state.status.isConfirmation {
                Text(state.status == .undone
                    ? localized("已撤销本次学习", "Undid this correction")
                    : localized("已加入个人词库", "Added to your vocabulary"))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    animatedStatusIcon
                    Text(state.status.title(language: language))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(primaryText)
                    Spacer()
                }

                Spacer()

                if !state.status.isConfirmation {
                    HStack(spacing: 10) {
                        Text(footerText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(secondaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        Button(dismissTitle) {
                            onDismiss()
                        }
                        .buttonStyle(
                            CorrectionCardButtonStyle(isPrimary: false, theme: theme, fixedWidth: 96)
                        )

                        Button(state.status.actionTitle(language: language) ?? "") {
                            if state.status.allowsUndo {
                                state.onUndo?()
                            } else {
                                state.onLearn?()
                            }
                        }
                        .buttonStyle(CorrectionCardButtonStyle(isPrimary: true, theme: theme))
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(cardFill)
                .overlay {
                    // The dark card separates itself from any host window by
                    // luminance alone; the light one needs a rim or it dissolves
                    // into a white page underneath.
                    if theme == .light {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(TF.floatingBorderLight, lineWidth: 0.5)
                    }
                }
        )
        .padding(6)
        .environment(\.colorScheme, theme == .light ? .light : .dark)
    }

    private var cardFill: Color {
        theme == .light
            ? TF.floatingBackgroundLight.opacity(0.98)
            : Color(red: 0.095, green: 0.095, blue: 0.095).opacity(0.98)
    }

    private var primaryText: Color {
        theme == .light ? TF.floatingTextLight : Color(red: 1, green: 1, blue: 1)
    }

    private var secondaryText: Color {
        theme == .light
            ? TF.floatingTextSecondaryLight
            : Color(red: 138 / 255, green: 138 / 255, blue: 138 / 255)
    }

    @ViewBuilder
    private var animatedStatusIcon: some View {
        if #available(macOS 15.0, *), state.status == .candidate {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(primaryText)
                .symbolEffect(.breathe, options: .repeating, isActive: state.isPresented)
        } else {
            Image(systemName: state.status == .candidate ? "sparkles" : statusIcon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(primaryText)
                .symbolEffect(
                    .pulse,
                    options: .repeating,
                    isActive: state.isPresented && state.status == .candidate
                )
        }
    }

    /// Selects text using the observed language, including while the panel is open.
    ///
    /// Args:
    ///   zh: Chinese text.
    ///   en: English text.
    ///
    /// Returns:
    ///   Text for the current language setting.
    private func localized(_ zh: String, _ en: String) -> String {
        language == .zh ? zh : en
    }

    private var footerText: String {
        if state.status == .undoFailed {
            return localized("这次纠正仍然保留", "This correction is still saved")
        }
        if state.status.allowsUndo {
            return localized("已保存这次纠正", "This correction has been saved")
        }
        return localized("添加到热词和片段替换", "Add to hotwords and replacements")
    }

    private var dismissTitle: String {
        if state.status.allowsUndo {
            return localized("关闭 (\(state.remainingSeconds)s)", "Close (\(state.remainingSeconds)s)")
        }
        return localized("忽略 (\(state.remainingSeconds)s)", "Ignore (\(state.remainingSeconds)s)")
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

private struct CorrectionCardButtonStyle: ButtonStyle {
    let isPrimary: Bool
    var theme: RecordingTheme = .dark
    var fixedWidth: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(labelColor)
            .padding(.horizontal, fixedWidth == nil ? 14 : 0)
            .frame(width: fixedWidth, height: 34)
            .background(
                Capsule().fill(fillColor(isPressed: configuration.isPressed))
            )
    }

    /// The primary button is the card's one high-contrast element, so it stays
    /// inverted against the card fill in both themes.
    private var labelColor: Color {
        switch (theme, isPrimary) {
        case (.dark, true): Color.black
        case (.dark, false): Color.white
        case (.light, true): Color.white
        case (.light, false): TF.floatingTextLight
        }
    }

    private func fillColor(isPressed: Bool) -> Color {
        switch (theme, isPrimary) {
        case (.dark, true):
            TF.floatingControlLight.opacity(isPressed ? 0.78 : 1)
        case (.dark, false):
            TF.floatingControl.opacity(isPressed ? 0.76 : 1)
        case (.light, true):
            TF.floatingTextLight.opacity(isPressed ? 0.78 : 1)
        // The light secondary fill is a wash over the card rather than an opaque
        // capsule, so pressing has to deepen it instead of fading it out.
        case (.light, false):
            Color.black.opacity(isPressed ? 0.13 : 0.07)
        }
    }
}
