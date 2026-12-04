import XCTest
@testable import Type4Me

final class InputReadinessReportTests: XCTestCase {
    /// An Accessibility grant alone cannot be presented as working keyboard delivery.
    func testKeyboardPostingIsCheckedSeparatelyFromAccessibility() {
        let environment = environment(postEvents: false)
        XCTAssertEqual(
            InputReadinessReport.summary(environment: environment, language: .zh),
            "键盘输入尚未就绪，请重新启动 MyType"
        )
        XCTAssertEqual(
            InputReadinessReport.summary(environment: environment, language: .en),
            "Keyboard input is not ready. Relaunch MyType"
        )
    }

    /// Stale attentive frames must not say to speak while the ambient gate is learning.
    func testAmbientCalibrationNeverReportsReady() {
        let environment = environment(lookState: .attentive, calibrationSeconds: 1.5)
        for language in AppLanguage.allCases {
            XCTAssertEqual(
                InputReadinessReport.summary(environment: environment, language: language),
                InputReadinessReport.monitoringMessage(.calibratingAmbient, language: language)
            )
            XCTAssertNotEqual(
                InputReadinessReport.summary(environment: environment, language: language),
                LookToSpeakState.attentive.title(english: language == .en)
            )
        }
    }

    /// A disabled listener cannot inherit a previous camera-ready prompt.
    func testDisabledMonitoringOverridesStaleVisualState() {
        let environment = environment(automaticFocus: false, lookState: .attentive)
        XCTAssertEqual(
            InputReadinessReport.summary(environment: environment, language: .zh),
            "自动聚焦已关闭"
        )
    }

    /// Manual typing still needs keyboard-posting access when automatic dictation is off.
    func testDisabledAutomaticListeningDoesNotHideManualTypingPermissionFailure() {
        let environment = environment(postEvents: false, automaticFocus: false)
        XCTAssertEqual(
            InputReadinessReport.summary(environment: environment, language: .zh),
            "键盘输入尚未就绪，请重新启动 MyType"
        )
    }

    /// Camera and model failures remain distinct from merely waiting for the user to speak.
    func testVisualFailuresRemainSpecificInBothLanguages() {
        for state in [LookToSpeakState.waitingForFace, .speakerUnavailable, .analysisUnavailable, .cameraUnavailable, .calibrating] {
            let environment = environment(lookState: state)
            for language in AppLanguage.allCases {
                XCTAssertEqual(
                    InputReadinessReport.summary(environment: environment, language: language),
                    state.title(english: language == .en)
                )
            }
        }
        XCTAssertEqual(
            InputReadinessReport.summary(environment: environment(cameraAuthorized: false), language: .zh),
            "注视启动需要摄像头权限"
        )
    }

    /// A pause or active recording must take precedence over a stale failed visual state.
    func testCaptureLifecycleStateOverridesStaleCameraFailure() {
        for status in [FocusWakeupDiagnosticStatus.recording, .manualPaused, .releasingAudio, .audioFailed] {
            let environment = environment(lookState: .cameraUnavailable, monitoringStatus: status)
            XCTAssertEqual(
                InputReadinessReport.summary(environment: environment, language: .zh),
                InputReadinessReport.monitoringMessage(status, language: .zh)
            )
        }
    }

    /// Persistent diagnostics render each fixed state again for the newly selected language.
    func testAllMonitoringAndDeliveryMessagesAreBilingual() {
        XCTAssertEqual(InputReadinessReport.monitoringMessage(.waitingForSpeaker, language: .zh), "已确认注视，等待声音达到起录响度")
        XCTAssertEqual(InputReadinessReport.monitoringMessage(.waitingForSpeaker, language: .en), "Gaze confirmed. Waiting for sound above the start threshold.")
        let statuses: [FocusWakeupDiagnosticStatus] = [
            .disabled, .waitingForAccessibility, .waitingForMicrophone, .noEditableFocus,
            .manualPaused, .releasingAudio, .audioFailed, .startingAudio,
            .calibratingAmbient, .cameraUnavailable, .waitingForAttention, .waitingForSpeaker,
            .ready, .recording,
        ]
        for status in statuses {
            let chinese = InputReadinessReport.monitoringMessage(status, language: .zh)
            let english = InputReadinessReport.monitoringMessage(status, language: .en)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
        }
        let reasons: [InputDeliveryDiagnostics.DeliveryReason] = [
            .success, .missingAX, .postEventNotReady, .noFocus, .unsupported, .secureInput,
            .targetChanged, .contextChanged, .partiallyDispatched, .uncertainDispatch,
            .clipboardChanged, .clipboardWriteFailed, .clipboardBackupUnavailable, .configurationInvalid, .notDispatched,
        ]
        for reason in reasons {
            XCTAssertNotEqual(
                InputReadinessReport.deliveryMessage(reason, language: .zh),
                InputReadinessReport.deliveryMessage(reason, language: .en)
            )
        }
        XCTAssertEqual(InputReadinessReport.deliveryMessage(.success, language: .zh), "已发送文字")
    }

    /// Location diagnosis retains a category, never an absolute path or account name.
    func testInstallationPathIsReducedToAFixedCategory() {
        let home = URL(fileURLWithPath: "/Users/private-test-account", isDirectory: true)
        let fixtures: [(String, InputReadinessReport.InstallationLocation)] = [
            ("/Applications/MyType.app", .applications),
            ("/Users/private-test-account/Applications/MyType.app", .userApplications),
            ("/private/var/folders/private/AppTranslocation/random/d/MyType.app", .temporary),
            ("/Volumes/MyType/MyType.app", .temporary),
            ("/Applications-other/MyType.app", .other),
            ("/Users/private-test-account/Downloads/MyType.app", .other),
        ]
        for (path, category) in fixtures {
            XCTAssertEqual(
                InputReadinessReport.installationLocation(applicationURL: URL(fileURLWithPath: path), homeURL: home),
                category
            )
        }
    }

    /// The copied report includes bounded failure metadata without editor content or paths.
    func testReportUsesOnlyApprovedMetadata() {
        let diagnostics = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        diagnostics.recordExternalFocus(
            bundleIdentifier: "com.test.editor", proof: .system, role: .textArea,
            isEditable: true, isSecure: false
        )
        diagnostics.recordDelivery(reason: .postEventNotReady)
        let report = InputReadinessReport.text(environment: environment(), diagnostics: diagnostics.snapshot())
        for expected in [
            "version=2.10.0 build=test", "installation=applications", "credentialStorage=privateLocalFile",
            "lastExternalApp=com.test.editor", "role=AXTextArea", "lastDelivery=postEventNotReady",
        ] {
            XCTAssertTrue(report.contains(expected))
        }
        for excluded in ["/Users/", "/Applications/", "AXValue", "AXTitle", "apiKey", "recordedAt"] {
            XCTAssertFalse(report.contains(excluded))
        }
        XCTAssertLessThan(report.utf8.count, 2_000)
    }

    /// Lookup metadata belongs to the failed delivery even after settings reports no current focus.
    func testReportRetainsDeliveryLookupSeparatelyFromTheCurrentStage() {
        let store = InputDeliveryDiagnostics(ownBundleIdentifier: "com.test.mytype")
        store.recordDelivery(reason: .noFocus, focusLookup: .init(
            source: .descendant, failure: .budgetExceeded, activation: .enabled, hasElement: false
        ))
        let report = InputReadinessReport.text(
            environment: environment(monitoringStatus: .noEditableFocus), diagnostics: store.snapshot()
        )
        for expected in [
            "automaticStage=noEditableFocus", "lastDelivery=noFocus",
            "deliveryFocusSource=descendant focusElement=false",
            "deliveryFocusFailure=budgetExceeded manualAccessibility=enabled",
        ] { XCTAssertTrue(report.contains(expected)) }
        XCTAssertLessThan(report.utf8.count, 2_000)
    }

    /// Builds deterministic status fixtures without camera, microphone or system permission calls.
    ///
    /// Args:
    ///   postEvents: Whether keyboard posting is ready in the fixture.
    ///   automaticFocus: Whether automatic dictation is enabled.
    ///   lookState: Fixed visual state, without captured frames.
    ///   cameraAuthorized: Whether the camera prerequisite is granted.
    ///   monitoringStatus: Fixed automatic-listening state.
    ///   calibrationSeconds: Remaining ambient learning time.
    /// Returns:
    ///   A pure environment value for report rendering.
    private func environment(
        postEvents: Bool = true,
        automaticFocus: Bool = true,
        lookState: LookToSpeakState = .attentive,
        cameraAuthorized: Bool = true,
        monitoringStatus: FocusWakeupDiagnosticStatus = .waitingForSpeaker,
        calibrationSeconds: TimeInterval = 0
    ) -> InputReadinessReport.Environment {
        .init(
            version: "2.10.0", build: "test", operatingSystem: "macOS test",
            installationLocation: .applications,
            permissions: .init(microphoneGranted: true, accessibilityGranted: true, speechGranted: true, canPostEvents: postEvents),
            eventMonitorState: "running", automaticFocusEnabled: automaticFocus,
            lookEnabled: true, lookState: lookState, cameraAuthorized: cameraAuthorized,
            monitoringStatus: monitoringStatus, calibrationSeconds: calibrationSeconds,
            usesLocalCredentials: true
        )
    }
}
