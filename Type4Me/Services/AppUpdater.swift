import AppKit
import Observation
import Sparkle

/// Sparkle owns the signed feed, build comparison, delta selection, fallback and installation.
/// Both the menu and About observe this single user driver, with no second download path.
@MainActor @Observable
final class AppUpdater: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    enum State: Equatable {
        case unavailable, idle, checking, current, offered
        case downloading(progress: Double)
        case verifying, readyToInstall, waitingForIdle, installing
        case failed(Int)
    }

    private(set) var state: State = .unavailable
    private(set) var release: UpdateInfo?
    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var choice: ((SPUUserUpdateChoice) -> Void)?
    @ObservationIgnored private var cancel: (() -> Void)?
    private var retryTermination: (() -> Void)?
    var canRetryRelaunch: Bool { retryTermination != nil }
    @ObservationIgnored private var canRestart: (() async -> Bool)?
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private var expected: UInt64 = 0
    @ObservationIgnored private var received: UInt64 = 0

    func start(appState: AppState, canRestart: @escaping () async -> Bool) {
        let bundle = Bundle.main
        guard updater == nil, bundle.bundleIdentifier == "com.mytype.app",
              let resources = bundle.resourceURL else { return }
        let offline = FileManager.default.fileExists(atPath: resources.appendingPathComponent("DoubaoOffline").path)
        let feed = MyTypeUpdatePolicy.feedURL(hasOfflineRuntime: offline)
        guard bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String == feed.absoluteString,
              bundle.object(forInfoDictionaryKey: "SURequireSignedFeed") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "SURequireFeedBundleIdentifier") as? Bool == true else { return }

        self.appState = appState
        self.canRestart = canRestart
        let engine = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        do {
            try engine.start()
            updater = engine
            state = .idle
        } catch {
            NSLog("[AppUpdater] Start failed (%ld)", (error as NSError).code)
        }
    }

    var canCheck: Bool {
        switch state {
        case .idle, .current, .failed: return true
        default: return false
        }
    }

    func checkNow() {
        guard canCheck, let updater, updater.canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    func download() {
        guard state == .offered, let reply = choice else { return }
        choice = nil
        state = .downloading(progress: 0)
        reply(.install)
    }

    func dismissOffer() {
        guard state == .offered, let reply = choice else { return }
        clearSession()
        reply(.dismiss)
    }

    func cancelDownload() {
        guard let cancel else { return }
        clearSession()
        cancel()
    }

    func installAndRestart() {
        guard state == .readyToInstall, choice != nil else { return }
        state = .waitingForIdle
        waitTask = Task { [weak self] in
            guard let self else { return }
            await self.waitUntilIdle()
            guard !Task.isCancelled, self.state == .waitingForIdle, let reply = self.choice else { return }
            self.choice = nil
            self.state = .installing
            reply(.install)
        }
    }

    func stopWaiting() {
        guard state == .waitingForIdle else { return }
        waitTask?.cancel()
        waitTask = nil
        state = .readyToInstall
    }

    func waitUntilIdle() async {
        while !Task.isCancelled, let canRestart {
            if await canRestart() { return }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    func retryRelaunch() {
        retryTermination?()
    }

    private func clearSession() {
        waitTask?.cancel()
        waitTask = nil
        choice = nil
        cancel = nil
        retryTermination = nil
        release = nil
        appState?.hasUnseenUpdate = false
        switch state {
        case .current, .failed, .unavailable: break
        default: state = .idle
        }
    }

    // Scheduled checks are configured by the signed app's Info.plist. Never send a system profile.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        cancel = cancellation
        state = .checking
    }

    func showUpdateFound(with item: SUAppcastItem, state updateState: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancel = nil
        guard item.signingValidationStatus == .succeeded, !item.isInformationOnlyUpdate, let url = item.fileURL,
              url.scheme == "https", url.host == "github.com",
              url.path.hasPrefix(MyTypeUpdatePolicy.releases.path + "/download/") else {
            state = .failed(NSURLErrorUnsupportedURL)
            reply(.dismiss)
            return
        }
        release = UpdateInfo(item)
        choice = reply
        state = updateState.stage == .installing ? .readyToInstall : .offered
        appState?.hasUnseenUpdate = !updateState.userInitiated
    }

    // The release pipeline embeds release notes in the signed XML, never in a separate web view.
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool { false }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        state = .current
        clearSession()
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        state = .failed((error as NSError).code)
        clearSession()
        acknowledgement()
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        // Also called when Sparkle retries a failed delta with the full archive.
        release = UpdateInfo(item)
        received = 0
        expected = item.contentLength
        state = .downloading(progress: 0)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        cancel = cancellation
        state = .downloading(progress: 0)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expected = expectedContentLength
        received = 0
        state = .downloading(progress: 0)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        guard expected > 0 else { return }
        state = .downloading(progress: min(1, Double(received) / Double(expected)))
    }

    func showDownloadDidStartExtractingUpdate() {
        cancel = nil
        state = .verifying
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        choice = reply
        state = .readyToInstall
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        retryTermination = terminated ? nil : retryTerminatingApplication
        state = .installing
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        clearSession()
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        clearSession()
    }
}

private extension UpdateInfo {
    init(_ item: SUAppcastItem) {
        self.init(version: item.displayVersionString, build: item.versionString, notes: item.itemDescription ?? "",
                  isDelta: item.isDeltaUpdate, bytes: item.contentLength)
    }
}
