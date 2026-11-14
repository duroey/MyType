import XCTest
@testable import Type4Me

@MainActor
final class OwnerFaceProfileLifecycleTests: XCTestCase {
    private final class MemoryStore: OwnerFaceProfileStoring {
        enum Failure: Error { case unavailable }
        var profile: OwnerFaceProfile?
        var loadCount = 0
        var deleteCount = 0
        var failReads = false
        var requiresReenrollment = false
        var failDeletion = false

        /// Returns isolated test data and never accesses the system keychain.
        func load() throws -> OwnerFaceProfile? {
            loadCount += 1
            if failReads { throw Failure.unavailable }
            if requiresReenrollment { throw OwnerFaceProfileStore.Failure.incompatibleModel }
            return profile
        }

        /// Saves an isolated template only for tests that explicitly request replacement.
        func save(_ profile: OwnerFaceProfile) throws { self.profile = profile }

        /// Models atomic deletion failure without deleting an existing template.
        func delete() throws {
            deleteCount += 1
            if failDeletion { throw Failure.unavailable }
            profile = nil
        }
    }

    /// Builds a model-compatible synthetic identity without any person's face data.
    private func profile() throws -> OwnerFaceProfile {
        var vector = [Float](repeating: 0, count: OwnerFaceSettings.dimension)
        vector[0] = 1
        return try OwnerFaceProfile(embeddings: [vector])
    }

    /// Off-state creation and shutdown cannot access or erase a saved identity.
    func testDisabledMonitorDoesNotReadOrEraseTemplate() throws {
        let store = MemoryStore()
        store.profile = try profile()
        let monitor = LookToSpeakMonitor(isEnabled: { false }, profileStore: store)
        monitor.start()
        monitor.recalibrate()
        monitor.stop()
        XCTAssertEqual(store.loadCount, 0)
        XCTAssertEqual(store.deleteCount, 0)
        XCTAssertNotNil(store.profile)
    }

    /// Opening Settings can report existing face memory without requesting camera access.
    func testStatusRefreshReportsSavedProfileWithoutStartingCapture() throws {
        let store = MemoryStore()
        store.profile = try profile()
        let monitor = LookToSpeakMonitor(isEnabled: { false }, profileStore: store)
        var state: OwnerFaceProfileState?
        monitor.onOwnerProfileChange = { state = $0 }
        monitor.refreshOwnerProfileStatus()
        XCTAssertEqual(state, .enrolled)
        XCTAssertEqual(monitor.state, .disabled)
        XCTAssertFalse(monitor.isCalibrating)
        store.failReads = true
        monitor.refreshOwnerProfileStatus()
        XCTAssertEqual(state, .unavailable)
        XCTAssertNotNil(store.profile)
    }

    /// No template means explicit enrollment is needed before any camera or model startup.
    func testMissingTemplateRequiresEnrollmentWithoutCapturing() {
        let store = MemoryStore()
        let monitor = LookToSpeakMonitor(isEnabled: { true }, profileStore: store)
        monitor.start()
        XCTAssertEqual(monitor.state, .enrollmentRequired)
        XCTAssertFalse(monitor.isCalibrating)
        XCTAssertFalse(monitor.allowsAutomaticStart())
    }

    /// An inaccessible template never falls back to matching any visible person.
    func testStorageFailureClosesAdmissionWithoutCapture() {
        let store = MemoryStore()
        store.failReads = true
        let monitor = LookToSpeakMonitor(isEnabled: { true }, profileStore: store)
        monitor.start()
        XCTAssertEqual(monitor.state, .identityUnavailable)
        XCTAssertFalse(monitor.allowsAutomaticStart())
    }

    /// An older model requires explicit calibration without opening capture or deleting its record.
    func testModelUpgradeRequestsReenrollmentWithoutCaptureOrDeletion() throws {
        let store = MemoryStore()
        store.profile = try profile()
        store.requiresReenrollment = true
        let monitor = LookToSpeakMonitor(isEnabled: { true }, profileStore: store)
        var state: OwnerFaceProfileState?
        monitor.onOwnerProfileChange = { state = $0 }
        monitor.start()
        XCTAssertEqual(state, .requiresReenrollment)
        XCTAssertEqual(monitor.state, .enrollmentRequired)
        XCTAssertFalse(monitor.isCalibrating)
        XCTAssertFalse(monitor.allowsAutomaticStart())
        monitor.refreshOwnerProfileStatus()
        XCTAssertEqual(state, .requiresReenrollment)
        XCTAssertNotNil(store.profile)
        XCTAssertEqual(store.deleteCount, 0)
    }

    /// Deletion succeeds only explicitly; failure preserves the stored record and reports it.
    func testForgetSuccessAndFailureHaveAccurateMetadata() throws {
        let store = MemoryStore()
        store.profile = try profile()
        let monitor = LookToSpeakMonitor(isEnabled: { false }, profileStore: store)
        var state: OwnerFaceProfileState?
        monitor.onOwnerProfileChange = { state = $0 }
        store.failDeletion = true
        monitor.forgetOwner()
        XCTAssertNotNil(store.profile)
        XCTAssertEqual(state, .unavailable)
        store.failDeletion = false
        monitor.forgetOwner()
        XCTAssertNil(store.profile)
        XCTAssertEqual(state, .notEnrolled)
        XCTAssertEqual(store.deleteCount, 2)
    }

    /// New identity statuses render both languages from semantic values without restarting.
    func testIdentityCopyFollowsLanguageSwitches() {
        for state in [LookToSpeakState.enrollmentRequired, .waitingForOwner, .identityUnavailable] {
            let chinese = state.title(english: false)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertNotEqual(chinese, state.title(english: true))
            XCTAssertNotEqual(state.help(english: false), state.help(english: true))
            XCTAssertEqual(chinese, state.title(english: false))
        }
        for state in [OwnerFaceProfileState.notEnrolled, .requiresReenrollment, .enrolled, .unavailable] {
            XCTAssertNotEqual(state.title(english: false), state.title(english: true))
        }
        for failure in [LookToSpeakCalibrationFailure.identityModelUnavailable, .identityStorageUnavailable] {
            XCTAssertNotEqual(failure.help(english: false), failure.help(english: true))
        }
    }
}
