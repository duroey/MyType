import XCTest
@testable import Type4Me

@MainActor
final class AutomaticRecordingModeTests: XCTestCase {
    /// Leaves an absent manual preference absent after an automatic utterance.
    func testAutomaticModeDoesNotCreateAPersistedManualSelection() throws {
        try withAppState { state, defaults, _ in
            XCTAssertNil(defaults.string(forKey: ModeSelectionPreference.storageKey))
            XCTAssertEqual(state.currentMode.id, ProcessingMode.directId)

            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .processing
            state.barPhase = .done

            XCTAssertEqual(state.currentMode.id, ProcessingMode.directId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertNil(defaults.string(forKey: ModeSelectionPreference.storageKey))
        }
    }

    /// Keeps an automatic Agent destination visible until this utterance finishes.
    func testAgentModeRestoresManualModeAndPreferenceAfterProcessing() throws {
        try withAppState { state, defaults, storage in
            state.selectModeForRecording(.direct)

            state.beginAutomaticRecordingMode(.agentRouterMode)
            let activePhases: [FloatingBarPhase] = [.preparing, .recording, .processing, .recovering]
            for phase in activePhases {
                state.barPhase = phase
                XCTAssertEqual(state.currentMode.id, ProcessingMode.agentRouterModeId)
                XCTAssertEqual(state.automaticRecordingMode?.id, ProcessingMode.agentRouterModeId)
                XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.directId.uuidString)
            }

            state.barPhase = .done

            XCTAssertEqual(state.currentMode.id, ProcessingMode.directId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.directId.uuidString)
            let reloaded = AppState(modeStorage: storage, userDefaults: defaults)
            XCTAssertEqual(reloaded.currentMode.id, ProcessingMode.directId)
        }
    }

    /// Restores the manual mode when a queued automatic start is cancelled.
    func testCancellationWhilePreparingRestoresManualMode() throws {
        try withAppState { state, defaults, _ in
            state.selectModeForRecording(.intelliSense)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .preparing

            state.stopRecording()

            XCTAssertEqual(state.barPhase, .hidden)
            XCTAssertEqual(state.currentMode.id, ProcessingMode.intelliSenseId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.intelliSenseId.uuidString)
        }
    }

    /// Restores the manual mode when an automatic start fails.
    func testStartupFailureRestoresManualMode() throws {
        try withAppState { state, defaults, _ in
            state.selectModeForRecording(.direct)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .preparing

            state.showError("Automatic start failed")

            XCTAssertEqual(state.barPhase, .error)
            XCTAssertEqual(state.currentMode.id, ProcessingMode.directId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.directId.uuidString)
        }
    }

    /// Releases the automatic destination after a false start returns to waiting.
    func testFalseStartRestoresManualModeWhileWaiting() throws {
        try withAppState { state, _, _ in
            state.selectModeForRecording(.intelliSense)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .recording

            state.showFocusWaiting()

            XCTAssertEqual(state.barPhase, .focusWaiting)
            XCTAssertEqual(state.currentMode.id, ProcessingMode.intelliSenseId)
            XCTAssertNil(state.automaticRecordingMode)
        }
    }

    /// Gives an explicit mode selection priority over an earlier automatic mode.
    func testManualSelectionCannotBeRevertedByLaterTerminalPhases() throws {
        try withAppState { state, defaults, storage in
            state.selectModeForRecording(.direct)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .processing

            state.selectModeForRecording(.intelliSense)
            state.barPhase = .done
            state.barPhase = .hidden

            XCTAssertEqual(state.currentMode.id, ProcessingMode.intelliSenseId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.intelliSenseId.uuidString)
            let reloaded = AppState(modeStorage: storage, userDefaults: defaults)
            XCTAssertEqual(reloaded.currentMode.id, ProcessingMode.intelliSenseId)
        }
    }

    /// Keeps the original manual selection across overlapping automatic processing.
    func testConsecutiveAutomaticStartsDoNotSavePreviousAutomaticMode() throws {
        try withAppState { state, defaults, _ in
            state.selectModeForRecording(.intelliSense)
            state.beginAutomaticRecordingMode(.formalWriting)
            state.barPhase = .processing

            state.beginAutomaticRecordingMode(.direct)
            state.barPhase = .preparing
            XCTAssertEqual(state.currentMode.id, ProcessingMode.directId)
            XCTAssertEqual(state.automaticRecordingMode?.id, ProcessingMode.directId)
            state.barPhase = .recording
            state.barPhase = .processing
            state.barPhase = .done

            XCTAssertEqual(state.currentMode.id, ProcessingMode.intelliSenseId)
            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), ProcessingMode.intelliSenseId.uuidString)
        }
    }

    /// Captures a new manual selection for the next automatic utterance.
    func testNewAutomaticUtteranceRestoresTheLatestManualSelection() throws {
        try withAppState { state, _, _ in
            state.selectModeForRecording(.direct)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .done
            state.selectModeForRecording(.intelliSense)

            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .processing
            state.cancel()

            XCTAssertEqual(state.currentMode.id, ProcessingMode.intelliSenseId)
            XCTAssertNil(state.automaticRecordingMode)
        }
    }

    /// A mode deleted during automatic processing must not be revived on completion.
    func testDeletedManualModeFallsBackToAnAvailableSelection() throws {
        try withAppState { state, defaults, _ in
            let custom = ProcessingMode(id: UUID(), name: "Original manual", prompt: "Test", isBuiltin: false)
            state.availableModes.append(custom)
            state.selectModeForRecording(custom)
            state.beginAutomaticRecordingMode(.agentRouterMode)
            state.barPhase = .processing
            state.availableModes.removeAll { $0.id == custom.id }

            state.barPhase = .done

            XCTAssertNil(state.automaticRecordingMode)
            XCTAssertNotEqual(state.currentMode.id, custom.id)
            XCTAssertTrue(state.availableModes.contains(where: { $0.id == state.currentMode.id }))
            XCTAssertEqual(defaults.string(forKey: ModeSelectionPreference.storageKey), custom.id.uuidString)
        }
    }

    /// Runs state assertions without reading or changing the user's mode preferences.
    ///
    /// Args:
    ///   body: Assertions using isolated state, preferences, and mode storage.
    ///
    /// Throws:
    ///   An error if the temporary mode fixture cannot be saved or the body throws.
    private func withAppState(
        _ body: (AppState, UserDefaults, ModeStorage) throws -> Void
    ) throws {
        let suiteName = "Type4MeTests.AutomaticRecordingMode.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("type4me-automatic-mode-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let storage = ModeStorage(fileURL: fileURL, userDefaults: defaults)
        try storage.save(ProcessingMode.defaults)
        let state = AppState(modeStorage: storage, userDefaults: defaults)
        try body(state, defaults, storage)
    }
}
