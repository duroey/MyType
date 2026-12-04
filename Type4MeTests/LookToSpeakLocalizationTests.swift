import AppKit
import XCTest
@testable import Type4Me

@MainActor
final class LookToSpeakLocalizationTests: XCTestCase {
    func testCameraStandbySettingFollowsLanguageChanges() {
        let languages: [AppLanguage] = [.zh, .en, .zh]
        XCTAssertEqual(languages.map { LookToSpeakSettings.standbyTitle(english: $0 == .en) },
                       ["提前开启摄像头和麦克风", "Keep the camera and microphone ready", "提前开启摄像头和麦克风"])
        let help = languages.map { LookToSpeakSettings.standbyHelp(english: $0 == .en) }
        XCTAssertTrue(help[0].contains("你看着屏幕、声音够响"))
        XCTAssertTrue(help[1].contains("you look at the screen and the sound is loud enough"))
        XCTAssertEqual(help[2], help[0])
        for state in [LookToSpeakState.disabled, .attentive] {
            let hints = languages.map { state.help(english: $0 == .en) }
            XCTAssertTrue(hints[0].contains("声音够响"))
            XCTAssertTrue(hints[1].contains("enough sound") || hints[1].contains("loud enough"))
            XCTAssertEqual(hints[2], hints[0])
        }
    }

    /// Verifies the visible waiting guidance changes language without replacing state.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Exercises the same protocol dispatch used by the floating bar.
    func testWaitingMessageFollowsLanguageChangesWithoutChangingAttentionState() {
        let state = makeState()
        state.barPhase = .focusWaiting
        let barState: any FloatingBarState = state
        let examples: [(state: LookToSpeakState, chinese: String, english: String)] = [
            (.attentive, "已确认注视", "Gaze confirmed"),
            (.waitingForAttention, "看向屏幕，等 ✓ 亮起", "Look at the screen and wait for ✓"),
            (.permissionDenied, "需要摄像头权限", "Camera permission required"),
            (.cameraUnavailable, "摄像头不可用", "Camera unavailable"),
        ]

        for example in examples {
            state.lookToSpeakState = example.state
            XCTAssertEqual(barState.lookToSpeakWaitingMessage(for: .zh), example.chinese)
            XCTAssertEqual(barState.lookToSpeakWaitingMessage(for: .en), example.english)
            XCTAssertEqual(barState.lookToSpeakWaitingMessage(for: .zh), example.chinese)
            XCTAssertEqual(state.lookToSpeakState, example.state)
            XCTAssertEqual(state.barPhase, .focusWaiting)
        }
    }

    /// Verifies preparation guidance follows language changes until admission is claimed.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Separates the pending-start flag from camera readiness state.
    func testPreparationGuidanceFollowsLanguageAndReturnsToListeningAfterClaim() {
        let state = makeState()
        state.barPhase = .preparing
        state.lookToSpeakState = .attentive
        state.isLookToSpeakStartPending = true
        let barState: any FloatingBarState = state

        XCTAssertTrue(barState.needsLookToSpeakPreparationGuidance)
        XCTAssertEqual(barState.recordingPlaceholder(for: .zh), "正在准备，请继续面向屏幕")
        XCTAssertEqual(barState.recordingPlaceholder(for: .en), "Preparing, keep facing the screen")
        XCTAssertEqual(barState.recordingPlaceholder(for: .zh), "正在准备，请继续面向屏幕")
        XCTAssertTrue(state.isLookToSpeakStartPending)
        XCTAssertEqual(state.lookToSpeakState, .attentive)

        state.isLookToSpeakStartPending = false
        state.lookToSpeakState = .calibrating
        XCTAssertFalse(barState.needsLookToSpeakPreparationGuidance)
        XCTAssertEqual(barState.recordingPlaceholder(for: .zh), "倾听中")
        XCTAssertEqual(barState.recordingPlaceholder(for: .en), "Listening")
    }

    /// Verifies ordinary starts and later phases keep their existing prompts.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. A stale flag cannot change recording, waiting, or feedback copy.
    func testPreparationGuidanceIsLimitedToPendingPreparation() {
        let state = makeState()
        state.lookToSpeakState = .calibrating
        state.barPhase = .preparing
        XCTAssertFalse(state.needsLookToSpeakPreparationGuidance)
        XCTAssertEqual(state.recordingPlaceholder(for: .en), "Listening")

        state.activityKind = .revise
        XCTAssertEqual(state.recordingPlaceholder(for: .zh), "说说你想怎么改")
        XCTAssertEqual(state.recordingPlaceholder(for: .en), "Say how to revise")
        state.activityKind = .standard

        for phase in [FloatingBarPhase.focusWaiting, .recording, .processing, .recovering, .done, .error, .hidden] {
            state.barPhase = phase
            state.isLookToSpeakStartPending = true
            XCTAssertFalse(state.needsLookToSpeakPreparationGuidance)
            XCTAssertEqual(state.recordingPlaceholder(for: .zh), "倾听中")
            XCTAssertEqual(state.recordingPlaceholder(for: .en), "Listening")
        }
    }

    /// Verifies the compact preparation title fits both supported languages.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Checks text measurement without showing a panel or touching hardware.
    func testCompactPreparationWidthFitsChineseAndEnglishGuidance() {
        let state = makeState()
        state.barPhase = .preparing
        state.isLookToSpeakStartPending = true
        let font = NSFont.systemFont(ofSize: TF.compactTranscriptFontSize, weight: .medium)

        for language in AppLanguage.allCases {
            let message = state.recordingPlaceholder(for: language)
            let width = compactLookToSpeakPreparationWidth(for: message)
            let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width)
            XCTAssertGreaterThanOrEqual(width, textWidth + 2 * TF.compactTranscriptHorizontalInset)
            XCTAssertGreaterThanOrEqual(width, TF.compactIndicatorWidth)
            XCTAssertLessThanOrEqual(width, TF.compactStatusMaxWidth)
        }
    }

    /// Verifies readiness transitions have usable guidance in both supported languages.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Requires localized status and help for every semantic state.
    func testEveryAttentionStateHasChineseAndEnglishGuidance() {
        for state in attentionStates {
            XCTAssertFalse(state.title(english: false).isEmpty)
            XCTAssertFalse(state.title(english: true).isEmpty)
            XCTAssertNotEqual(state.title(english: false), state.title(english: true))
            XCTAssertFalse(state.help(english: false).isEmpty)
            XCTAssertFalse(state.help(english: true).isEmpty)
            XCTAssertNotEqual(state.help(english: false), state.help(english: true))
        }
    }

    /// Verifies language changes produce a fitting compact panel without showing it.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Checks the shared measurement used before and after panel updates.
    func testWaitingLayoutFitsBothLanguagesForEveryAttentionState() {
        let state = makeState()
        let font = NSFont.systemFont(ofSize: TF.compactTranscriptFontSize, weight: .medium)
        let chromeWidth = FocusWaitingDot.size + TF.recordingControlGap + 2 * TF.compactTranscriptHorizontalInset

        for attentionState in attentionStates {
            state.lookToSpeakState = attentionState
            for language in AppLanguage.allCases {
                let message = state.lookToSpeakWaitingMessage(for: language)
                let layout = FloatingBarPanelLayout.lookToSpeakWaiting(message: message)
                let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width)

                XCTAssertGreaterThanOrEqual(layout.contentSize.width, textWidth + chromeWidth)
                XCTAssertLessThanOrEqual(layout.contentSize.width, TF.compactStatusMaxWidth)
                XCTAssertEqual(layout.contentSize.height, TF.compactIndicatorHeight)
                XCTAssertEqual(layout.capsuleSize, layout.contentSize)
                XCTAssertTrue(layout.hasVisibleContent)
            }
        }
    }

    private var attentionStates: [LookToSpeakState] {
        [
            .disabled, .requestingPermission, .permissionDenied, .cameraUnavailable,
            .calibrating, .waitingForFace, .waitingForAttention, .attentive, .analysisUnavailable,
        ]
    }

    /// Creates isolated state without loading user modes or opening hardware.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   App state with isolated preferences and no panel or audio callbacks.
    private func makeState() -> AppState {
        let suiteName = "Type4MeTests.LookToSpeakLocalization.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let modesURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("look-to-speak-localization-\(UUID().uuidString).json")
        return AppState(modeStorage: ModeStorage(fileURL: modesURL, userDefaults: defaults), userDefaults: defaults)
    }
}
