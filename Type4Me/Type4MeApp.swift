@preconcurrency import AVFoundation
import SwiftUI

@main
struct Type4MeApp: App {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.menuBarControlCenterModel)
                .environment(appDelegate.menuBarActionCoordinator)
        } label: {
            MenuBarStatusLabel()
        }

        Window(L("MyType 设置", "MyType Settings"), id: "settings") {
            SettingsView()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.navigationModel)
                .environment(appDelegate.askAnythingCoordinator)
        }
        .defaultSize(width: 1200, height: 800)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])

        Window(L("MyType 设置向导", "MyType Setup"), id: "setup") {
            SetupWizardView()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.permissionGuideModel)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])

        Window(L("MyType 授权引导", "MyType Permissions"), id: "permission-guide") {
            PermissionGuideView(model: appDelegate.permissionGuideModel)
                .frame(minWidth: 600, idealWidth: 600, minHeight: 560, idealHeight: 600)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])

        Window(language == AppLanguage.zh.rawValue ? "MiniCPM 语音对话" : "MiniCPM voice chat", id: "minicpm-duplex") {
            MiniCPMWindow().environment(appDelegate.appState)
        }
        .defaultSize(width: 490, height: 240)
        .handlesExternalEvents(matching: [])
    }
}

@MainActor
final class RecordingControlCoordinator {
    private let onFollowUpAction: (RecordingControlAction) -> Bool
    private let onStandardAction: (RecordingControlAction) -> Void

    init(
        onFollowUpAction: @escaping (RecordingControlAction) -> Bool,
        onStandardAction: @escaping (RecordingControlAction) -> Void
    ) {
        self.onFollowUpAction = onFollowUpAction
        self.onStandardAction = onStandardAction
    }

    func perform(_ action: RecordingControlAction) {
        if onFollowUpAction(action) { return }
        onStandardAction(action)
    }
}

struct SelectionAskFollowUpStartGate {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func allowsStart(
        token: Int,
        isFollowUpActive: Bool,
        phase: FloatingBarPhase
    ) -> Bool {
        token == generation
            && isFollowUpActive
            && (phase == .preparing || phase == .recording)
    }
}

struct RecordingStartGate {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func allowsStart(token: Int) -> Bool {
        token == generation
    }
}

struct RecordingEventSupersessionGate {
    private(set) var pendingToken: Int?

    var isSuppressingEvents: Bool {
        pendingToken != nil
    }

    /// Marks events from the previous session as superseded by a queued start.
    ///
    /// Args:
    ///   token: Recording-start token that owns the queued request.
    mutating func begin(token: Int) {
        pendingToken = token
    }

    /// Ends suppression after the recognition-event stream reaches its drain marker.
    ///
    /// Args:
    ///   token: Recording-start token associated with the drain marker.
    ///
    /// Returns:
    ///   `true` when the marker belongs to the current queued request.
    @discardableResult
    mutating func finishDraining(token: Int) -> Bool {
        guard pendingToken == token else { return false }
        pendingToken = nil
        return true
    }

    /// Cancels suppression for a queued start that will no longer run.
    ///
    /// Args:
    ///   token: Recording-start token being cancelled.
    mutating func cancel(token: Int) {
        guard pendingToken == token else { return }
        pendingToken = nil
    }
}

private enum RecognitionEventBridgeItem: Sendable {
    case event(RecognitionEvent, presentationID: Int)
    case captureReleased(presentationID: Int)
    case captureStopped(presentationID: Int)
    case captureCancelled(presentationID: Int)
    case captureClaimed(token: Int, presentationID: Int, externalAudio: Bool)
    case drain(token: Int, continuation: CheckedContinuation<Bool, Never>)
}

enum RecordingStartSource: String {
    case hotkey
    case menuBar
    case focusWakeup
    case reviseHotkey
    case reviseMenuBar
    case urlScheme

    var allowsConfiguredInjectionTarget: Bool {
        self == .hotkey || self == .menuBar
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Declared first on purpose: stored properties initialize in declaration
    /// order, and the stores below open their files as soon as they are created.
    private let legacyProfileStoresReconciled: Void = AppIdentity.reconcileLegacyProfileStoresIfNeeded()

    let appState: AppState
    let appUpdater = AppUpdater()
    let permissionGuideModel = PermissionGuideModel()
    let navigationModel = AppNavigationModel()
    /// Computed dynamically per recording based on audio device topology.
    private var floatingBarController: FloatingBarController?
    private var focusWakeupController: FocusWakeupController?
    private var manualInputController: ManualInputController?
    private var manualInputStartTask: Task<Void, Never>?
    private var manualInputGeneration = 0
    private var isEditingManualInput = false
    let askAnythingStore = AskAnythingStore()
    /// Creates the shared Ask Anything coordinator with its recording runtime attached.
    lazy var askAnythingCoordinator: AskAnythingCoordinator = {
        let coordinator = AskAnythingCoordinator(store: askAnythingStore)
        coordinator.configureRuntime(
            onStartFollowUp: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onStartNewQuestion: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onFinishFollowUp: { [weak self] in
                self?.finishSelectionAskFollowUp()
            },
            onCancelFollowUp: { [weak self] in
                self?.cancelSelectionAskFollowUp()
            }
        )
        return coordinator
    }()
    private var selectionAskController: SelectionAskController?
    private lazy var recordingControlCoordinator = RecordingControlCoordinator(
        onFollowUpAction: { [weak self] action in
            self?.performSelectionAskRecordingAction(action) == true
        }
    ) { [weak self] action in
        self?.performStandardRecordingAction(action)
    }
    private let hotkeyManager = HotkeyManager()
    private let cmuxDefaultReplyController = CmuxDefaultReplyController()
    private let session = RecognitionSession()
    private var selectionAskFollowUpStartGate = SelectionAskFollowUpStartGate()
    private var recordingStartGate = RecordingStartGate()
    private var recordingEventSupersessionGate = RecordingEventSupersessionGate()
    /// Set when the app is launched/activated by a headless URL recording command,
    /// so the first-run setup wizard is not force-presented over a background
    /// recording the user triggered via Stream Deck / Shortcuts / etc.
    private var suppressSetupWizardForHeadlessLaunch = false
    private var privateVaultSetupObserver: NSObjectProtocol?
    private var recognitionEventTask: Task<Void, Never>?
    private var backupSchedulerTask: Task<Void, Never>?
    private var doubaoPreparationTask: Task<Void, Never>?
    private var doubaoPreparedDirectory: String?
    private var doubaoPreparationNeedsRetry = false
    private var doubaoPreparationGeneration = UUID()
    private var doubaoCredentialsObserver: NSObjectProtocol?
    private var recognitionEventContinuation: AsyncStream<RecognitionEventBridgeItem>.Continuation?
    private var pendingRecordingStartTask: Task<Void, Never>?
    private var inputDeviceChangeObservers: [NSObjectProtocol] = []
    private var hardwareCompanionObservers: [NSObjectProtocol] = []
    private var hardwareCompanionInputIdentity: String?
    private var hardwareCompanionRebindTask: Task<Void, Never>?
    private var hardwareCompanionInputGeneration = 0
    private var hardwareCompanionInputTransitionInProgress = false
    private var agentActivityResultObserver: NSObjectProtocol?

    private var effectiveInputDevice: AudioInputDevice?
    private var hasEstablishedInputDeviceBaseline = false
    lazy var menuBarControlCenterModel = MenuBarControlCenterModel(appState: appState)
    lazy var menuBarActionCoordinator = MenuBarActionCoordinator(
        appDelegate: self,
        model: menuBarControlCenterModel
    )

    override init() {
        KeychainService.migrateSettingsIfNeeded()
        appState = AppState()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[Type4Me] applicationDidFinishLaunching")
        // Prepare the selected offline engine independently of cloud credentials.
        // This only reads its non-secret directory setting and never opens a microphone.
        syncDoubaoOfflinePreparation()
        // Restore system volume if previous session crashed while volume was lowered
        SystemVolumeManager.restoreIfNeeded()
        #if HAS_CLOUD_SUBSCRIPTION
        AppEditionMigration.migrateIfNeeded()
        Task { await RegionDetector.detect() }
        #endif
        // Show or hide Dock icon based on user preference
        let showDock = UserDefaults.standard.object(forKey: "tf_showDockIcon") as? Bool ?? true
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
        // Private migration and optional bundled imports run only after the one vault
        // has been opened. This first check never creates a key or shows system UI.
        PrivateVaultController.shared.prepareAfterLaunch(presentSetupIfNeeded: false)
        HotwordStorage.migrateIfNeeded()
        SnippetStorage.migrateIfNeeded()
        AudioInputDevicePreferenceStore.migrateIfNeeded()
        CJKSpacingMode.migrateIfNeeded()
        ClipboardOutputPolicy.migrateIfNeeded()
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded()
        // Obsolete: speculative LLM was removed; older installs may still hold the override.
        UserDefaults.standard.removeObject(forKey: "tf_enableSpeculativeLLM")

        // Sync only a selected Volcano provider with already authorized credentials.
        VolcHotwordSyncManager.syncIfNeeded()

        // Deploy bundled models (local variant) before anything touches model paths
        ModelManager.deployBundledModelsIfNeeded()

        DebugFileLogger.startSession()
        DebugFileLogger.log("applicationDidFinishLaunching")
        DebugFileLogger.log("selected providers ASR=\(KeychainService.selectedASRProvider.rawValue) LLM=\(KeychainService.selectedLLMProvider.rawValue)")
        AgentSessionPrivacy.presentConsent = { [weak self] in
            self?.navigationModel.selectedTab = .conversationSearch
            Self.presentSettings()
        }
        AgentInboxStore.shared.onCompletion = { item in
            AgentInboxPanelController.shared.showCompletion(item)
        }
        AgentInboxStore.shared.onRequest = { item in
            AgentInboxPanelController.shared.showRequest(item)
        }
        AgentInboxStore.shared.onFailure = { item in
            AgentInboxPanelController.shared.showFailure(item)
        }
        AgentSessionPrivacyController.shared.applyCurrentChoice()
        migrateRememberedMicrophoneProfileIfNeeded()
        floatingBarController = FloatingBarController(state: appState)
        floatingBarController?.configureCompanionMenu(AnyView(
            MenuBarContent(registerWindowActions: false)
                .environment(appState)
                .environment(appUpdater)
                .environment(menuBarControlCenterModel)
                .environment(menuBarActionCoordinator)
        ))
        appState.onRecordingControlAction = { [weak self] action in
            self?.recordingControlCoordinator.perform(action)
        }

        // Bridge ASR events → AppState for floating bar display
        let session = self.session

        // 历史记录字数迁移（用 session 自带的 historyStore，迁移后 UI 能刷新）
        Task { [weak self] in
            await session.historyStore.migrateCharacterCounts()
            // Every synchronous migration above has already run, and this is the
            // only one that writes history.db. Starting backups only now keeps the
            // launch snapshot a copy of the data the app will actually run on.
            self?.startDataBackupScheduler()
        }
        Task { await askAnythingCoordinator.restoreAfterLaunch() }
        let appState = self.appState
        let focusWakeupController = FocusWakeupController(appState: appState, session: session)
        focusWakeupController.onRecordingStartRequested = { [weak self] mode, chunks, threshold, quiet in
            self?.requestRecordingStart(
                mode: mode,
                source: .focusWakeup,
                autoStopOnSilenceOverride: true,
                initialAudioChunks: chunks,
                autoStopThresholdOverride: threshold,
                quietWakeup: quiet,
                externalAudioInput: true
            ) ?? false
        }
        focusWakeupController.onRecordingCancellationRequested = { [weak self] in
            self?.cancelFocusWakeupRecording()
        }
        self.focusWakeupController = focusWakeupController
        Self.inputMonitoringStatusProvider = { [weak self] in
            self?.focusWakeupController?.diagnosticStatus ?? .disabled
        }
        Self.keyboardEventMonitorStateProvider = { [weak self] in
            self?.hotkeyManager.eventTapLifecycleStateDescription ?? "stopped"
        }
        Self.retryInputMonitoringAction = { [weak self] in
            guard let self else { return }
            switch self.appState.barPhase {
            case .recording, .preparing, .processing, .recovering: return
            default: break
            }
            self.permissionGuideModel.refresh()
            if !self.permissionGuideModel.requiredPermissionsGranted || self.permissionGuideModel.needsRestart {
                self.presentPermissionGuide()
            }
            self.focusWakeupController?.retryMonitoring()
        }

        SoundFeedback.warmUp()
        AudioInputDeviceMonitor.shared.start()
        BoyaButtonService.shared.start()
        observeEffectiveInputDeviceChanges()
        observeHardwareCompanionChanges()

        AudioKeepAliveManager.syncState()

        // Pre-warm audio subsystem and ASR connection so the first recording starts instantly
        Task { await session.warmUp() }
        session.warmUpASRConnection()

        // Bridge audio level → isolated meter (no SwiftUI observation overhead)
        Task {
            await session.setOnAudioLevel { level in
                appState.audioLevel.current = level
            }
        }
        let (recognitionEvents, recognitionEventContinuation) =
            AsyncStream<RecognitionEventBridgeItem>.makeStream()
        self.recognitionEventContinuation = recognitionEventContinuation
        Task {
            await session.setOnAutoStop { presentationID in
                recognitionEventContinuation.yield(.captureStopped(presentationID: presentationID))
            }
            await session.setOnAutoCancel { presentationID in
                recognitionEventContinuation.yield(.captureCancelled(presentationID: presentationID))
            }
            await session.setOnCaptureReleased { presentationID in
                recognitionEventContinuation.yield(.captureReleased(presentationID: presentationID))
            }
            await session.setOnPresentationEvent { event, presentationID in
                recognitionEventContinuation.yield(.event(event, presentationID: presentationID))
            }
        }
        recognitionEventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await item in recognitionEvents {
                switch item {
                case .captureClaimed(let token, let presentationID, let externalAudio):
                    guard self.recordingStartGate.allowsStart(token: token),
                          await session.isCurrentPresentation(presentationID),
                          self.recordingStartGate.allowsStart(token: token),
                          self.recordingEventSupersessionGate.finishDraining(token: token) else { continue }
                    if externalAudio {
                        self.appState.isLookToSpeakStartPending = false
                        self.focusWakeupController?.sessionDidClaimExternalAudioInput(sessionGeneration: presentationID)
                    }

                case .captureReleased(let presentationID), .captureStopped(let presentationID), .captureCancelled(let presentationID):
                    let startGeneration = self.recordingStartGate.generation
                    guard await session.isCurrentPresentation(presentationID),
                          self.recordingStartGate.generation == startGeneration,
                          !self.recordingEventSupersessionGate.isSuppressingEvents else { continue }
                    if case .captureCancelled = item {
                        appState.showFocusWaiting()
                        self.focusWakeupController?.sessionDidFalseStart()
                    } else {
                        appState.stopRecording()
                        if case .captureReleased = item {
                            self.focusWakeupController?.sessionDidFinish()
                            self.safeResetHotkeyState()
                        }
                    }

                case .drain(let token, let continuation):
                    continuation.resume(
                        returning: self.recordingEventSupersessionGate.finishDraining(token: token)
                    )

                case .event(let event, let presentationID):
                    let presentationStartGeneration = self.recordingStartGate.generation
                    guard await session.isCurrentPresentation(presentationID),
                          self.recordingStartGate.generation == presentationStartGeneration else {
                        self.handleSupersededRecognitionEvent(event)
                        continue
                    }
                    if self.recordingEventSupersessionGate.isSuppressingEvents {
                        self.handleSupersededRecognitionEvent(event)
                        continue
                    }

                    switch event {
                    case .ready:
                        NSLog("[Type4Me] ready event received")
                        DebugFileLogger.log("ready event received, current barPhase=\(String(describing: appState.barPhase))")
                        appState.markRecordingReady()
                        Task { @MainActor in
                            guard await session.isCurrentPresentation(presentationID),
                                  self.recordingStartGate.generation == presentationStartGeneration,
                                  appState.barPhase == .recording else {
                                DebugFileLogger.log("playStart aborted, barPhase=\(String(describing: appState.barPhase))")
                                return
                            }
                            NSLog("[Type4Me] playStart firing")
                            DebugFileLogger.log("playStart firing")
                            // BT wake-up preamble is baked into the sound buffer itself.
                            SoundFeedback.playStart()
                            // Lower volume after start sound finishes playing
                            let targetVolumePercent = SystemVolumeManager.configuredReductionPercent()
                            if targetVolumePercent >= 0 {
                                let delayMs = SoundFeedback.startSoundDurationMs()
                                if delayMs > 0 {
                                    try? await Task.sleep(for: .milliseconds(delayMs))
                                }
                                guard await session.isCurrentPresentation(presentationID),
                                      self.recordingStartGate.generation == presentationStartGeneration,
                                      appState.barPhase == .recording else { return }
                                SystemVolumeManager.lower(to: Float(targetVolumePercent) / 100.0)
                            }
                        }
                    case .transcript(let transcript):
                        appState.setLiveTranscript(transcript)
                        if appState.barPhase == .focusWaiting,
                           !transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            appState.markRecordingReady()
                        }
                    case .completed:
                        self.recordSelectionAskRecordingDidEnd(.finish)
                        let canReleaseSessionGates = appState.stopRecordingForCompletedASREvent()
                        let reachedDurationLimit = await session.stoppedByMaxDuration
                        guard await session.isCurrentPresentation(presentationID),
                              self.recordingStartGate.generation == presentationStartGeneration,
                              !self.recordingEventSupersessionGate.isSuppressingEvents else { continue }
                        if reachedDurationLimit {
                            appState.processingLabelOverride = L("已达最大时长", "Max duration reached")
                        }
                        if canReleaseSessionGates {
                            self.focusWakeupController?.sessionDidFinish()
                            self.hotkeyManager.isProcessing = false
                            self.safeResetHotkeyState()
                        } else {
                            DebugFileLogger.log(
                                "completed: waiting for finalized before releasing focus wakeup"
                            )
                        }
                    case .processingLabelOverride(let label):
                        appState.processingLabelOverride = label
                    case .processingResult(let text):
                        appState.showProcessingResult(text)
                        self.hotkeyManager.isProcessing = true
                    case .recoveryStarted(let text, let message):
                        appState.showRecovery(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .recoveryPrompt(let text, let message):
                        appState.showRecoveryPrompt(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .recoverySucceeded(let text, let message):
                        appState.showRecoveryResult(text: text, message: message, outcome: .success)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .recoveryFailed(let text, let message):
                        appState.showRecoveryResult(text: text, message: message, outcome: .failure)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .recoveryInterrupted(let text, let message):
                        if appState.barPhase == .recovering {
                            appState.showRecoveryResult(text: text, message: message, outcome: .warning)
                        }
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .finalized(let text, let injection, let llmFailed, let failureReason, _):
                        appState.finalize(text: text, outcome: injection, llmFailed: llmFailed, failureReason: failureReason)
                        if injection == .inserted,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.cmuxDefaultReplyController.markFocusedSurfaceUserInput()
                        }
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .macActionResult(let message, let status):
                        appState.showMacActionResult(message: message, status: status)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .agentRoutingResult(let result):
                        appState.showAgentRoutingResult(result)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .selectionAskStarted(
                        let requestID,
                        let question,
                        let selectedText,
                        let contextWasTruncated
                    ):
                        appState.cancel()
                        self.ensureSelectionAskController().begin(
                            requestID: requestID,
                            question: question,
                            selectedText: selectedText,
                            contextWasTruncated: contextWasTruncated
                        )
                        self.hotkeyManager.isProcessing = true
                    case .selectionAskAnswerDelta(let requestID, let delta):
                        self.selectionAskController?.appendAnswerDelta(requestID: requestID, delta: delta)
                    case .selectionAskAnswerCompleted(let requestID):
                        if self.selectionAskController?.completeAnswer(requestID: requestID) == true {
                            self.recordSelectionAskRecordingDidEnd(.finish)
                        }
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .selectionAskAnswerFailed(let requestID, let message):
                        if self.selectionAskController?.showError(
                            requestID: requestID,
                            message: message
                        ) == true {
                            self.recordSelectionAskRecordingDidEnd(.finish)
                        }
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseProcessing:
                        appState.showReviseProcessing()
                        self.hotkeyManager.isProcessing = true
                    case .reviseCompleted(let text, let message, let undoTicketID):
                        appState.finalizeRevise(text: text, message: message, undoTicketID: undoTicketID)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseFailed(let failure):
                        appState.showReviseError(failure)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseCancelled:
                        appState.cancel()
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseUndone(let text):
                        appState.showReviseUndone(text: text)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .error(let error):
                        appState.showError(self.userFacingMessage(for: error))
                        self.recordSelectionAskRecordingDidEnd(.cancel)
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    }
                }
            }
        }

        appState.onReviseUndo = { [weak self] ticketID in
            Task {
                let result = await ReviseCoordinator.shared.undo(ticketID: ticketID)
                await MainActor.run {
                    switch result {
                    case .success(let restoredText):
                        self?.appState.showReviseUndone(text: restoredText)
                    case .failure(let err):
                        self?.appState.showReviseError(err)
                    }
                }
            }
        }

        // Start periodic update checking
        UpdateChecker.shared.startPeriodicChecking(appState: appState)
        LLMPricingSyncService.shared.start()
        appUpdater.checkPostUpdateStatus()

        // Reconcile current mode against the active provider before hotkeys are registered.
        refreshModeAvailability()

        // Re-register when modes change in Settings
        agentActivityResultObserver = NotificationCenter.default.addObserver(
            forName: .agentActivityRoutingFinished, object: nil, queue: .main
        ) { [weak self] notification in
            guard let result = notification.object as? AgentRouterResult else { return }
            MainActor.assumeIsolated {
                guard let self, [.hidden, .done, .error].contains(self.appState.barPhase) else { return }
                self.appState.showAgentRoutingResult(result)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .modesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.refreshModeAvailability()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .manualInputSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshModeAvailability() }
        }

        NotificationCenter.default.addObserver(
            forName: .reviseSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.refreshModeAvailability()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .asrProviderDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.syncDoubaoOfflinePreparation()
                self?.refreshModeAvailability()
                VolcHotwordSyncManager.syncIfNeeded()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .asrCredentialsDidLoad, object: nil, queue: .main
        ) { notification in
            guard notification.object as? ASRProvider == .volcano else { return }
            VolcHotwordSyncManager.syncIfNeeded()
        }

        doubaoCredentialsObserver = NotificationCenter.default.addObserver(
            forName: .credentialsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDoubaoOfflinePreparation() }
        }
        // Startup migration or bundled settings may have changed selection before
        // these observers were installed. Reconcile without restarting a matching load.
        syncDoubaoOfflinePreparation()

        NotificationCenter.default.addObserver(
            forName: .focusWakeupSettingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.syncFocusWakeupState()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakSettingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.lookToSpeakSettingDidChange()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakStandbyDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.focusWakeupController?.standbySettingDidChange() }
        }

        for (name, sleeping) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.focusWakeupController?.systemSleepDidChange(sleeping) }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .privateVaultDidUnlock, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.lookToSpeakSettingDidChange()
                self?.focusWakeupController?.refreshAttentionOwnerStatus()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .privateVaultDidLock, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                KeychainService.invalidatePrivateVaultCaches()
                self?.focusWakeupController?.lookToSpeakSettingDidChange()
                self?.appState.lookToSpeakOwnerProfile = .unavailable
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakRecalibrationRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.recalibrateAttention()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakCalibrationCancellationRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.cancelAttentionCalibration()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakForgetOwnerRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.forgetAttentionOwner()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lookToSpeakOwnerStatusRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focusWakeupController?.refreshAttentionOwnerStatus()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .rememberedMicrophoneProfileDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.reconcileRememberedMicrophoneProfile(restartFocusWakeup: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let device = notification.object as? AVCaptureDevice else { return }
            MainActor.assumeIsolated { [weak self] in
                self?.handleRememberedMicrophoneConnected(device)
            }
        }

        NoiseFloorCalibrator.waitForFocusAudioRelease = { [weak self] in
            await self?.focusWakeupController?.waitForAudioRelease() ?? true
        }
        NotificationCenter.default.addObserver(
            forName: .noiseFloorCalibrationWillStart,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.focusWakeupController?.stop()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .noiseFloorCalibrationDidFinish,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let quietThreshold = notification.userInfo?["quietThreshold"] as? Float
            let result = notification.userInfo?["calibrationResult"] as? NoiseFloorCalibrationResult
            MainActor.assumeIsolated { [weak self] in
                if let result, NoiseFloorCalibrator.canApply(result), let quietThreshold {
                    self?.focusWakeupController?.applyQuietCalibration(quietThreshold)
                }
                self?.syncFocusWakeupState()
            }
        }

        // Suppress/resume hotkeys during hotkey recording
        NotificationCenter.default.addObserver(
            forName: .hotkeyRecordingDidStart,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.hotkeyManager.isSuppressed = true
            }
        }
        NotificationCenter.default.addObserver(
            forName: .hotkeyRecordingDidEnd,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.hotkeyManager.isSuppressed = false
            }
        }

        permissionGuideModel.hotkeyProbe = { [weak self] in
            self?.hotkeyManager.start() == true
        }

        hotkeyManager.onAccessibilityRevoked = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleAccessibilityRevoked()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startHotkeyWithRetry()
            self.reconcileRememberedMicrophoneProfile(restartFocusWakeup: false)
            if self.isFocusWakeupEnabled(), Self.shouldCalibrateNoiseFloorAtStartup() {
                Task {
                    await NoiseFloorCalibrator.calibrateIfNeeded()
                    await MainActor.run {
                        self.syncFocusWakeupState()
                    }
                }
            } else {
                self.syncFocusWakeupState()
            }
        }

        // Show setup wizard on first launch
        #if HAS_CLOUD_SUBSCRIPTION
        let needsSetup = !appState.hasCompletedSetup || appState.appEdition == nil
        #else
        let needsSetup = !appState.hasCompletedSetup
        #endif
        preparePrivateVaultSetupPrompt(afterPermissionSetup: needsSetup)
        // Only auto-present the first-run setup wizard on a normal, foreground
        // launch. A `type4me://` URL command may cold-launch the app; in that case
        // `application(open:)` sets `suppressSetupWizardForHeadlessLaunch` so the
        // wizard doesn't steal focus over the headless recording.
        if needsSetup {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    if self?.suppressSetupWizardForHeadlessLaunch == true {
                        DebugFileLogger.log("setup wizard suppressed: headless URL launch")
                        return
                    }
                    self?.presentSetupWizard()
                }
            }
        }

        // Start SenseVoice Python server if local ASR is selected
        let needsLocalServer = KeychainService.selectedASRProvider == .sherpa
        if needsLocalServer {
            if ModelManager.isQwen3ASRBundled {
                Task {
                    do {
                        try await SenseVoiceServerManager.shared.start()
                    } catch {
                        NSLog("[App] SenseVoice server start failed: %@", String(describing: error))
                    }
                }
            } else if KeychainService.selectedASRProvider == .sherpa {
                // Cloud-only build: local ASR not available, switch to default cloud provider
                NSLog("[App] Local ASR not available (cloud build), switching to volcano")
                KeychainService.selectedASRProvider = .volcano
            }
        }

        // UI iteration can open Settings directly without depending on the menu bar
        // status item's visibility. This launch argument is Debug-only and has no
        // effect on normal or release launches.
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--open-settings") {
            NSApp.setActivationPolicy(.regular)
            presentSettingsWhenReady(remainingAttempts: 20)
        } else {
            checkMenuBarVisibility()
        }
        #else
        // Check if menu bar icon is hidden by macOS 26+ "Allow in Menu Bar" setting
        checkMenuBarVisibility()
        #endif

        // Listen for Dock icon preference changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(dockIconPreferenceChanged(_:)),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    /// Offers shared vault setup after the existing permission wizard and outside headless recording.
    ///
    /// Args:
    ///   afterPermissionSetup: Whether first-run permissions must finish before the private-data prompt.
    private func preparePrivateVaultSetupPrompt(afterPermissionSetup: Bool) {
        if afterPermissionSetup {
            privateVaultSetupObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.appState.hasCompletedSetup else { return }
                    if let observer = self.privateVaultSetupObserver {
                        NotificationCenter.default.removeObserver(observer)
                    }
                    self.privateVaultSetupObserver = nil
                    self.schedulePrivateVaultSetupPrompt()
                }
            }
        } else {
            schedulePrivateVaultSetupPrompt()
        }
    }

    /// Defers the optional explanation until URL-launch metadata and visible windows are established.
    private func schedulePrivateVaultSetupPrompt() {
        DispatchQueue.main.asyncAfter(deadline: .now() + PrivateVaultSettings.initialPromptDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.suppressSetupWizardForHeadlessLaunch else { return }
                PrivateVaultController.shared.prepareAfterLaunch(shouldPresentSetup: { [weak self] in
                    guard let self else { return false }
                    return !self.suppressSetupWizardForHeadlessLaunch
                        && self.appState.barPhase != .recording && self.appState.barPhase != .preparing
                        && self.appState.barPhase != .processing
                })
            }
        }
    }

    private func refreshModeAvailability() {
        let provider = KeychainService.selectedASRProvider
        appState.reconcileCurrentMode(for: provider)
        updateSelectionAskShortcutHint()
        registerHotkeys(for: provider)
    }

    /// Keep the selected offline engine prepared without reading cloud credentials.
    ///
    /// A provider or directory change serially withdraws the previous preparation
    /// before starting another. Recording ownership remains inside the worker, so
    /// withdrawing a preparation never interrupts an active recognition session.
    private func syncDoubaoOfflinePreparation() {
        let config: DoubaoOfflineASRConfig?
        if KeychainService.selectedASRProvider == .doubaoOffline {
            let directory = KeychainService.loadASRPlaintextValue(
                for: .doubaoOffline, key: "runtimeDirectory"
            )
            config = DoubaoOfflineASRConfig(
                credentials: directory.map { ["runtimeDirectory": $0] } ?? [:]
            )
        } else {
            config = nil
        }
        let directory = config?.runtimeDirectory
        guard directory != doubaoPreparedDirectory || doubaoPreparationNeedsRetry else { return }
        doubaoPreparedDirectory = directory
        doubaoPreparationNeedsRetry = false
        let generation = UUID()
        doubaoPreparationGeneration = generation
        let previous = doubaoPreparationTask
        previous?.cancel()
        doubaoPreparationTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Keep rapid selection changes ordered even while initialization is pending.
            await previous?.value
            guard !Task.isCancelled else { return }
            await DoubaoOfflineASRClient.releasePreparedRuntime()
            guard !Task.isCancelled else { return }
            do {
                if let config {
                    let started = ContinuousClock.now
                    DebugFileLogger.log("doubao offline preparation started")
                    try await DoubaoOfflineASRClient.prepareRuntime(config: config)
                    try Task.checkCancellation()
                    DebugFileLogger.log("doubao offline preparation ready elapsed=\(ContinuousClock.now - started)")
                } else {
                    DebugFileLogger.log("doubao offline preparation released after provider change")
                }
                await self?.finishDoubaoOfflinePreparation(generation: generation, failed: false)
            } catch is CancellationError {
                // A newer generation is untouched; a cancelled current load can retry.
                await self?.finishDoubaoOfflinePreparation(generation: generation, failed: true)
            } catch {
                DebugFileLogger.log("doubao offline preparation failed: \(String(describing: error))")
                await self?.finishDoubaoOfflinePreparation(generation: generation, failed: true)
            }
        }
    }

    /// Retire only the current preparation task; failed work may retry after a setting change.
    ///
    /// Args:
    ///   generation: Selection generation captured before the background preparation.
    ///   failed: Whether initialization failed without changing the selected provider.
    private func finishDoubaoOfflinePreparation(generation: UUID, failed: Bool) {
        guard doubaoPreparationGeneration == generation else { return }
        doubaoPreparationTask = nil
        doubaoPreparationNeedsRetry = failed
    }

    /// Applies the parent setting after the previous capture owner has released audio.
    private func syncFocusWakeupState() {
        if isFocusWakeupEnabled() {
            syncMicrophoneKeepAlive()
            if NoiseFloorCalibrator.isCalibrating {
                Task { @MainActor [weak self] in
                    guard await NoiseFloorCalibrator.waitUntilStopped(), let self,
                          self.isFocusWakeupEnabled(), !NoiseFloorCalibrator.isCalibrating else { return }
                    self.syncFocusWakeupState()
                }
                return
            }
            focusWakeupController?.start()
        } else {
            NoiseFloorCalibrator.cancel()
            focusWakeupController?.stop()
            if appState.barPhase == .focusWaiting {
                appState.cancel()
            }
            syncMicrophoneKeepAlive()
        }
    }

    /// Synchronizes independent keep-alive only after competing capture owners release audio.
    private func syncMicrophoneKeepAlive() {
        guard !isFocusWakeupEnabled() else {
            AudioKeepAliveManager.syncMicState()
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  await NoiseFloorCalibrator.waitUntilStopped(),
                  await self.focusWakeupController?.waitForAudioRelease() ?? true,
                  !self.isFocusWakeupEnabled(), !NoiseFloorCalibrator.isCalibrating else { return }
            AudioKeepAliveManager.syncMicState()
        }
    }

    /// Migrates legacy microphone preferences into the remembered profile.
    private func migrateRememberedMicrophoneProfileIfNeeded() {
        let defaults = UserDefaults.standard
        let focusWakeupEnabled = Self.isFocusWakeupEnabledSetting(defaults: defaults)
        let preferredUID = AudioInputDevicePreferenceStore.priorityEntries().first?.uid ?? ""
        let profile = RememberedMicrophoneProfileStore.migrateIfNeeded(
            selectedUID: preferredUID,
            lastUserSelectedUID: defaults.string(forKey: "tf_lastUserSelectedMicrophoneUID") ?? "",
            focusWakeupEnabled: focusWakeupEnabled,
            defaults: defaults
        )
        guard let profile else { return }
        defaults.set(profile.deviceUID, forKey: "tf_lastUserSelectedMicrophoneUID")
    }

    private var microphoneSelectionGeneration = 0

    /// Reconciles microphone preferences and applies the effective input's focus policy.
    ///
    /// Args:
    ///   restartFocusWakeup: Whether to recheck Auto Focus after updating the device cache.
    private func reconcileRememberedMicrophoneProfile(restartFocusWakeup: Bool) {
        // Manual selection invalidates delayed reconnect work before resolving the actual input.
        microphoneSelectionGeneration &+= 1
        let defaults = UserDefaults.standard
        let devices = AudioCaptureEngine.availableAudioInputDevices()
        AudioInputDeviceMonitor.shared.replaceCachedDevices(devices)
        let preferenceMode = AudioInputDevicePreferenceStore.mode()
        let resolvedUID = AudioInputDevicePreferenceStore.resolvedDevice(devices: devices)?.uid
        let profile = RememberedMicrophoneProfileStore.load(defaults: defaults)
        let effectiveFocusWakeupEnabled = Self.isFocusWakeupEnabledSetting(defaults: defaults)
        if let profile {
            defaults.set(profile.deviceUID, forKey: "tf_lastUserSelectedMicrophoneUID")
        }

        DebugFileLogger.log(
            "microphone preference reconciled mode=\(preferenceMode.rawValue) "
                + "resolved=\(resolvedUID ?? "system-default") "
                + "focusEnabled=\(effectiveFocusWakeupEnabled)"
        )
        if restartFocusWakeup {
            updateEffectiveInputDevice(notify: false)
            syncFocusWakeupState()
        }
    }

    /// Handles reconnection of a remembered priority microphone.
    ///
    /// Args:
    ///   device: Audio input device reported by AVFoundation.
    private func handleRememberedMicrophoneConnected(_ device: AVCaptureDevice) {
        guard AudioInputDevicePreferenceStore.mode() == .priority,
              AudioInputDevicePreferenceStore.priorityEntries().first?.uid == device.uniqueID else { return }
        let expectedGeneration = microphoneSelectionGeneration
        DispatchQueue.main.asyncAfter(
            deadline: .now() + MicrophoneSelectionPolicy.reconnectRefreshDelaySeconds
        ) { [weak self] in
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.microphoneSelectionGeneration == expectedGeneration else { return }
                let devices = AudioCaptureEngine.availableAudioInputDevices()
                AudioInputDeviceMonitor.shared.replaceCachedDevices(devices)
                guard AudioInputDevicePreferenceStore.mode() == .priority,
                      AudioInputDevicePreferenceStore.priorityEntries().first?.uid == device.uniqueID,
                      AudioInputDevicePreferenceStore.resolvedDevice(devices: devices)?.uid == device.uniqueID else { return }
                UserDefaults.standard.set(true, forKey: "tf_focusWakeupEnabled")
                self.updateEffectiveInputDevice(notify: false)
                self.syncFocusWakeupState()
            }
        }
    }

    /// Returns whether Auto Focus is enabled in user defaults.
    private func isFocusWakeupEnabled() -> Bool {
        Self.isFocusWakeupEnabledSetting()
    }

    /// Returns whether startup should calibrate ambient noise.
    ///
    /// Args:
    ///   defaults: User defaults store containing the Auto Focus preference.
    ///
    /// Returns:
    ///   `true` when Auto Focus is enabled.
    nonisolated static func shouldCalibrateNoiseFloorAtStartup(
        defaults: UserDefaults = .standard
    ) -> Bool {
        isFocusWakeupEnabledSetting(defaults: defaults)
    }

    /// Returns the persisted Auto Focus preference.
    ///
    /// Args:
    ///   defaults: User defaults store containing the preference.
    ///
    /// Returns:
    ///   The saved value, defaulting to enabled for existing MyType behavior.
    nonisolated private static func isFocusWakeupEnabledSetting(
        defaults: UserDefaults = .standard
    ) -> Bool {
        FocusWakeupSettings.isEnabled(userDefaults: defaults)
    }

    // MARK: - Actual input device notification

    /// Observes the opt-in and physical inputs without opening capture devices.
    private func observeHardwareCompanionChanges() {
        HardwareCompanionBridge.shared.start()
        let center = NotificationCenter.default
        hardwareCompanionObservers = [
            UserDefaults.didChangeNotification,
            .audioInputDevicesDidChange,
            .petWirelessConnectionChanged,
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconcileHardwareCompanionInput() }
            }
        }
        hardwareCompanionObservers.append(center.addObserver(
            forName: .hardwareCompanionInputUnavailable, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard HardwareCompanionInputConfiguration.isEnabled() else { return }
                self?.appState.showTransientNotification(AudioCaptureError.hardwareCompanionUnavailable.localizedDescription)
            }
        })
        reconcileHardwareCompanionInput()
    }

    /// Releases old capture ownership before rebinding a changed companion source.
    /// Independent audio/video enumeration events coalesce by the actual input UIDs.
    private func reconcileHardwareCompanionInput() {
        let enabled = HardwareCompanionInputConfiguration.isEnabled()
        let microphone = enabled ? AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid : nil
        let camera = enabled ? HardwareCompanionInputConfiguration.cameraIdentity() : nil
        let route = PetWirelessLink.isSelected ? "wifi-\(PetWirelessLink.shared.connectionGeneration)" : "usb"
        let identity = enabled ? "\(route)|\(microphone ?? "missing")|\(camera ?? "missing")" : "disabled"
        guard identity != hardwareCompanionInputIdentity else { return }
        let wasInitialized = hardwareCompanionInputIdentity != nil
        hardwareCompanionInputIdentity = identity
        guard enabled || wasInitialized else { return }
        hardwareCompanionInputGeneration &+= 1
        let generation = hardwareCompanionInputGeneration
        hardwareCompanionRebindTask?.cancel()
        hardwareCompanionInputTransitionInProgress = true
        cancelCurrentRecordingStartAttempt()
        selectionAskFollowUpStartGate.invalidate()
        NoiseFloorCalibrator.cancel()
        focusWakeupController?.stop(cancelActiveRecording: false)
        hardwareCompanionRebindTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == self.hardwareCompanionInputGeneration else { return }
            let wasPreparing = self.appState.barPhase == .preparing
            let cancelledLiveCapture = await self.session.cancelLiveCaptureForInputChange()
            let calibrationReleased = await NoiseFloorCalibrator.waitUntilStopped()
            let focusReleased = await self.focusWakeupController?.waitForAudioRelease() ?? true
            guard !Task.isCancelled, generation == self.hardwareCompanionInputGeneration else { return }
            self.hardwareCompanionInputTransitionInProgress = false
            if (cancelledLiveCapture || wasPreparing)
                && (self.appState.barPhase == .preparing || self.appState.barPhase == .recording) {
                self.recordSelectionAskRecordingDidEnd(.cancel)
                self.appState.cancel()
                self.hotkeyManager.resetActiveState()
            }
            guard calibrationReleased && focusReleased else {
                self.appState.showTransientNotification(L(
                    "输入设备正在释放，请稍后重新连接伴侣。",
                    "The input device is still releasing. Reconnect the companion shortly."
                ))
                return
            }
            self.focusWakeupController?.hardwareCompanionInputDidChange()
            self.syncFocusWakeupState()
            self.syncMicrophoneKeepAlive()
        }
    }

    /// The configured microphone policy and the actual device can differ: a
    /// priority device may be unavailable, while Follow System delegates to
    /// CoreAudio's default input. Notify only when that effective device moves.
    private func observeEffectiveInputDeviceChanges() {
        updateEffectiveInputDevice(notify: false)
        inputDeviceChangeObservers = [
            .audioInputDevicesDidChange,
            .audioInputDevicePreferenceDidChange,
        ].map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == .audioInputDevicePreferenceDidChange {
                        // Menu-bar selection also publishes this event, without a profile notification.
                        self?.microphoneSelectionGeneration &+= 1
                    }
                    self?.syncMicrophoneKeepAlive()
                    self?.updateEffectiveInputDevice(notify: true)
                }
            }
        }
    }

    /// Applies focus policy only when the effective microphone changes after startup.
    ///
    /// Args:
    ///   notify: Whether to show the localized input-device change notification.
    private func updateEffectiveInputDevice(notify: Bool) {
        let current = AudioInputDevicePreferenceStore.activeCachedInputDevice()
        guard hasEstablishedInputDeviceBaseline else {
            effectiveInputDevice = current
            hasEstablishedInputDeviceBaseline = true
            return
        }
        guard current?.uid != effectiveInputDevice?.uid else { return }

        let previous = effectiveInputDevice
        effectiveInputDevice = current
        DebugFileLogger.log(
            "audio input changed effective=\(previous?.uid ?? "none") → \(current?.uid ?? "none")"
        )
        if current?.category == .builtIn, isFocusWakeupEnabled() {
            UserDefaults.standard.set(false, forKey: FocusWakeupSettings.enabledKey)
            DebugFileLogger.log("Auto Focus disabled after switching to the built-in microphone")
            syncFocusWakeupState()
        } else {
            focusWakeupController?.inputDeviceDidChange()
        }
        guard notify else { return }

        let message: String
        if let current {
            message = L(
                "输入设备已切换至 \(current.name)",
                "Input device switched to \(current.name)"
            )
        } else {
            message = L("未找到可用输入设备", "No input device available")
        }
        appState.showTransientNotification(message)
    }

    // MARK: - Menu bar control center

    /// Runtime settings which affect the next recording are deliberately
    /// locked while a recording is being prepared or captured. The controls
    /// are available again during processing because that session has already
    /// frozen its own context.
    var menuBarRuntimeSettingsAreEditable: Bool {
        switch appState.barPhase {
        case .preparing, .recording:
            return false
        case .hidden, .focusWaiting, .processing, .recovering, .done, .error:
            return true
        }
    }

    func requestMenuBarRecordingStart(modeID: UUID) {
        guard let mode = appState.availableModes.first(where: { $0.id == modeID }) else {
            return
        }
        requestRecordingStart(mode: mode, source: .menuBar)
    }

    func requestMenuBarRecordingControl(_ action: RecordingControlAction) {
        recordingControlCoordinator.perform(action)
    }

    func requestMenuBarReviseStart() {
        requestReviseRecordingStart(source: .reviseMenuBar)
    }

    func selectASRProviderFromMenu(_ provider: ASRProvider) {
        guard menuBarRuntimeSettingsAreEditable,
              ASRProviderRegistry.capabilities(for: provider).isAvailable
        else { return }

        guard ModelSettingsHelpers.credentialSummary(for: provider).canSelect else { return }

        let previousProvider = KeychainService.selectedASRProvider
        guard provider != previousProvider else { return }

        KeychainService.selectedASRProvider = provider

        if previousProvider == .sherpa, provider != .sherpa {
            Task {
                await SenseVoiceServerManager.shared.stopQwen3()
                #if HAS_SHERPA_ONNX
                SenseVoiceASRClient.releaseCachedModels()
                #endif
            }
        }

        if provider == .sherpa {
            let defaults = UserDefaults.standard
            let senseVoiceEnabled = defaults.object(forKey: "tf_sensevoiceEnabled") as? Bool ?? true
            let qwen3FinalEnabled = defaults.object(forKey: "tf_qwen3FinalEnabled") as? Bool ?? true
            if !senseVoiceEnabled && !qwen3FinalEnabled {
                defaults.set(true, forKey: "tf_qwen3FinalEnabled")
            }
            Task {
                do {
                    try await SenseVoiceServerManager.shared.start()
                } catch {
                    await MainActor.run {
                        self.appState.showError(
                            L("本地识别服务启动失败", "Failed to start local recognition service")
                        )
                    }
                }
            }
        }
    }

    func selectLLMProviderFromMenu(_ provider: LLMProvider) {
        guard menuBarRuntimeSettingsAreEditable,
              ModelSettingsHelpers.credentialSummary(for: provider).canSelect
        else { return }
        guard provider != KeychainService.selectedLLMProvider else { return }
        KeychainService.selectedLLMProvider = provider
    }

    func setTranslationTargetFromMenu(_ language: TranslationLanguage) {
        guard menuBarRuntimeSettingsAreEditable,
              let index = appState.availableModes.firstIndex(
                where: { $0.id == ProcessingMode.translationModeId }
              )
        else { return }

        var modes = appState.availableModes
        modes[index].translationTargetLanguageCode = language.rawValue
        persistModesFromMenu(modes)
    }

    func setCurrentModePunctuationFromMenu(_ punctuationMode: ModePunctuationMode) {
        guard menuBarRuntimeSettingsAreEditable,
              let index = appState.availableModes.firstIndex(
                where: { $0.id == appState.currentMode.id }
              )
        else { return }

        var modes = appState.availableModes
        modes[index].punctuationMode = punctuationMode
        persistModesFromMenu(modes)
    }

    private func persistModesFromMenu(_ modes: [ProcessingMode]) {
        do {
            try ModeStorage().save(modes)
            appState.availableModes = modes
            if let selected = modes.first(where: { $0.id == appState.currentMode.id }) {
                appState.currentMode = selected
            }
            NotificationCenter.default.post(name: .modesDidChange, object: nil)
            refreshModeAvailability()
        } catch {
            NSLog("[Type4Me] Failed to save menu bar mode setting: %@", String(describing: error))
            appState.showError(L("保存模式设置失败", "Failed to save mode settings"))
        }
    }

    /// Handles the small subset of superseded events that still own independent UI.
    ///
    /// A queued recording start already owns the floating bar, Focus pause, and hotkey
    /// state. Events from the previous session therefore cannot mutate those resources,
    /// but an existing Selection Ask panel may still finish its own answer stream.
    ///
    /// Args:
    ///   event: Recognition event emitted before the event-stream drain marker.
    private func handleSupersededRecognitionEvent(_ event: RecognitionEvent) {
        switch event {
        case .selectionAskStarted(
            let requestID,
            let question,
            let selectedText,
            let contextWasTruncated
        ):
            ensureSelectionAskController().begin(
                requestID: requestID,
                question: question,
                selectedText: selectedText,
                contextWasTruncated: contextWasTruncated
            )
        case .selectionAskAnswerDelta(let requestID, let delta):
            selectionAskController?.appendAnswerDelta(requestID: requestID, delta: delta)
        case .selectionAskAnswerCompleted(let requestID):
            if selectionAskController?.completeAnswer(requestID: requestID) == true {
                recordSelectionAskRecordingDidEnd(.finish)
                hotkeyManager.isProcessing = false
            }
        case .selectionAskAnswerFailed(let requestID, let message):
            if selectionAskController?.showError(requestID: requestID, message: message) == true {
                recordSelectionAskRecordingDidEnd(.finish)
                hotkeyManager.isProcessing = false
            }
        case .finalized(let text, let injection, _, _, let wasCancelled):
            if !wasCancelled, injection.requiresAttention, !text.isEmpty {
                appState.notePreviousDictationNeedsAttention()
            }
            if injection == .inserted,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cmuxDefaultReplyController.markFocusedSurfaceUserInput()
            }
        default:
            break
        }
    }

    /// Waits until every event emitted by the previous idle session has been handled.
    ///
    /// Args:
    ///   token: Recording-start token that owns the queued request.
    ///
    /// Returns:
    ///   `true` when the drain marker matched the active queued start.
    private func drainRecognitionEvents(for token: Int) async -> Bool {
        guard recordingStartGate.allowsStart(token: token),
              let recognitionEventContinuation else {
            recordingEventSupersessionGate.cancel(token: token)
            return false
        }

        return await withCheckedContinuation { continuation in
            let result = recognitionEventContinuation.yield(
                .drain(token: token, continuation: continuation)
            )
            switch result {
            case .enqueued:
                break
            case .dropped, .terminated:
                recordingEventSupersessionGate.cancel(token: token)
                continuation.resume(returning: false)
            @unknown default:
                recordingEventSupersessionGate.cancel(token: token)
                continuation.resume(returning: false)
            }
        }
    }

    /// Keeps supersession active until buffered events reach a cancellation marker.
    ///
    /// Args:
    ///   token: Cancelled start token whose prior-session events must be drained.
    private func drainRecognitionEventsAfterCancellation(for token: Int) async {
        guard let recognitionEventContinuation else {
            recordingEventSupersessionGate.cancel(token: token)
            return
        }
        _ = await withCheckedContinuation { continuation in
            let result = recognitionEventContinuation.yield(
                .drain(token: token, continuation: continuation)
            )
            switch result {
            case .enqueued:
                break
            case .dropped, .terminated:
                recordingEventSupersessionGate.cancel(token: token)
                continuation.resume(returning: false)
            @unknown default:
                recordingEventSupersessionGate.cancel(token: token)
                continuation.resume(returning: false)
            }
        }
    }

    /// Creates the single cancellable lease used while a recording is queued.
    ///
    /// Returns:
    ///   Token that must still match before the session may start.
    private func beginRecordingStartAttempt() -> Int {
        pendingRecordingStartTask?.cancel()
        let token = recordingStartGate.begin()
        recordingEventSupersessionGate.begin(token: token)
        return token
    }

    /// Invalidates the currently queued recording and its event suppression.
    private func cancelCurrentRecordingStartAttempt() {
        let token = recordingStartGate.generation
        recordingStartGate.invalidate()
        pendingRecordingStartTask?.cancel()
        pendingRecordingStartTask = nil
        Task { @MainActor [weak self] in
            await self?.drainRecognitionEventsAfterCancellation(for: token)
        }
    }

    /// Cleans up one failed start without disturbing a newer queued request.
    ///
    /// Args:
    ///   token: Start token owned by the failing asynchronous task.
    ///
    /// Returns:
    ///   `true` when the failing task still owned the current queued start.
    @discardableResult
    private func cancelRecordingStartAttempt(token: Int) -> Bool {
        guard recordingStartGate.allowsStart(token: token) else { return false }
        recordingStartGate.invalidate()
        pendingRecordingStartTask?.cancel()
        pendingRecordingStartTask = nil
        Task { @MainActor [weak self] in
            await self?.drainRecognitionEventsAfterCancellation(for: token)
        }
        return true
    }

    /// Releases the task handle after the owned start has entered the session.
    ///
    /// Args:
    ///   token: Start token owned by the finishing asynchronous task.
    private func finishRecordingStartAttempt(token: Int) {
        guard recordingStartGate.allowsStart(token: token) else { return }
        pendingRecordingStartTask = nil
    }

    /// Prevents manual capture from racing the background Focus microphone teardown.
    ///
    /// Args:
    ///   startToken: Owner of the cancellable recording-start request.
    ///   followUpGeneration: Selection Ask owner, when starting a follow-up.
    ///
    /// Returns:
    ///   True after actual device release; false after cancellation or bounded failure.
    private func awaitMonitorReleaseBeforeRecording(
        startToken: Int,
        followUpGeneration: Int? = nil
    ) async -> Bool {
        let released = await focusWakeupController?.waitForAudioRelease() ?? true
        guard !Task.isCancelled, recordingStartGate.allowsStart(token: startToken) else { return false }
        if let followUpGeneration,
           selectionAskFollowUpStartGate.generation != followUpGeneration { return false }
        if released { return true }

        DebugFileLogger.log("manual recording blocked: Focus microphone teardown timed out; no competing capture started")
        if let followUpGeneration {
            cancelSelectionAskFollowUpStart(startToken: startToken, followUpGeneration: followUpGeneration)
        } else if cancelRecordingStartAttempt(token: startToken) {
            appState.cancel()
            focusWakeupController?.sessionDidFinish()
            hotkeyManager.resetActiveState()
        }
        appState.showError(AudioCaptureError.converterCreationFailed.localizedDescription)
        return false
    }

    /// Cancels a queued or recording Focus session when its monitor stops.
    private func cancelFocusWakeupRecording() {
        guard appState.barPhase == .preparing || appState.barPhase == .recording else {
            return
        }
        cancelCurrentRecordingStartAttempt()
        selectionAskFollowUpStartGate.invalidate()
        appState.cancel()
        hotkeyManager.resetActiveState()
        Task { [weak self] in
            await self?.session.cancelRecording()
        }
    }

    /// Commits an automatic utterance after waiting for the shared recording pipeline.
    ///
    /// Args:
    ///   source: Origin of the pending recording request.
    ///   startToken: Token owning the pending request and its presentation.
    ///
    /// Returns:
    ///   True for manual requests or a newly admitted automatic recording.
    private func admitPendingFocusWakeupStart(
        source: RecordingStartSource,
        startToken: Int
    ) -> Bool {
        guard source == .focusWakeup else { return true }
        guard focusWakeupController?.commitPendingAutomaticStart() == true else {
            DebugFileLogger.log("focus wakeup: queued start discarded after focus or attention changed")
            if cancelRecordingStartAttempt(token: startToken) {
                appState.cancel()
                focusWakeupController?.sessionDidFinish()
                hotkeyManager.resetActiveState()
            }
            return false
        }
        return true
    }

    /// Starts a standard recording through the shared session pipeline.
    ///
    /// Args:
    ///   mode: Requested processing mode before provider-specific resolution.
    ///   source: UI or command source that initiated the recording.
    ///   autoStopOnSilenceOverride: Optional end-RMS-gate override.
    ///   initialAudioChunks: Audio captured before the shared session starts.
    ///   autoStopThresholdOverride: Trigger threshold forwarded to the end gate.
    ///   quietWakeup: Frozen quiet-room end policy supplied by the triggering monitor.
    ///   externalAudioInput: Whether another capture stream supplies audio frames.
    ///
    /// Returns:
    ///   `true` when the request entered the cancellable start pipeline.
    @discardableResult
    private func requestRecordingStart(
        mode: ProcessingMode,
        source: RecordingStartSource,
        autoStopOnSilenceOverride: Bool? = nil,
        initialAudioChunks: [Data] = [],
        autoStopThresholdOverride: Float? = nil,
        quietWakeup: Bool = false,
        externalAudioInput: Bool = false
    ) -> Bool {
        guard !isEditingManualInput, !hardwareCompanionInputTransitionInProgress else { return false }
        switch appState.barPhase {
        case .hidden, .focusWaiting, .done, .error:
            break
        case .processing where appState.activityKind == .standard
            && RecognitionSession.supportsBufferedRecording(appState.currentMode)
            && RecognitionSession.supportsBufferedRecording(mode):
            break
        case .preparing, .recording, .processing, .recovering:
            DebugFileLogger.log("\(source.rawValue) record start blocked phase=\(appState.barPhase)")
            return false
        }

        let selectedProvider = KeychainService.selectedASRProvider
        let resolvedMode = ASRProviderRegistry.resolvedMode(for: mode, provider: selectedProvider)
        let effectiveMode = appState.availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode
        let isAutomation = (source == .urlScheme)
        if effectiveMode.executionKind == .selectionAsk {
            askAnythingCoordinator.prepareForExternalNewQuestion()
        }
        if source == .menuBar || source == .urlScheme || source == .focusWakeup {
            hotkeyManager.setExternalRecordingOwner(modeId: effectiveMode.id)
        }

        let startToken = beginRecordingStartAttempt()
        let recordingRequestedAt = ContinuousClock.now
        let requestedAutoStop = RMSGatePolicy.usesEndGateForPipelineStart(
            source: source,
            focusWakeupEnabled: Self.isFocusWakeupEnabledSetting(),
            autoStopOnSilenceOverride: autoStopOnSilenceOverride
        )
        let acousticMode = source == .focusWakeup
            ? (quietWakeup ? FocusAcousticMode.quiet : .noisy)
            : FocusWakeupSettings.effectiveAcousticMode()
        let stopPolicy = RecordingStopPolicy.freeze(
            autoStopEnabled: requestedAutoStop,
            acousticMode: acousticMode,
            calibratedQuietThreshold: requestedAutoStop
                ? (source == .focusWakeup
                    ? autoStopThresholdOverride : focusWakeupController?.calibratedQuietThresholdForRecording())
                : nil,
            isAutomaticTrigger: source == .focusWakeup
        )
        let autoStopOnSilence = stopPolicy.enabled
        let focusWindowEndpoint = autoStopOnSilence && source == .focusWakeup
            && focusWakeupController?.usesWindowEndpoint == true
        NSLog("[Type4Me] >>> %@: Record START (mode: %@)", source.rawValue, effectiveMode.name)
        DebugFileLogger.log(
            "\(source.rawValue) record start mode=\(effectiveMode.name) "
                + "autoStopOnSilence=\(autoStopOnSilence) acousticMode=\(acousticMode.rawValue) "
                + "uncalibratedQuietEndFallback=\(stopPolicy.usesUncalibratedQuietFallback)"
        )
        if source != .focusWakeup {
            focusWakeupController?.pauseForManualRecording()
        }
        if source == .focusWakeup {
            appState.beginAutomaticRecordingMode(effectiveMode)
        } else {
            appState.selectModeForRecording(effectiveMode)
        }
        appState.isLookToSpeakStartPending = source == .focusWakeup && LookToSpeakSettings.isEnabled()
        appState.startRecording()

        pendingRecordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !externalAudioInput {
                guard await self.awaitMonitorReleaseBeforeRecording(startToken: startToken) else { return }
            }
            let onClaimed: (@Sendable (Int) -> Void)?
            if source == .focusWakeup {
                let focusController = self.focusWakeupController
                onClaimed = { [weak self, weak focusController] generation in
                    Task { @MainActor [weak self, weak focusController] in
                        guard self?.recordingStartGate.allowsStart(token: startToken) == true else { return }
                        self?.appState.isLookToSpeakStartPending = false
                        focusController?.sessionDidClaimExternalAudioInput(sessionGeneration: generation)
                    }
                }
            } else {
                onClaimed = nil
            }
            if RecognitionSession.supportsBufferedRecording(effectiveMode),
               await self.session.shouldBufferNextRecording() {
                // Keep old UI events suppressed until the new capture has actually claimed
                // its presentation. Draining earlier leaves a gap for an old finalized event.
                guard !Task.isCancelled,
                      self.recordingStartGate.allowsStart(token: startToken) else { return }
                guard self.admitPendingFocusWakeupStart(
                    source: source, startToken: startToken
                ) else { return }
                let eventContinuation = self.recognitionEventContinuation
                let started = await self.session.startBufferedRecording(
                    mode: effectiveMode, initialAudioChunks: initialAudioChunks,
                    externalAudioInput: externalAudioInput, focusWindowEndpoint: focusWindowEndpoint, stopPolicy: stopPolicy,
                    autoStopThresholdOverride: autoStopThresholdOverride,
                    onClaimed: { id in
                        eventContinuation?.yield(.captureClaimed(
                            token: startToken, presentationID: id, externalAudio: externalAudioInput
                        ))
                    }
                )
                guard self.recordingStartGate.allowsStart(token: startToken) else { return }
                self.finishRecordingStartAttempt(token: startToken)
                if !started {
                    self.recordingEventSupersessionGate.cancel(token: startToken)
                    self.appState.showError(L("暂时无法继续录音，请稍候再试", "Cannot start another recording yet. Try again shortly."))
                    self.focusWakeupController?.sessionDidFinish()
                    self.hotkeyManager.isProcessing = false
                    self.hotkeyManager.resetActiveState()
                }
                return
            }
            let ready = await self.session.awaitIdle()
            guard !Task.isCancelled else {
                _ = self.cancelRecordingStartAttempt(token: startToken)
                return
            }
            guard ready else {
                NSLog("[Type4Me] >>> %@: previous session did not reach idle in time", source.rawValue)
                DebugFileLogger.log("\(source.rawValue) start: awaitIdle timed out")
                if self.cancelRecordingStartAttempt(token: startToken) {
                    self.appState.cancel()
                    self.focusWakeupController?.sessionDidFinish()
                    self.hotkeyManager.resetActiveState()
                }
                return
            }
            guard self.recordingStartGate.allowsStart(token: startToken) else {
                NSLog("[Type4Me] >>> %@: start aborted by start gate token invalidation", source.rawValue)
                DebugFileLogger.log("\(source.rawValue) start aborted by start gate token invalidation")
                return
            }
            guard await self.drainRecognitionEvents(for: startToken),
                  !Task.isCancelled,
                  self.recordingStartGate.allowsStart(token: startToken) else {
                DebugFileLogger.log("\(source.rawValue) start aborted before event-stream drain")
                if self.cancelRecordingStartAttempt(token: startToken) {
                    self.appState.cancel()
                    self.focusWakeupController?.sessionDidFinish()
                    self.hotkeyManager.resetActiveState()
                }
                return
            }
            guard self.admitPendingFocusWakeupStart(
                source: source, startToken: startToken
            ) else { return }
            await self.session.startRecording(
                mode: effectiveMode,
                requestedAt: recordingRequestedAt,
                isAutomation: isAutomation,
                autoStopOnSilence: autoStopOnSilence,
                allowsFalseStartCancellation: stopPolicy.allowsFalseStartCancellation,
                initialAudioChunks: initialAudioChunks,
                autoStopThresholdOverride: stopPolicy.quietThreshold ?? autoStopThresholdOverride,
                quietWakeup: stopPolicy.quietThreshold != nil,
                externalAudioInput: externalAudioInput,
                focusWindowEndpoint: focusWindowEndpoint,
                onClaimed: onClaimed
            )
            self.finishRecordingStartAttempt(token: startToken)
        }
        return true
    }

    /// Starts a Voice Revise recording when no other session owns the pipeline.
    ///
    /// Args:
    ///   source: UI or hotkey source that requested Voice Revise.
    private func requestReviseRecordingStart(source: RecordingStartSource) {
        switch appState.barPhase {
        case .hidden, .focusWaiting, .done, .error:
            break
        case .preparing, .recording, .processing, .recovering:
            DebugFileLogger.log("\(source.rawValue) revise start blocked phase=\(appState.barPhase)")
            return
        }

        let startToken = beginRecordingStartAttempt()
        DebugFileLogger.log("\(source.rawValue) revise start")
        focusWakeupController?.pauseForManualRecording()
        if source == .reviseMenuBar {
            hotkeyManager.setExternalRecordingOwner(owner: .globalAction(.revise))
        }
        appState.startReviseRecording()

        pendingRecordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.awaitMonitorReleaseBeforeRecording(startToken: startToken) else { return }
            let prepResult = await ReviseCoordinator.shared.prepareForRecording()
            guard !Task.isCancelled,
                  self.recordingStartGate.allowsStart(token: startToken) else {
                if case .success(let prepared) = prepResult {
                    await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                }
                return
            }

            switch prepResult {
            case .success(let prepared):
                let ready = await self.session.awaitIdle()
                guard !Task.isCancelled, ready else {
                    await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                    if self.cancelRecordingStartAttempt(token: startToken) {
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.resetActiveState()
                        self.appState.showError(L("上一轮录音尚未结束", "Previous recording is still finishing"))
                    }
                    return
                }
                guard await self.drainRecognitionEvents(for: startToken),
                      !Task.isCancelled,
                      self.recordingStartGate.allowsStart(token: startToken) else {
                    await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                    if self.cancelRecordingStartAttempt(token: startToken) {
                        self.appState.cancel()
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.resetActiveState()
                    }
                    return
                }
                await self.session.startReviseRecording(prepared)
                self.finishRecordingStartAttempt(token: startToken)
            case .failure(let failure):
                if self.cancelRecordingStartAttempt(token: startToken) {
                    SoundFeedback.playError()
                    self.appState.showReviseError(failure)
                    self.focusWakeupController?.sessionDidFinish()
                    self.hotkeyManager.resetActiveState()
                }
            }
        }
    }

    private func updateSelectionAskShortcutHint() {
        let hint = appState.availableModes
            .first(where: { $0.id == ProcessingMode.selectionAskId })?
            .hotkeyBindings
            .map { HotkeyRecorderView.keyDisplayName(keyCode: $0.keyCode, modifiers: $0.modifiers) }
            .joined(separator: " / ") ?? ""
        askAnythingCoordinator.updateFollowUpShortcutHint(hint)
    }

    @discardableResult
    private func ensureSelectionAskController() -> SelectionAskController {
        if let selectionAskController { return selectionAskController }
        let controller = SelectionAskController(
            coordinator: askAnythingCoordinator,
            onStartFollowUp: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onStartNewQuestion: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onFinishFollowUp: { [weak self] in
                self?.finishSelectionAskFollowUp()
            },
            onCancelFollowUp: { [weak self] in
                self?.cancelSelectionAskFollowUp()
            },
            onOpenInType4Me: { [weak self] sessionID in
                self?.presentAskAnything(sessionID: sessionID)
            },
            onBecameReleasable: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.releaseSelectionAskControllerIfPossible()
                }
            }
        )
        selectionAskController = controller
        return controller
    }

    private func releaseSelectionAskControllerIfPossible() {
        guard selectionAskController?.isReleasable == true else { return }
        selectionAskController?.releasePanelResources()
        selectionAskController = nil
        Task { await askAnythingStore.shrinkMemory() }
    }

    /// Routes a user recording action through the always-live Ask coordinator.
    ///
    /// Args:
    ///   action: Finish or cancel action requested by the user.
    ///
    /// Returns:
    ///   `true` when an active Selection Ask follow-up owned the action.
    @discardableResult
    private func performSelectionAskRecordingAction(
        _ action: RecordingControlAction
    ) -> Bool {
        guard askAnythingCoordinator.isRecordingFollowUp else { return false }
        let handled: Bool
        switch action {
        case .finish:
            handled = askAnythingCoordinator.finishActiveFollowUp()
        case .cancel:
            handled = askAnythingCoordinator.cancelActiveFollowUp()
        }
        if handled {
            selectionAskController?.recordingDidEnd(action)
        }
        return handled
    }

    /// Clears Selection Ask recording ownership even when its panel was released.
    ///
    /// Args:
    ///   action: Terminal action reported by the recognition session.
    private func recordSelectionAskRecordingDidEnd(
        _ action: RecordingControlAction
    ) {
        askAnythingCoordinator.recordingDidEnd(action)
        selectionAskController?.recordingDidEnd(action)
    }

    /// Decides whether typed input may take over the pipeline from a bar phase.
    ///
    /// Focus wakeup parks the bar in `.focusWaiting` whenever a text field has
    /// focus, which is exactly when typed input is wanted, so it counts as idle
    /// here just as it does for every recording start.
    ///
    /// Args:
    ///   phase: Current floating bar phase.
    ///
    /// Returns:
    ///   `true` when no session currently owns the pipeline.
    nonisolated static func canBeginManualInput(from phase: FloatingBarPhase) -> Bool {
        switch phase {
        case .hidden, .focusWaiting, .done, .error:
            return true
        case .preparing, .recording, .processing, .recovering:
            return false
        }
    }

    private func toggleManualInput() {
        if isEditingManualInput {
            cancelManualInput()
            return
        }
        let modes = appState.availableModes.filter(\.supportsManualInput)
        guard !modes.isEmpty, Self.canBeginManualInput(from: appState.barPhase) else {
            hotkeyManager.resetActiveState()
            return
        }
        isEditingManualInput = true
        // Typed input owns the pipeline like a manual recording, so Focus must not
        // arm its RMS gate against the editor's own text field.
        focusWakeupController?.pauseForManualRecording()
        manualInputGeneration &+= 1
        let generation = manualInputGeneration
        registerHotkeys(for: KeychainService.selectedASRProvider)
        floatingBarController?.setManualInputEditing(true)
        appState.startRecording(showsPanel: false)
        manualInputStartTask = Task { [weak self] in
            guard let self else { return }
            let idle = await self.session.awaitIdle()
            guard !Task.isCancelled, self.manualInputGeneration == generation else { return }
            guard idle else {
                self.cancelManualInput()
                return
            }
            let ready = await self.session.startManualInput(modes: modes)
            guard !Task.isCancelled, self.manualInputGeneration == generation else { return }
            guard ready else {
                self.cancelManualInput()
                return
            }
            self.appState.markRecordingReady()
            let controller = ManualInputController(modes: modes,
                onSubmit: { [weak self] mode in self?.submitManualInput(mode: mode) },
                onCancel: { [weak self] in self?.cancelManualInput() })
            self.manualInputController = controller
            controller.show()
            self.manualInputStartTask = nil
        }
    }

    private func submitManualInput(mode: ProcessingMode) {
        guard isEditingManualInput, mode.supportsManualInput,
              let text = manualInputController?.submittedText() else { return }
        manualInputController?.close()
        manualInputController = nil
        isEditingManualInput = false
        appState.selectModeForRecording(mode)
        registerHotkeys(for: KeychainService.selectedASRProvider)
        appState.appendSegment(text, isConfirmed: true)
        floatingBarController?.setManualInputEditing(false)
        appState.stopRecording()
        hotkeyManager.resetActiveState()
        hotkeyManager.isProcessing = true
        Task { await session.submitManualInput(text, mode: mode) }
    }

    private func cancelManualInput() {
        guard isEditingManualInput else { return }
        manualInputGeneration &+= 1
        let generation = manualInputGeneration
        let startTask = manualInputStartTask
        startTask?.cancel()
        manualInputStartTask = nil
        manualInputController?.close()
        manualInputController = nil
        // Keep the session reserved until startup and cancellation have both drained.
        Task {
            await startTask?.value
            await session.cancelRecording()
            guard manualInputGeneration == generation else { return }
            isEditingManualInput = false
            registerHotkeys(for: KeychainService.selectedASRProvider)
            appState.cancel()
            focusWakeupController?.sessionDidFinish()
            floatingBarController?.setManualInputEditing(false)
            hotkeyManager.resetActiveState()
        }
    }

    private func registerHotkeys(for provider: ASRProvider) {
        hotkeyManager.canStartDuringProcessing = { [weak self] owner in
            guard let self, case .mode(let id) = owner else { return false }
            return MainActor.assumeIsolated {
                self.appState.activityKind == .standard
                    && RecognitionSession.supportsBufferedRecording(self.appState.currentMode)
                    && self.appState.availableModes.contains {
                        $0.id == id && RecognitionSession.supportsBufferedRecording($0)
                    }
            }
        }
        let availableModes = appState.availableModes
        let modes = isEditingManualInput
            ? (manualInputController?.draft.modes ?? availableModes.filter(\.supportsManualInput))
            : ASRProviderRegistry.supportedModes(from: availableModes, for: provider)
        var bindings: [ModeBinding] = modes.flatMap { mode -> [ModeBinding] in
            let capturedMode = mode
            let onStart: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                if MainActor.assumeIsolated({ self.isEditingManualInput }) {
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    return
                }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({ self.selectionAskController?.isVisible == true }) {
                    let wasRecording = MainActor.assumeIsolated {
                        self.selectionAskController?.isRecordingFollowUp == true
                    }
                    let handled = MainActor.assumeIsolated {
                        self.selectionAskController?.performPrimaryFollowUpAction() == true
                    }
                    if !handled || wasRecording {
                        MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    }
                    return
                }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({
                       NSApp.isActive && self.navigationModel.selectedTab == .askAnything
                   }) {
                    let handled = MainActor.assumeIsolated {
                        if self.askAnythingCoordinator.hasActiveConversation {
                            return self.askAnythingCoordinator.performPrimaryFollowUpAction()
                        }
                        return self.askAnythingCoordinator.startNewQuestionRecording()
                    }
                    if !handled {
                        MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    }
                    return
                }

                let phase = MainActor.assumeIsolated { self.appState.barPhase }

                // Safety: if already recording, the toggle state is out of sync.
                // Redirect to stop so we don't discard accumulated text.
                if phase == .recording || phase == .preparing {
                    NSLog("[Type4Me] >>> HOTKEY: toggle desync – onStart while recording, redirecting to STOP (phase=%@)", String(describing: phase))
                    DebugFileLogger.log("hotkey toggle desync: onStart while recording, redirecting to stop phase=\(phase)")

                    MainActor.assumeIsolated {
                        if phase == .preparing {
                            self.cancelCurrentRecordingStartAttempt()
                            self.selectionAskFollowUpStartGate.invalidate()
                            self.focusWakeupController?.sessionDidFinish()
                        }
                        self.hotkeyManager.resetActiveState()
                        self.appState.stopRecording()
                    }
                    if phase == .preparing {
                        Task { await self.session.cancelRecording() }
                    } else {
                        Task {
                            await self.session.stopRecording()
                        }
                    }
                    return
                }

                if phase == .recovering {
                    NSLog("[Type4Me] >>> HOTKEY: recovery press")
                    DebugFileLogger.log("hotkey recovery press")
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    let selectedProvider = KeychainService.selectedASRProvider
                    let resolvedMode = ASRProviderRegistry.resolvedMode(for: capturedMode, provider: selectedProvider)
                    let effectiveMode = availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let action = await self.session.handleRecoveryHotkeyPress()
                        guard action == .interrupted else { return }
                        self.appState.cancel()
                        self.focusWakeupController?.sessionDidFinish()
                        self.hotkeyManager.setExternalRecordingOwner(modeId: effectiveMode.id)
                        self.requestRecordingStart(mode: effectiveMode, source: .hotkey)
                    }
                    return
                }

                // Actions stay exclusive; ordinary text modes may record into the bounded buffer.
                if phase == .processing && !RecognitionSession.supportsBufferedRecording(capturedMode) {
                    NSLog("[Type4Me] >>> HOTKEY: onStart blocked – still processing")
                    DebugFileLogger.log("hotkey onStart blocked: still processing")
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    return
                }

                MainActor.assumeIsolated {
                    if !self.requestRecordingStart(mode: capturedMode, source: .hotkey) {
                        self.hotkeyManager.resetActiveState()
                    }
                }
            }
            let onStop: @Sendable () -> Void = { [weak self] in
                guard let self else { return }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({ self.askAnythingCoordinator.isRecordingFollowUp }) {
                    _ = MainActor.assumeIsolated {
                        self.performSelectionAskRecordingAction(.finish)
                    }
                    return
                }

                let phase = MainActor.assumeIsolated { self.appState.barPhase }
                NSLog("[Type4Me] >>> HOTKEY: Record STOP (phase=%@)", String(describing: phase))
                DebugFileLogger.log("hotkey record stop phase=\(phase)")
                if phase == .recovering {
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    Task { _ = await self.session.handleRecoveryHotkeyPress() }
                    return
                }

                MainActor.assumeIsolated {
                    if phase == .preparing {
                        self.cancelCurrentRecordingStartAttempt()
                        self.selectionAskFollowUpStartGate.invalidate()
                        self.focusWakeupController?.sessionDidFinish()
                    }
                    self.appState.stopRecording()
                }
                if phase == .preparing {
                    Task { await self.session.cancelRecording() }
                } else {
                    Task {
                        await self.session.stopRecording()
                    }
                }
            }
            let onAbort: @Sendable () -> Void = { [weak self] in
                guard let self else { return }

                if capturedMode.executionKind == .selectionAsk {
                    let isAskVisible = MainActor.assumeIsolated { self.selectionAskController?.isVisible == true }
                    let isFollowUp = MainActor.assumeIsolated { self.selectionAskController?.isRecordingFollowUp == true }
                    if isAskVisible && isFollowUp {
                        _ = MainActor.assumeIsolated {
                            self.performSelectionAskRecordingAction(.cancel)
                        }
                        return
                    }

                    let isCoordinatorFollowUp = MainActor.assumeIsolated { self.askAnythingCoordinator.isRecordingFollowUp }
                    if isCoordinatorFollowUp {
                        _ = MainActor.assumeIsolated {
                            self.performSelectionAskRecordingAction(.cancel)
                        }
                        return
                    }
                }

                NSLog("[Type4Me] >>> HOTKEY: Record ABORT (full discard)")
                DebugFileLogger.log("hotkey record abort: full discard")

                MainActor.assumeIsolated {
                    self.cancelCurrentRecordingStartAttempt()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.cancel()
                    self.focusWakeupController?.sessionDidFinish()
                }
                SoundFeedback.cancelActiveFeedback()
                Task {
                    await self.session.cancelRecording()
                }
            }

            // Fan out: one ModeBinding per hotkey binding, all sharing this mode's callbacks.
            return mode.hotkeyBindings.map { hk in
                ModeBinding(
                    bindingId: hk.id,
                    modeId: mode.id,
                    keyCode: CGKeyCode(hk.keyCode),
                    modifiers: CGEventFlags(rawValue: hk.modifiers ?? 0),
                    style: hk.style,
                    onStart: onStart,
                    onStop: onStop,
                    onAbort: onAbort
                )
            }
        }

        let reviseSettings = ReviseSettingsStore.shared.load()
        if !isEditingManualInput, reviseSettings.enabled && ReviseSettingsStore.isRuntimeEnabled,
           let hk = reviseSettings.hotkey {
            let reviseOnStart: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.requestReviseRecordingStart(source: .reviseHotkey)
                }
            }
            let reviseOnStop: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let phase = MainActor.assumeIsolated { self.appState.barPhase }
                if phase == .preparing {
                    MainActor.assumeIsolated {
                        self.cancelReviseActivity()
                    }
                    return
                }
                MainActor.assumeIsolated {
                    self.appState.stopRecording()
                }
                Task { await self.session.stopRecording() }
            }
            let reviseOnAbort: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                NSLog("[Type4Me] >>> HOTKEY: Revise ABORT (full discard)")
                DebugFileLogger.log("hotkey revise abort: full discard")

                MainActor.assumeIsolated {
                    self.cancelReviseActivity()
                }
            }
            let reviseBinding = ModeBinding(
                bindingId: hk.id,
                owner: .globalAction(.revise),
                keyCode: CGKeyCode(hk.keyCode),
                modifiers: CGEventFlags(rawValue: hk.modifiers ?? 0),
                style: hk.style,
                onStart: reviseOnStart,
                onStop: reviseOnStop,
                onAbort: reviseOnAbort,
                onBusyConflict: { [weak self] in
                    Task { @MainActor [weak self] in
                        SoundFeedback.playError()
                        self?.appState.showError(L("请先完成当前操作", "Please finish current operation"))
                    }
                }
            )
            bindings.append(reviseBinding)
        }

        if let key = ManualInputSettings.load(modes: availableModes),
           ManualInputSettings.conflict(keyCode: key.keyCode, modifiers: key.modifiers, modes: availableModes) == nil {
            let toggle: @Sendable () -> Void = { [weak self] in
                MainActor.assumeIsolated { self?.toggleManualInput() }
            }
            bindings.append(ModeBinding(
                bindingId: key.id, owner: .manualInput, keyCode: CGKeyCode(key.keyCode),
                modifiers: CGEventFlags(rawValue: key.modifiers ?? 0), style: .toggle,
                onStart: toggle, onStop: toggle,
                onAbort: { [weak self] in MainActor.assumeIsolated { self?.cancelManualInput() } }))
        }
        hotkeyManager.onManualModePress = { [weak self] id in
            MainActor.assumeIsolated {
                guard let self, self.isEditingManualInput else { return false }
                if let mode = self.manualInputController?.draft.modes.first(where: { $0.id == id }) {
                    self.submitManualInput(mode: mode)
                }
                return true
            }
        }
        hotkeyManager.passesEscapeToInputMethod = { [weak self] in
            MainActor.assumeIsolated { self?.manualInputController?.hasMarkedText == true }
        }
        hotkeyManager.registerBindings(bindings)

        hotkeyManager.onKeyboardEvent = { [weak self] type, event in
            guard let self else { return false }
            return self.cmuxDefaultReplyController.handleKeyboardEvent(type: type, event: event)
        }

        // Cross-mode finish: user pressed mode B's key while mode A was recording.
        // The preference decides whether mode A or mode B processes the recording.
        hotkeyManager.onCrossModeFinish = { [weak self] newModeId in
            guard let self else { return }
            guard let newMode = availableModes.first(where: { $0.id == newModeId }) else { return }
            if MainActor.assumeIsolated({ self.askAnythingCoordinator.isRecordingFollowUp }) {
                _ = MainActor.assumeIsolated {
                    self.performSelectionAskRecordingAction(.finish)
                }
                return
            }
            let phase = MainActor.assumeIsolated { self.appState.barPhase }
            if phase == .recovering {
                MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                Task { _ = await self.session.handleRecoveryHotkeyPress() }
                return
            }
            if phase == .preparing {
                MainActor.assumeIsolated {
                    self.cancelCurrentRecordingStartAttempt()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.cancel()
                    self.focusWakeupController?.sessionDidFinish()
                    self.hotkeyManager.resetActiveState()
                }
                Task { await self.session.cancelRecording() }
                return
            }
            let startingMode = MainActor.assumeIsolated { self.appState.currentMode }
            let recordingStartToken = MainActor.assumeIsolated {
                self.recordingStartGate.generation
            }
            let allowsModeSwitch = CrossModeFinishPreference.isEnabled()
            let endingMode: ProcessingMode
            if allowsModeSwitch {
                let selectedProvider = KeychainService.selectedASRProvider
                let resolvedMode = ASRProviderRegistry.resolvedMode(for: newMode, provider: selectedProvider)
                endingMode = availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode
            } else {
                // Avoid provider resolution entirely when the starting mode must be retained.
                endingMode = newMode
            }
            let processingMode = CrossModeFinishPreference.processingMode(
                startingMode: startingMode,
                endingMode: endingMode,
                isEnabled: allowsModeSwitch
            )
            NSLog(
                "[Type4Me] >>> HOTKEY: Cross-mode finish (start=%@, end=%@, process=%@)",
                startingMode.name,
                newMode.name,
                processingMode.name
            )
            DebugFileLogger.log(
                "hotkey cross-mode finish start=\(startingMode.name) end=\(newMode.name) process=\(processingMode.name)"
            )

            MainActor.assumeIsolated { self.appState.stopRecording() }
            Task { @MainActor [weak self] in
                guard let self,
                      self.recordingStartGate.allowsStart(token: recordingStartToken),
                      let ownerGeneration = await self.session.activeRecordingGenerationForStop(),
                      self.recordingStartGate.allowsStart(token: recordingStartToken) else {
                    DebugFileLogger.log("cross-mode finish ignored for stale recording owner")
                    return
                }
                let canSwitch = allowsModeSwitch && (ownerGeneration >= 0
                    || RecognitionSession.supportsBufferedRecording(processingMode))
                if canSwitch {
                    self.appState.currentMode = processingMode
                    let switchedGeneration = await self.session.switchMode(to: processingMode)
                    guard switchedGeneration == ownerGeneration,
                          self.recordingStartGate.allowsStart(token: recordingStartToken) else {
                        DebugFileLogger.log("cross-mode finish superseded during mode switch")
                        return
                    }
                }
                await self.session.stopRecording(expectedGeneration: ownerGeneration)
            }
        }

        // Selection Ask follow-ups keep their coordinator semantics. Waiting
        // leaves Escape to the current app; active capture and processing retain
        // their cancellation policy (ASR/history may finish without injection).
        hotkeyManager.onESCAbort = { [weak self] in
            guard let self else { return false }
            if self.isEditingManualInput {
                self.cancelManualInput()
                return true
            }
            if MainActor.assumeIsolated({
                self.askAnythingCoordinator.isRecordingFollowUp
            }) {
                return MainActor.assumeIsolated {
                    self.performSelectionAskRecordingAction(.cancel)
                }
            }
            let phase = MainActor.assumeIsolated { self.appState.barPhase }
            guard EscapeAbortAction.action(for: phase) == .cancelActiveSession else {
                return false
            }
            NSLog("[Type4Me] >>> HOTKEY: ESC abort injection (phase=%@)", String(describing: phase))
            DebugFileLogger.log("hotkey ESC abort injection phase=\(phase)")
            if MainActor.assumeIsolated({ self.appState.activityKind == .revise }) {
                MainActor.assumeIsolated {
                    self.cancelReviseActivity()
                }
                return true
            }
            if phase == .preparing {
                MainActor.assumeIsolated {
                    self.cancelCurrentRecordingStartAttempt()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.stopRecording()
                    self.focusWakeupController?.sessionDidFinish()
                }
                Task { await self.session.cancelRecording() }
            } else {
                Task {
                    let suppressProcessingUI = await self.session.cancellationHidesProcessingUI()
                    await MainActor.run {
                        self.appState.stopRecording(
                            suppressProcessingUI: suppressProcessingUI
                        )
                    }
                    await self.session.abortAndStopRecording()
                }
            }
            return true
        }

        // Sync ESC abort enabled setting to HotkeyManager
        syncESCAbortSetting()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.syncESCAbortSetting()
            }
        }
    }

    /// Starts a Selection Ask follow-up recording after the prior session is idle.
    ///
    /// Args:
    ///   requestContext: Frozen Ask session metadata consumed by the follow-up.
    ///
    /// Returns:
    ///   `true` when startup was accepted; otherwise `false`.
    private func startSelectionAskFollowUp(requestContext: SelectionAskRequestContext) -> Bool {
        guard !hardwareCompanionInputTransitionInProgress else { return false }
        let phase = appState.barPhase
        switch phase {
        case .hidden, .focusWaiting, .done, .error:
            break
        case .preparing, .recording, .processing, .recovering:
            DebugFileLogger.log("selectionAsk follow-up blocked phase=\(phase)")
            return false
        }

        let selectedProvider = KeychainService.selectedASRProvider
        let availableModes = appState.availableModes
        let resolvedMode = ASRProviderRegistry.resolvedMode(for: .selectionAsk, provider: selectedProvider)
        let effectiveMode = availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode

        let recordingRequestedAt = ContinuousClock.now
        DebugFileLogger.log("selectionAsk follow-up start")
        let generation = selectionAskFollowUpStartGate.begin()
        let startToken = beginRecordingStartAttempt()
        focusWakeupController?.pauseForManualRecording()
        appState.selectModeForRecording(effectiveMode)
        appState.startRecording()
        pendingRecordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.awaitMonitorReleaseBeforeRecording(
                startToken: startToken, followUpGeneration: generation
            ) else { return }
            let ready = await self.session.awaitIdle()
            guard !Task.isCancelled else {
                _ = self.cancelRecordingStartAttempt(token: startToken)
                return
            }
            guard ready else {
                DebugFileLogger.log("selectionAsk follow-up start: awaitIdle timed out")
                self.cancelSelectionAskFollowUpStart(
                    startToken: startToken,
                    followUpGeneration: generation
                )
                return
            }
            guard self.recordingStartGate.allowsStart(token: startToken),
                  self.selectionAskFollowUpStartGate.allowsStart(
                      token: generation,
                      isFollowUpActive: self.askAnythingCoordinator.isRecordingFollowUp,
                      phase: self.appState.barPhase
                  ) else {
                DebugFileLogger.log("selectionAsk follow-up start: cancelled before session start")
                self.cancelSelectionAskFollowUpStart(
                    startToken: startToken,
                    followUpGeneration: generation
                )
                return
            }
            guard await self.drainRecognitionEvents(for: startToken),
                  !Task.isCancelled,
                  self.recordingStartGate.allowsStart(token: startToken) else {
                DebugFileLogger.log("selectionAsk follow-up start: cancelled during event drain")
                self.cancelSelectionAskFollowUpStart(
                    startToken: startToken,
                    followUpGeneration: generation
                )
                return
            }
            guard !Task.isCancelled,
                  self.recordingStartGate.allowsStart(token: startToken),
                  self.selectionAskFollowUpStartGate.allowsStart(
                      token: generation,
                      isFollowUpActive: self.askAnythingCoordinator.isRecordingFollowUp,
                      phase: self.appState.barPhase
                  ) else {
                DebugFileLogger.log("selectionAsk follow-up start: cancelled after context setup")
                self.cancelSelectionAskFollowUpStart(
                    startToken: startToken,
                    followUpGeneration: generation
                )
                return
            }
            await self.session.startRecording(
                mode: effectiveMode,
                requestedAt: recordingRequestedAt,
                isAutomation: false,
                selectionAskRequestContext: requestContext
            )
            self.finishRecordingStartAttempt(token: startToken)
        }
        return true
    }

    /// Cancels one failed Selection Ask start without touching a newer request.
    ///
    /// Args:
    ///   startToken: Shared recording-start token owned by the failed task.
    ///   followUpGeneration: Selection follow-up generation owned by the failed task.
    private func cancelSelectionAskFollowUpStart(
        startToken: Int,
        followUpGeneration: Int
    ) {
        guard selectionAskFollowUpStartGate.generation == followUpGeneration,
              cancelRecordingStartAttempt(token: startToken) else {
            return
        }
        selectionAskFollowUpStartGate.invalidate()
        recordSelectionAskRecordingDidEnd(.cancel)
        appState.cancel()
        focusWakeupController?.sessionDidFinish()
        hotkeyManager.resetActiveState()
    }

    private func finishSelectionAskFollowUp() {
        let phase = appState.barPhase
        DebugFileLogger.log("selectionAsk follow-up finish phase=\(phase)")
        selectionAskFollowUpStartGate.invalidate()
        hotkeyManager.resetActiveState()

        switch phase {
        case .recording:
            appState.stopRecording()
            Task { await self.session.stopRecording() }
        case .preparing:
            // No ASR session is ready to finalize yet, so there is no usable
            // question to process. Tear down the pending start deterministically.
            cancelCurrentRecordingStartAttempt()
            appState.cancel()
            focusWakeupController?.sessionDidFinish()
            Task { await self.session.cancelRecording() }
        case .focusWaiting, .processing, .recovering, .done, .error, .hidden:
            break
        }
    }

    private func cancelSelectionAskFollowUp() {
        let phase = appState.barPhase
        DebugFileLogger.log("selectionAsk follow-up cancel phase=\(phase)")
        selectionAskFollowUpStartGate.invalidate()
        cancelCurrentRecordingStartAttempt()
        appState.cancel()
        focusWakeupController?.sessionDidFinish()
        hotkeyManager.resetActiveState()
        Task { await self.session.cancelRecording() }
    }

    /// Cancels a queued or active Voice Revise without applying its edit.
    private func cancelReviseActivity() {
        let cancellationPhase = appState.barPhase
        cancelCurrentRecordingStartAttempt()
        selectionAskFollowUpStartGate.invalidate()
        hotkeyManager.resetActiveState()
        SoundFeedback.cancelActiveFeedback()

        if cancellationPhase == .preparing {
            appState.cancel()
            focusWakeupController?.sessionDidFinish()
        }
        Task { [weak self] in
            guard let self else { return }
            if cancellationPhase == .preparing {
                await self.session.cancelRecording()
            } else {
                let cancelled = await self.session.cancelReviseRecording()
                guard cancelled else { return }
                await MainActor.run {
                    self.appState.cancel()
                    self.focusWakeupController?.sessionDidFinish()
                }
            }
        }
    }

    private func performStandardRecordingAction(
        _ action: RecordingControlAction
    ) {
        if isEditingManualInput {
            switch action {
            case .finish: manualInputController?.show()
            case .cancel: cancelManualInput()
            }
            return
        }
        let phase = appState.barPhase
        guard phase == .preparing || phase == .recording else { return }

        DebugFileLogger.log("floating indicator: \(action) recording phase=\(phase)")
        hotkeyManager.resetActiveState()

        switch action {
        case .finish:
            if phase == .preparing {
                if appState.activityKind == .revise {
                    cancelReviseActivity()
                    return
                }
                cancelCurrentRecordingStartAttempt()
                selectionAskFollowUpStartGate.invalidate()
                appState.stopRecording()
                focusWakeupController?.sessionDidFinish()
                Task { await session.cancelRecording() }
            } else {
                appState.stopRecording()
                Task {
                    await session.stopRecording()
                }
            }
        case .cancel:
            if appState.activityKind == .revise {
                cancelReviseActivity()
            } else if phase == .preparing {
                cancelCurrentRecordingStartAttempt()
                selectionAskFollowUpStartGate.invalidate()
                appState.stopRecording()
                focusWakeupController?.sessionDidFinish()
                Task { await session.cancelRecording() }
            } else {
                Task {
                    let suppressProcessingUI = await session.cancellationHidesProcessingUI()
                    await MainActor.run {
                        appState.stopRecording(suppressProcessingUI: suppressProcessingUI)
                    }
                    await session.abortAndStopRecording()
                }
            }
        }
    }

    private func syncESCAbortSetting() {
        hotkeyManager.isESCAbortEnabled = true
    }

    private var retryTimer: Timer?
    private var hotkeyRetryCount = 0

    private func handleAccessibilityRevoked() {
        retryTimer?.invalidate()
        retryTimer = nil
        hotkeyRetryCount = 0
        hotkeyManager.stop()

        DebugFileLogger.log("hotkey accessibility revoked; tap torn down")

        let showWizard: Bool = {
            #if HAS_CLOUD_SUBSCRIPTION
            return !appState.hasCompletedSetup || appState.appEdition == nil
            #else
            return !appState.hasCompletedSetup
            #endif
        }()
        if !showWizard {
            presentPermissionGuide()
        }

        retryTimer = Timer.scheduledTimer(
            timeInterval: 2.0,
            target: self,
            selector: #selector(handleHotkeyRetry(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    private func startHotkeyWithRetry() {
        retryTimer?.invalidate()
        retryTimer = nil

        let success = hotkeyManager.start()
        NSLog("[Type4Me] Hotkey setup: %@", success ? "OK" : "FAILED (need Accessibility permission)")

        if success {
            hotkeyRetryCount = 0
            return
        }

        // Surface the unified permission guide. Skip on first launch when
        // the setup wizard will walk the user through permissions inline —
        // otherwise we'd stack the guide on top of the wizard.
        let showWizard: Bool = {
            #if HAS_CLOUD_SUBSCRIPTION
            return !appState.hasCompletedSetup || appState.appEdition == nil
            #else
            return !appState.hasCompletedSetup
            #endif
        }()
        if !showWizard {
            presentPermissionGuide()
        }

        hotkeyRetryCount = 0
        retryTimer = Timer.scheduledTimer(
            timeInterval: 2.0,
            target: self,
            selector: #selector(handleHotkeyRetry(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    @objc
    private func handleHotkeyRetry(_ timer: Timer) {
        guard PermissionManager.hasAccessibilityPermission else {
            return
        }
        let ok = hotkeyManager.start()
        hotkeyRetryCount += 1
        NSLog("[Type4Me] Hotkey retry #%d: %@", hotkeyRetryCount, ok ? "OK" : "still failing")
        if ok {
            timer.invalidate()
            retryTimer = nil
            hotkeyRetryCount = 0
        } else if hotkeyRetryCount >= 5 {
            // Permission granted but event tap still fails (macOS caches denial at kernel level).
            // Suggest restart.
            timer.invalidate()
            retryTimer = nil
            hotkeyRetryCount = 0
            NSLog("[Type4Me] Accessibility granted but hotkey tap failed after retries. Suggesting restart.")
            showRestartAlert()
        }
    }

    private func showRestartAlert() {
        let alert = NSAlert()
        alert.messageText = L("辅助功能权限已开启，但快捷键未生效", "Accessibility is enabled, but the hotkey is not working")
        alert.informativeText = L(
            "macOS 有时需要重启应用才能激活全局快捷键。点击「重启」自动重启 MyType。",
            "macOS sometimes requires an app restart before global hotkeys take effect. Click Restart to relaunch MyType."
        )
        alert.addButton(withTitle: L("重启", "Restart"))
        alert.addButton(withTitle: L("稍后", "Later"))
        alert.alertStyle = .informational

        if alert.runModal() == .alertFirstButtonReturn {
            // Relaunch the app
            let url = Bundle.main.bundleURL
            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = ["-n", url.path]
            try? task.run()
            NSApp.terminate(nil)
        }
    }

    @objc
    private func dockIconPreferenceChanged(_ notification: Notification) {
        // `UserDefaults.didChangeNotification` is delivered on whatever thread
        // performed the change. When another process (e.g. System Settings /
        // tccd while the user grants a permission) triggers a cross-process
        // preferences sync, this fires on a background thread. Touching NSApp
        // off the main thread is unsafe and crashes the app, so always hop to
        // main before reading/mutating the activation policy.
        if Thread.isMainThread {
            Self.applyDockIconPreference()
        } else {
            DispatchQueue.main.async { Self.applyDockIconPreference() }
        }
    }

    private static func applyDockIconPreference() {
        let showDock = UserDefaults.standard.object(forKey: "tf_showDockIcon") as? Bool ?? true
        let current = NSApp.activationPolicy()
        let desired: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        if current != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    // MARK: - Menu Bar Visibility Check (macOS 26+)

    /// On macOS 26 Tahoe, System Settings > Menu Bar > "Allow in Menu Bar" can hide
    /// third-party status items by rendering them offscreen. Detect this and alert the user.
    private func checkMenuBarVisibility() {
        // Only check on macOS 26+ where this feature exists
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return }

        // Delay to give SwiftUI MenuBarExtra time to create the status item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.performMenuBarCheck()
            }
        }
    }

    private func performMenuBarCheck() {
        // Find status bar windows belonging to our app.
        // SwiftUI's MenuBarExtra creates an NSStatusBarWindow with a button inside.
        let statusBarWindows = NSApp.windows.filter {
            $0.className.contains("NSStatusBar")
        }

        let isVisible: Bool
        if statusBarWindows.isEmpty {
            // No status bar window at all — icon wasn't created
            isVisible = false
        } else {
            // Check if any status bar window is in a reasonable screen position.
            // macOS 26 moves hidden items far offscreen (e.g. y < -10000).
            // Check against ALL screens to handle multi-monitor setups correctly.
            let allScreens = NSScreen.screens
            isVisible = statusBarWindows.contains { window in
                let frame = window.frame
                return allScreens.contains { screen in
                    let sf = screen.frame
                    return frame.origin.x >= sf.minX - 100
                        && frame.origin.x <= sf.maxX + 100
                        && frame.origin.y >= sf.minY - 100
                }
            }
        }

        guard !isVisible else { return }

        NSLog("[Type4Me] Menu bar icon appears hidden by system settings")

        let alert = NSAlert()
        alert.messageText = L(
            "菜单栏图标被隐藏",
            "Menu Bar Icon Hidden"
        )
        alert.informativeText = L(
            "macOS 的菜单栏设置可能隐藏了 MyType 图标。\n\n请前往 系统设置 > 菜单栏，在「允许在菜单栏中显示」列表中开启 MyType。",
            "macOS may have hidden the MyType icon.\n\nGo to System Settings > Menu Bar and enable MyType in the 'Allow in Menu Bar' list."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("打开系统设置", "Open System Settings"))
        alert.addButton(withTitle: L("稍后处理", "Later"))

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            // Open Menu Bar settings (macOS 26+)
            if let url = URL(string: "x-apple.systempreferences:com.apple.MenuBar-Settings") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Stored by MenuBarContent so AppDelegate can open the setup wizard window.
    static var openSetupAction: (() -> Void)?

    /// Stored by MenuBarContent so AppDelegate can open the settings window.
    static var openSettingsAction: (() -> Void)?

    /// The actual settings scene, kept weakly so auxiliary panels cannot stand in for it.
    static weak var settingsWindow: NSWindow?

    /// Stored by MenuBarContent so AppDelegate can open the unified
    /// permission guide window from anywhere (startup, hotkey failure path,
    /// etc.). If the action isn't wired yet (e.g. very early in launch
    /// before the first MenuBarExtra render), calls are retried on the next
    /// runloop.
    static var openPermissionGuideAction: (() -> Void)?
    /// Read-only live state used by settings without probing the settings window as an input target.
    static var inputMonitoringStatusProvider: (() -> FocusWakeupDiagnosticStatus)?
    static var keyboardEventMonitorStateProvider: (() -> String)?
    /// An explicit user retry; recording and processing keep their existing ownership.
    static var retryInputMonitoringAction: (() -> Void)?

    /// Static convenience to open the setup wizard.
    static func presentSetupWizard() {
        if let action = openSetupAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Static convenience to open the settings window.
    static func presentSettings() {
        if bringSettingsWindowToFront() { return }
        if let action = openSettingsAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Restores and focuses the registered main window without changing auxiliary panels.
    ///
    /// Returns:
    ///   Whether an existing settings scene was found and brought to the front.
    private static func bringSettingsWindowToFront() -> Bool {
        guard let window = settingsWindow, window.isVisible || window.isMiniaturized else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// Static convenience to open the permission guide window.
    static func presentPermissionGuide() {
        if let action = openPermissionGuideAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Present the setup wizard window, activating the app and retrying
    /// until the SwiftUI scene registers its open action.
    func presentSetupWizard(remainingAttempts: Int = 25) {
        if let action = Self.openSetupAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard remainingAttempts > 0 else {
            NSLog("[Type4Me] Failed to present setup wizard: open action not registered after retries")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.presentSetupWizard(remainingAttempts: remainingAttempts - 1)
        }
    }

    /// Present the permission guide window, activating the app and retrying
    /// until the SwiftUI scene registers its open action.
    func presentPermissionGuide() {
        if let action = Self.openPermissionGuideAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.presentPermissionGuide()
        }
    }
    /// Present the settings window from anywhere (URL command, Dock reopen,
    /// etc.). Uses the standard SwiftUI settings-open selector so it works
    /// even before the MenuBarExtra scene has registered `openSettingsAction`,
    /// and retries on the next runloop until a window is visible.
    ///
    /// Args:
    ///   remainingAttempts: Bounded number of retries while SwiftUI creates the main scene.
    func presentSettings(remainingAttempts: Int = 25) {
        if Self.bringSettingsWindowToFront() { return }
        _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        Self.openSettingsAction?()
        NSApp.activate(ignoringOtherApps: true)
        guard remainingAttempts > 1 else {
            NSLog("[Type4Me] Timed out while opening Settings")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.presentSettings(remainingAttempts: remainingAttempts - 1)
        }
    }

    func presentAskAnything(sessionID: UUID?) {
        navigationModel.selectedTab = .askAnything
        navigationModel.pendingAskAnythingSessionID = sessionID
        askAnythingCoordinator.presentInMainWindow()
        selectionAskController?.hide()
        presentSettings()
    }

    #if DEBUG
    /// Opens the main scene for an explicitly requested development preview.
    ///
    /// Args:
    ///   remainingAttempts: Bounded number of retries while the preview scene is created.
    private func presentSettingsWhenReady(remainingAttempts: Int) {
        if Self.bringSettingsWindowToFront() { return }
        _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        if let action = Self.openSettingsAction {
            action()
        }
        guard remainingAttempts > 1 else {
            NSLog("[Type4Me] Timed out while opening Settings for UI preview")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.presentSettingsWhenReady(remainingAttempts: remainingAttempts - 1)
        }
    }
    #endif

    /// Checks at launch, then keeps re-checking for as long as the app runs. A
    /// menu bar app can go weeks without a relaunch, and a launch-only check would
    /// leave a single snapshot from the day it started.
    private func startDataBackupScheduler() {
        backupSchedulerTask?.cancel()
        // Off the main actor: copying the databases should never block the UI.
        backupSchedulerTask = Task.detached(priority: .utility) {
            await DataBackupScheduler.run()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hardwareCompanionRebindTask?.cancel()
        hardwareCompanionObservers.forEach(NotificationCenter.default.removeObserver)
        hardwareCompanionObservers.removeAll()
        HardwareCompanionBridge.shared.stop()
        doubaoPreparationTask?.cancel()
        doubaoPreparationTask = nil
        DoubaoOfflineASRClient.shutdownForApplicationExit()
        if let doubaoCredentialsObserver {
            NotificationCenter.default.removeObserver(doubaoCredentialsObserver)
        }
        doubaoCredentialsObserver = nil
        BoyaButtonService.shared.stop()
        AgentSessionPrivacyController.shared.stop()
        AgentSessionPrivacy.presentConsent = nil
        AgentInboxStore.shared.onCompletion = nil
        AgentInboxStore.shared.onRequest = nil
        AgentInboxStore.shared.onFailure = nil
        AgentInboxPanelController.shared.stop()
        hotkeyManager.stop()
        inputDeviceChangeObservers.forEach(NotificationCenter.default.removeObserver)
        inputDeviceChangeObservers.removeAll()

        recognitionEventContinuation?.finish()
        recognitionEventTask?.cancel()
        focusWakeupController?.stop()
        if let agentActivityResultObserver {
            NotificationCenter.default.removeObserver(agentActivityResultObserver)
        }
        agentActivityResultObserver = nil
        backupSchedulerTask?.cancel()
        if let privateVaultSetupObserver {
            NotificationCenter.default.removeObserver(privateVaultSetupObserver)
        }
        privateVaultSetupObserver = nil
        PrivateVaultController.shared.releaseForTermination()
        SystemVolumeManager.restore()
        // Synchronous kill: don't rely on async Task, app exits immediately after this returns
        SenseVoiceServerManager.killAllServerProcesses()
    }

    // MARK: - URL Scheme Handling

    func application(_ application: NSApplication, open urls: [URL]) {
        let acceptedSchemes = Self.registeredURLSchemes()
        for url in urls {
            guard let scheme = url.scheme?.lowercased(), acceptedSchemes.contains(scheme) else {
                NSLog("[Type4Me] Ignored URL with unregistered scheme")
                continue
            }
            switch url.host?.lowercased() {
            case "start", "stop", "toggle":
                handleRecordingURL(url, acceptedSchemes: acceptedSchemes)
            case "vocabulary":
                handleVocabularyURL(url, acceptedSchemes: acceptedSchemes)
            case "reload-vocabulary":
                NSLog("[Type4Me] URL command: reload-vocabulary")
                SnippetStorage.invalidateCache()
                HotwordStorage.invalidateCache()
                NotificationCenter.default.post(name: SnippetStorage.didChangeNotification, object: nil)
                NotificationCenter.default.post(name: HotwordStorage.didChangeNotification, object: nil)
                SenseVoiceServerManager.syncHotwordsAndRestart()
            case "auth":
                NSLog("[Type4Me] URL command: auth (no-op, code-based auth now)")
            case "settings", "preferences":
                NSLog("[Type4Me] URL command: settings")
                presentSettings()
            default:
                NSLog("[Type4Me] Unknown URL command: \(url)")
            }
        }
    }

    private static func registeredURLSchemes(bundle: Bundle = .main) -> Set<String> {
        guard let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
            return [AppIdentity.urlScheme]
        }
        let schemes = types
            .compactMap { $0["CFBundleURLSchemes"] as? [String] }
            .flatMap { $0 }
            .map { $0.lowercased() }
        return schemes.isEmpty ? [AppIdentity.urlScheme] : Set(schemes)
    }

    private func handleRecordingURL(_ url: URL, acceptedSchemes: Set<String>) {
        switch RecordingURLCommandParser.parse(url, allowedSchemes: acceptedSchemes) {
        case .failure(let error):
            NSLog("[Type4Me] Recording URL rejected: \(String(describing: error))")
            DebugFileLogger.log("url recording command rejected: \(error)")
        case .success(let command):
            // This is a headless automation command; if it cold-launched the app,
            // do not force the first-run setup wizard over the recording.
            suppressSetupWizardForHeadlessLaunch = true
            handleRecordingURLCommand(command)
        }
    }

    func handleRecordingURLCommand(_ command: RecordingURLCommand) {
        let phase = appState.barPhase
        let decision = RecordingURLDecision.decide(for: command, phase: phase)
        NSLog("[Type4Me] URL command: %@ -> decision: %@", command.rawValue, String(describing: decision))
        switch decision {
        case .start:
            // Only a real start yields focus. no-op commands must not touch window
            // state, per the product spec ("safe no-op, do not steal focus").
            yieldFocusToPreviousApp()
            requestURLRecordingStart()
        case .finish:
            requestURLRecordingStop()
        case .ignore:
            DebugFileLogger.log("url \(command.rawValue) ignored phase=\(phase)")
        }
    }

    /// Hide Type4Me if a URL command activated it, so the previously focused app
    /// regains focus before recording (and later injection) begins. The deferred
    /// re-check covers activation that lands just after this handler runs.
    private func yieldFocusToPreviousApp() {
        if NSApp.isActive {
            NSApp.hide(nil)
        }
        DispatchQueue.main.async {
            if NSApp.isActive {
                NSApp.hide(nil)
            }
        }
    }

    private func requestURLRecordingStart() {
        requestRecordingStart(
            mode: appState.currentMode,
            source: .urlScheme
        )
    }

    private func requestURLRecordingStop() {
        performStandardRecordingAction(.finish)
    }

    private func handleVocabularyURL(_ url: URL, acceptedSchemes: Set<String>) {
        switch VocabularyURLCommandParser.parse(url, allowedSchemes: acceptedSchemes) {
        case .failure(let error):
            NSLog("[Type4Me] Vocabulary URL rejected: \(String(describing: error))")
        case .success(let command):
            guard command.silent else {
                VocabularyNavigationCenter.shared.submit(command.navigationRequest)
                presentSettings()
                return
            }

            let result: VocabularyCommandResult
            switch command.section {
            case .hotwords:
                guard let word = command.word else { return }
                result = VocabularyCommandService.live.addHotword(word)
            case .snippets:
                guard let trigger = command.trigger, let replacement = command.replacement else { return }
                result = VocabularyCommandService.live.addSnippet(
                    trigger: trigger,
                    replacement: replacement
                )
            }
            NSLog("[Type4Me] Silent vocabulary URL result: \(String(describing: result))")
        }
    }

    /// Opens the main scene even when AppKit reports a visible notification panel.
    ///
    /// Args:
    ///   sender: Application receiving the Dock reopen event.
    ///   flag: Visibility hint that may refer only to an auxiliary window.
    ///
    /// Returns:
    ///   True to preserve AppKit's normal reopening behavior.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presentSettings()
        return true
    }

    /// Only reset hotkey state when no new recording is in progress.
    /// Prevents a stale finalized/completed event from corrupting the toggle
    /// state of a recording that started after the event was emitted.
    private func safeResetHotkeyState() {
        let phase = appState.barPhase
        if phase == .recording || phase == .preparing {
            DebugFileLogger.log("safeResetHotkeyState: skipped (barPhase=\(phase))")
            return
        }
        hotkeyManager.resetActiveState()
    }

    private func userFacingMessage(for error: Error) -> String {
        if let captureError = error as? AudioCaptureError,
           let description = captureError.errorDescription {
            return description
        }

        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription,
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }

        let nsError = error as NSError
        if let description = nsError.userInfo[NSLocalizedDescriptionKey] as? String,
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }

        return L("录音启动失败", "Failed to start recording")
    }
}

// MARK: - Menu Bar Content

struct MenuBarContent: View {
    var registerWindowActions = true
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    var body: some View {
        AgentInboxMenuEntry(inbox: .shared) {
            guard AgentSessionPrivacy.requestAccess() else { return }
            AgentInboxPanelController.shared.show()
        }
        Button(L("交接 Agent 会话…", "Hand Off an Agent Conversation…")) {
            AgentHandoffWindowController.shared.show()
        }
        Divider()
        MenuBarControlCenterView(registerWindowActions: registerWindowActions)
    }
}
