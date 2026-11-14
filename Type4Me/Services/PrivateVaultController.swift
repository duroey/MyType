import AppKit
import Foundation
import Observation
import Security

/// Semantic status shared by first-run authorization and persistent settings surfaces.
enum PrivateVaultState: Equatable, Sendable {
    case checking
    case needsSetup
    case locked
    case unlocked
    case failed

    /// Renders protection status in the currently selected product language.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   Localized status without exposing stored values or system error text.
    func title(english: Bool) -> String {
        switch self {
        case .checking: return english ? "Checking private data protection" : "正在检查私密信息保护"
        case .needsSetup: return english ? "Private data protection is waiting for setup" : "等待启用私密信息保护"
        case .locked: return english ? "Private information is locked" : "私密信息待解锁"
        case .unlocked: return english ? "Private information is protected and ready" : "私密信息已受保护，可以使用"
        case .failed: return english ? "Private information is unavailable" : "私密信息暂不可用"
        }
    }

    /// Explains the one shared authorization boundary without promising permanent system access.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   Localized recovery or protection guidance.
    func help(english: Bool) -> String {
        switch self {
        case .checking:
            return english ? "Checking the shared vault locally. This check does not request authorization."
                : "正在本机检查统一保险库，此检查不会请求授权。"
        case .needsSetup:
            return english ? "Protect provider credentials, sign-in tokens and enrolled face features together on this Mac. macOS asks for authorization only if needed."
                : "将供应商凭据、登录令牌和录入的面部特征统一加密保存在本机。仅在需要时由 macOS 请求授权。"
        case .locked:
            return english ? "Unlock once here so all features can use the same vault. No provider requests its own Keychain authorization."
                : "在此统一解锁后，各功能共用同一个保险库，各供应商不会分别请求钥匙串授权。"
        case .unlocked:
            return english ? "Adding providers or replacing face enrollment reuses the same protected key. Resetting Keychain or changing the app’s signing identity may require authorization again."
                : "新增供应商或重新录入面部会复用同一把受保护密钥。重置钥匙串或更换应用签名后，系统可能需要再次授权。"
        case .failed:
            return english ? "The vault could not be opened or migrated. Existing records are retained. Retry after checking this Mac’s Keychain and file access."
                : "无法打开或迁移保险库，现有记录会保留。请检查本机钥匙串和文件访问权限后重试。"
        }
    }

    /// Selects the single explicit authorization or retry action for this state.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   Localized action text.
    func actionTitle(english: Bool) -> String {
        switch self {
        case .checking: return english ? "Please wait…" : "请稍候…"
        case .needsSetup: return english ? "Enable Protection" : "启用保护"
        case .locked: return english ? "Unlock Private Information" : "解锁私密信息"
        case .unlocked: return english ? "Check Again" : "重新检查"
        case .failed: return english ? "Retry Unlock" : "重新解锁"
        }
    }
}

extension Notification.Name {
    static let privateVaultDidUnlock = Notification.Name("MyTypePrivateVaultDidUnlock")
    static let privateVaultDidLock = Notification.Name("MyTypePrivateVaultDidLock")
}

/// Describes one shared authorization attempt without exposing credentials or storage errors.
enum PrivateVaultAuthorizationResult: Equatable, Sendable {
    case unlocked
    case cancelled
    case unavailable
}

/// Owns the only user-facing authorization flow; business operations never enable Keychain UI.
@MainActor
@Observable
final class PrivateVaultController {
    enum FailureKind: Equatable, Sendable { case missingKey, authorizationRequired, cancelled, unavailable }

    /// Injectable synchronous operations execute only on the controller's serial worker.
    struct Operations: Sendable {
        var hasEncryptedStore: @Sendable () -> Bool
        var unlock: @Sendable (Bool) throws -> Void
        var migrate: @Sendable () throws -> Void
        var importBundledCredentials: @Sendable () throws -> Void
        var lock: @Sendable () -> Void
        var invalidateCaches: @Sendable () -> Void
        var classifyError: @Sendable (Error) -> FailureKind
    }

    private enum Intent: Sendable { case silent, interactive }

    /// Keeps each caller's outcome independent of later observable state changes.
    private struct OperationResult: Sendable {
        let state: PrivateVaultState
        let failure: FailureKind?

        static let cancelled = Self(state: .locked, failure: .cancelled)
        static let unavailable = Self(state: .failed, failure: .unavailable)

        var authorization: PrivateVaultAuthorizationResult {
            if state == .unlocked { return .unlocked }
            return failure == .cancelled ? .cancelled : .unavailable
        }

        var permitsInteractiveUpgrade: Bool {
            failure == .authorizationRequired || (state == .needsSetup && failure == .missingKey)
        }
    }

    /// Shares one upgrade even when a silent check's waiters resume at different times.
    private final class SilentUpgrade {
        var task: Task<OperationResult, Never>?
    }

    static let shared = PrivateVaultController()

    private(set) var state: PrivateVaultState = .checking
    private let operations: Operations
    private let presentSetup: @MainActor () -> Bool
    private let queue = DispatchQueue(label: "com.mytype.private-vault.authorization", qos: .userInitiated)
    private var inFlight: Task<OperationResult, Never>?
    private var inFlightIntent: Intent?
    private var inFlightUpgrade: SilentUpgrade?
    private var requestID: UUID?
    private var startupInteractionAttempted = false
    private var announcedUnlocked = false
    private var terminating = false

    /// Creates a dormant authorization owner without reading credentials or showing a dialog.
    ///
    /// Args:
    ///   operations: Injected storage operations; nil selects the one application vault.
    ///   presentSetup: Explicit first-run prompt, replaceable without displaying native UI in tests.
    init(operations: Operations? = nil, presentSetup: (@MainActor () -> Bool)? = nil) {
        self.operations = operations ?? Self.liveOperations
        self.presentSetup = presentSetup ?? Self.presentInitialSetup
    }

    /// Checks access, then initializes or unlocks shared protection once during a safe normal launch.
    ///
    /// Args:
    ///   presentSetupIfNeeded: False for headless launches or while the system-permission wizard is active.
    ///   shouldPresentSetup: Live foreground/recording probe checked after the asynchronous silent work.
    /// Returns:
    ///   The bounded startup task, allowing hardware-free tests to await its final state.
    @discardableResult
    func prepareAfterLaunch(
        presentSetupIfNeeded: Bool = true,
        shouldPresentSetup: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.terminating else { return }
            let result = await self.perform(.silent)
            guard !Task.isCancelled, presentSetupIfNeeded, !self.startupInteractionAttempted,
                  !self.terminating, shouldPresentSetup() else { return }
            switch result.state {
            case .needsSetup where result.failure != .cancelled:
                self.startupInteractionAttempted = true
                if self.presentSetup() { await self.unlock() }
            case .locked where result.failure == .authorizationRequired:
                self.startupInteractionAttempted = true
                _ = await self.authorizeForUse()
            default:
                break
            }
        }
    }

    /// Attempts existing shared access without creating a key or allowing authorization UI.
    func prepareSilently() async { _ = await perform(.silent) }

    /// Allows one deliberate shared authorization, never an individual provider prompt.
    func unlock() async { _ = await authorizeForUse() }

    /// Recovers a foreground business operation through the single shared authorization owner.
    ///
    /// Returns:
    ///   This request's outcome, independent of later controller status changes.
    func authorizeForUse() async -> PrivateVaultAuthorizationResult {
        guard !terminating else { return .unavailable }
        guard !Task.isCancelled else { return .cancelled }
        startupInteractionAttempted = true
        return await perform(.interactive).authorization
    }

    /// Releases cached secrets after any in-flight worker operation and suppresses late UI results.
    func releaseForTermination() {
        terminating = true
        requestID = nil
        inFlight?.cancel()
        operations.invalidateCaches()
        let operations = self.operations
        queue.async {
            operations.lock()
            operations.invalidateCaches()
        }
    }

    /// Shares one in-flight task and preserves an explicit unlock requested during a silent check.
    ///
    /// Args:
    ///   intent: Whether this request may ask the system for authorization.
    ///   mayUpgradeSilent: Whether a pending silent result may become one interactive request.
    /// Returns:
    ///   The exact shared attempt outcome, or the caller's cancellation/termination boundary.
    private func perform(_ intent: Intent, mayUpgradeSilent: Bool = true) async -> OperationResult {
        guard !terminating else { return .unavailable }
        guard !Task.isCancelled else { return .cancelled }
        if let inFlight {
            let existingIntent = inFlightIntent
            let upgrade = inFlightUpgrade
            let result = await inFlight.value
            guard !terminating else { return .unavailable }
            guard !Task.isCancelled else { return .cancelled }
            if intent == .interactive, existingIntent == .silent, mayUpgradeSilent,
               result.permitsInteractiveUpgrade, let upgrade {
                let promoted: Task<OperationResult, Never>
                if let shared = upgrade.task {
                    promoted = shared
                } else {
                    let shared = Task { @MainActor [weak self] in
                        guard let self else { return OperationResult.unavailable }
                        return await self.perform(.interactive, mayUpgradeSilent: false)
                    }
                    upgrade.task = shared
                    promoted = shared
                }
                let promotedResult = await promoted.value
                guard !terminating else { return .unavailable }
                return Task.isCancelled ? .cancelled : promotedResult
            }
            return result
        }
        let id = UUID()
        requestID = id
        inFlightIntent = intent
        inFlightUpgrade = intent == .silent ? SilentUpgrade() : nil
        state = .checking
        let operations = self.operations
        let queue = self.queue
        let task = Task<OperationResult, Never> { @MainActor [weak self] in
            guard !Task.isCancelled, self?.terminating == false else { return .unavailable }
            let result: OperationResult = await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: Self.run(intent, operations: operations))
                }
            }
            self?.finish(result, request: id)
            return result
        }
        inFlight = task
        let result = await task.value
        guard !terminating else { return .unavailable }
        return Task.isCancelled ? .cancelled : result
    }

    /// Runs key access and all authorized migration work without blocking the main actor.
    ///
    /// Args:
    ///   intent: Authorization policy selected by the user-facing owner.
    ///   operations: Testable storage boundary with no UI objects.
    /// Returns:
    ///   A semantic result containing no credential bytes or raw error messages.
    nonisolated private static func run(_ intent: Intent, operations: Operations) -> OperationResult {
        let existed = operations.hasEncryptedStore()
        do {
            try operations.unlock(intent == .interactive)
            try operations.migrate()
            try operations.importBundledCredentials()
            try operations.migrate()
            return OperationResult(state: .unlocked, failure: nil)
        } catch {
            operations.lock()
            operations.invalidateCaches()
            let failure = operations.classifyError(error)
            let state: PrivateVaultState
            switch failure {
            case .missingKey: state = existed ? .failed : .needsSetup
            case .authorizationRequired, .cancelled: state = existed ? .locked : .needsSetup
            case .unavailable: state = .failed
            }
            return OperationResult(state: state, failure: failure)
        }
    }

    /// Publishes each shared authorization transition once and rejects termination-era results.
    ///
    /// Args:
    ///   result: Completed worker status.
    ///   request: Token still owning this operation.
    private func finish(_ result: OperationResult, request: UUID) {
        guard !terminating, requestID == request else { return }
        inFlight = nil
        inFlightIntent = nil
        inFlightUpgrade = nil
        requestID = nil
        state = result.state
        if result.state == .unlocked {
            if !announcedUnlocked {
                announcedUnlocked = true
                NotificationCenter.default.post(name: .privateVaultDidUnlock, object: nil)
            }
        } else {
            announcedUnlocked = false
            NotificationCenter.default.post(name: .privateVaultDidLock, object: nil)
        }
    }

    private static var liveOperations: Operations {
        Operations(
            hasEncryptedStore: { PrivateVaultRegistry.sharedVault.hasEncryptedStore },
            unlock: { try PrivateVaultRegistry.sharedVault.unlock(allowInteraction: $0) },
            migrate: { try KeychainService.migratePrivateStorageIntoVault() },
            importBundledCredentials: { _ = try BundledCredentialBootstrap.importIfAvailable() },
            lock: { PrivateVaultRegistry.sharedVault.lock() },
            invalidateCaches: { KeychainService.invalidatePrivateVaultCaches() },
            classifyError: { Self.failureKind(for: $0) }
        )
    }

    /// Classifies only typed local storage failures, without guessing from messages or HTTP errors.
    ///
    /// Args:
    ///   error: Error returned by a credential, vault or master-key operation.
    /// Returns:
    ///   The safe recovery category; cancellation, corruption and migration failures never request unlock.
    nonisolated static func failureKind(for error: Error) -> FailureKind {
        if let error = error as? KeychainReadError {
            switch error {
            case .locked(let status):
                return status == errSecUserCanceled ? .cancelled : .authorizationRequired
            case .unavailable(let status):
                return status == errSecUserCanceled ? .cancelled : .unavailable
            case .invalidData, .migrationIncomplete:
                return .unavailable
            }
        }
        if let error = error as? PrivateDataVault.Failure {
            return error == .locked ? .authorizationRequired : .unavailable
        }
        guard let error = error as? PrivateVaultKeyStoreError else { return .unavailable }
        switch error {
        case .keyMissing: return .missingKey
        case .interactionRequired: return .authorizationRequired
        case .cancelled: return .cancelled
        case .keychain(let status):
            switch status {
            case errSecUserCanceled: return .cancelled
            case errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed:
                return .authorizationRequired
            default: return .unavailable
            }
        case .invalidKey, .interactionPolicy, .verificationFailed:
            return .unavailable
        }
    }

    /// Presents one application-level explanation before any optional system authentication.
    ///
    /// Returns:
    ///   Whether the user chose to enable the shared vault now.
    private static func presentInitialSetup() -> Bool {
        let english = AppLanguage.current == .en
        let alert = NSAlert()
        alert.messageText = english ? "Enable MyType Private Data Protection" : "启用 MyType 私密信息保护"
        alert.informativeText = english
            ? "Keep provider credentials, sign-in tokens and enrolled face features together in an encrypted vault on this Mac. Keychain holds one shared key. If macOS needs authorization, it will ask through a system window. You can also enable protection later in General Settings."
            : "将供应商凭据、登录令牌和录入的面部特征统一加密保存在本机，钥匙串只保管一把共用密钥。macOS 需要授权时会通过系统窗口提示，也可以稍后在通用设置中启用。"
        alert.addButton(withTitle: english ? "Enable Protection" : "启用保护")
        alert.addButton(withTitle: english ? "Later" : "稍后")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
