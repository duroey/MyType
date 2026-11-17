import AppKit
import XCTest
@testable import Type4Me

final class CameraCompanionControlsTests: XCTestCase {
    /// The same retained fractional countdown follows live language changes without rounding to two.
    func testFractionalCalibrationBadgeRendersBothLanguages() {
        let badge = CameraCompanionBadge.resolve(calibrationSeconds: 1.5, sessionCount: 2)
        XCTAssertEqual(badge, .quietCalibration(1.5))
        XCTAssertEqual(badge.text(language: .zh), "1.5秒")
        XCTAssertEqual(badge.text(language: .en), "1.5s")
        XCTAssertEqual(badge.text(language: .zh), "1.5秒")
        XCTAssertEqual(badge.accessibilityLabel(language: .zh), "安静校准，还剩 1.5 秒")
        XCTAssertEqual(badge.accessibilityLabel(language: .en), "Quiet calibration: 1.5 seconds remaining")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(0.5).text(language: .en), "0.5s")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(1).text(language: .en), "1s")
    }

    /// Preserves the original countdown priority without inventing unread-message counts.
    func testBadgeUsesQuietCalibrationBeforeWorkingSessions() {
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 4, sessionCount: 2), .quietCalibration(4))
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 0, sessionCount: 2), .sessions(2))
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 0, sessionCount: 0), .none)
        XCTAssertEqual(CameraCompanionBadge.sessions(140).text(language: .en), "99+")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(4).text(language: .zh), "4秒")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(4).text(language: .en), "4s")
    }

    /// Paused sampling explains the wait and completion clears even a stale pause reason.
    func testPausedCalibrationReplacesCountdownOnlyWhileCalibrationIsPending() {
        for reason in [NoiseFloorCalibrationPauseReason.speech, .audioUnavailable] {
            XCTAssertEqual(CameraCompanionBadge.resolve(
                calibrationSeconds: 2, sessionCount: 3, agentEngaged: true,
                calibrationPauseReason: reason
            ), .quietCalibrationPaused(reason))
            XCTAssertEqual(CameraCompanionBadge.resolve(
                calibrationSeconds: 0, sessionCount: 3, calibrationPauseReason: reason
            ), .sessions(3))
        }
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 2, sessionCount: 3),
                       .quietCalibration(2))
    }

    /// Both compact words and detailed pause guidance follow live language selection.
    func testPausedCalibrationBadgeRendersBothLanguages() {
        let speech = CameraCompanionBadge.quietCalibrationPaused(.speech)
        XCTAssertEqual(speech.text(language: .zh), "安静")
        XCTAssertEqual(speech.text(language: .en), "Quiet")
        XCTAssertEqual(speech.text(language: .zh), "安静")
        XCTAssertEqual(speech.accessibilityLabel(language: .zh), "检测到说话，请保持安静以完成校准")
        XCTAssertEqual(speech.accessibilityLabel(language: .en),
                       "Speech detected. Stay quiet to finish calibration.")

        let unavailable = CameraCompanionBadge.quietCalibrationPaused(.audioUnavailable)
        XCTAssertEqual(unavailable.text(language: .zh), "等待")
        XCTAssertEqual(unavailable.text(language: .en), "Wait")
        XCTAssertEqual(unavailable.accessibilityLabel(language: .zh), "正在等待麦克风音频，收到后继续校准")
        XCTAssertEqual(unavailable.accessibilityLabel(language: .en),
                       "Waiting for microphone audio. Calibration will resume when audio arrives.")
    }

    /// Fractional countdowns and pause guidance fit both languages without moving the companion.
    func testCalibrationBadgesFitWithoutMovingTheCompanion() {
        let puppy = NSRect(x: 719, y: 1076.5, width: 36, height: 28)
        let font = NSFont.systemFont(ofSize: CameraCompanionSurfaceLayout.badgeFontSize, weight: .bold)
        let descriptor = (font.fontDescriptor.withDesign(.rounded) ?? font.fontDescriptor).addingAttributes([
            .featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]],
        ])
        let rounded = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        let badges: [CameraCompanionBadge] = [
            .quietCalibration(1.5), .quietCalibration(1), .quietCalibration(0.5),
            .quietCalibrationPaused(.speech), .quietCalibrationPaused(.audioUnavailable),
        ]
        for badge in badges {
            for language in [AppLanguage.zh, .en] {
                let text = NSAttributedString(string: badge.text(language: language), attributes: [.font: rounded])
                XCTAssertLessThanOrEqual(
                    text.size().width + CameraCompanionSurfaceLayout.badgeHorizontalPadding * 2,
                    CameraCompanionSurfaceLayout.statusWidth(for: badge)
                )
            }
            let sized = CameraCompanionSurfaceLayout.panelSize(puppySize: puppy.size, badge: badge)
            let panel = NSRect(x: puppy.maxX - sized.width, y: puppy.minY, width: sized.width, height: sized.height)
            XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: panel, badge: badge), puppy)
        }
    }

    /// Refreshes visible semantics for both product languages without restarting the app.
    func testBadgeDescriptionsFollowTheSuppliedLanguage() {
        for badge in [CameraCompanionBadge.quietCalibration(4), .sessions(2)] {
            let zh = badge.accessibilityLabel(language: .zh)
            let en = badge.accessibilityLabel(language: .en)
            XCTAssertFalse(zh.isEmpty)
            XCTAssertFalse(en.isEmpty)
            XCTAssertNotEqual(zh, en)
            XCTAssertEqual(zh, badge.accessibilityLabel(language: .zh))
        }
        XCTAssertTrue(CameraCompanionBadge.sessions(2).accessibilityLabel(language: .zh).contains("会话"))
        XCTAssertFalse(CameraCompanionBadge.sessions(2).accessibilityLabel(language: .en).contains("unread"))
        XCTAssertTrue(CameraCompanionBadge.sessions(1).accessibilityLabel(language: .en).contains("1 Agent conversation "))
        XCTAssertTrue(CameraCompanionBadge.quietCalibration(1).accessibilityLabel(language: .en).contains("1 second remaining"))
    }

    /// Adding a count must not move the actual gaze target beside the camera.
    func testBadgeLeavesPhysicalPuppyAnchorUnchanged() {
        let puppy = NSRect(x: 719, y: 1076.5, width: 36, height: 28)
        let sized = CameraCompanionSurfaceLayout.panelSize(puppySize: puppy.size, badge: .sessions(2))
        let panel = NSRect(x: puppy.maxX - sized.width, y: puppy.minY, width: sized.width, height: sized.height)
        XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: panel, badge: .sessions(2)), puppy)
        XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: puppy, badge: .none), puppy)
        XCTAssertEqual(sized.height, puppy.height)
    }

    /// An external display's shorter menu strip must also constrain the hosted native view.
    func testExternalMenuHeightIsPreservedByThePuppySurface() throws {
        let screen = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let badge = CameraCompanionBadge.sessions(2)
        let layout = try XCTUnwrap(CameraCompanionGeometry.layout(
            preferredSize: CameraCompanionSurfaceLayout.panelSize(
                puppySize: CameraCompanionPuppyStyle.preferredSize, badge: badge),
            compactSize: CameraCompanionSurfaceLayout.panelSize(
                puppySize: CameraCompanionPuppyStyle.compactSize, badge: badge),
            screenFrame: screen, visibleFrame: NSRect(x: -1920, y: 0, width: 1920, height: 1056),
            safeAreaTop: 0, menuBarHeight: 24, auxiliaryLeftArea: nil, auxiliaryRightArea: nil,
            occupiedMenuFrames: [], backingScale: 2
        ))
        let puppySize = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: layout.frame, badge: badge).size
        XCTAssertEqual(puppySize.height, 23)
        XCTAssertEqual(CameraCompanionSurfaceLayout.panelSize(puppySize: puppySize, badge: badge), layout.frame.size)
    }

    /// Every queue size uses the same display corner instead of the character's position.
    func testQueueUsesTheDisplayTopRightForEveryContentHeight() {
        let layout = AgentInboxPanelLayout()
        let screen = NSRect(x: -1200, y: 100, width: 1200, height: 800)
        for height in [CGFloat(200), 2000, 80] {
            let frame = layout.frame(contentHeight: height, visibleFrame: screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.maxX, screen.maxX - layout.screenInset)
            XCTAssertEqual(frame.maxY, screen.maxY - layout.screenInset)
        }
        let small = NSRect(x: 0, y: 0, width: 320, height: 480)
        XCTAssertTrue(small.contains(layout.frame(contentHeight: 700, visibleFrame: small)))
    }

    /// Explicit puppy clicks reveal or hide the same queue without requesting editor focus.
    @MainActor
    func testSharedToggleIsPersistentNonactivatingAndDoesNotConsumeMessages() {
        let store = AgentInboxStore()
        let item = fixture()
        store.apply(.init(session: item.session, status: item.status,
                          pendingRequests: item.pendingRequests, completionID: "unread-turn"))
        let originalItems = store.items
        XCTAssertEqual(originalItems.count, 1)
        XCTAssertEqual(originalItems.first?.isUnread, true)
        var reasons: [AgentInboxPresentation] = []
        var closes = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { reasons.append($0) }, dismiss: { closes += 1 }
        )
        controller.toggle()
        XCTAssertEqual(reasons, [.companionRequested])
        XCTAssertEqual(controller.presentation, .companionRequested)
        XCTAssertFalse(AgentInboxPresentation.companionRequested.requestsKeyboardFocus)
        XCTAssertFalse(AgentInboxPresentation.companionRequested.shouldHideWhenQuiet(items: []))
        XCTAssertEqual(store.items, originalItems)
        controller.toggle()
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(store.items, originalItems)
    }

    /// The toggle closes a queue opened from the status menu instead of opening another panel.
    @MainActor
    func testToggleClosesTheSameQueueOpenedFromTheStatusMenu() {
        let store = AgentInboxStore()
        var reasons: [AgentInboxPresentation] = []
        var closes = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { reasons.append($0) }, dismiss: { closes += 1 }
        )
        controller.show()
        XCTAssertEqual(controller.presentation, .userRequested)
        controller.toggle()
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(reasons, [.userRequested])
        XCTAssertEqual(closes, 1)
        controller.toggle()
        XCTAssertEqual(controller.presentation, .companionRequested)
        controller.show()
        XCTAssertEqual(controller.presentation, .userRequested)
        XCTAssertEqual(reasons, [.userRequested, .companionRequested, .userRequested])
    }

    /// Clicking an automatic hint keeps it explicitly open without consuming its messages.
    @MainActor
    func testTogglePromotesAutomaticHintsToPersistentManualPresentation() {
        for reason in [AgentInboxPresentation.taskCompleted, .needsResponse] {
            let store = AgentInboxStore()
            let item = fixture()
            store.apply(.init(session: item.session, status: item.status,
                              pendingRequests: item.pendingRequests, completionID: "unread-turn"))
            let originalItems = store.items
            XCTAssertEqual(originalItems.count, 1)
            XCTAssertEqual(originalItems.first?.isUnread, true)
            var reasons: [AgentInboxPresentation] = []
            var closes = 0
            let controller = AgentInboxPanelController(
                storeProvider: { store }, present: { reasons.append($0) }, dismiss: { closes += 1 }
            )
            if reason == .taskCompleted { controller.showCompletion(item) } else { controller.showRequest(item) }
            XCTAssertEqual(controller.presentation, reason)
            controller.toggle()
            XCTAssertEqual(reasons, [reason, .companionRequested])
            XCTAssertEqual(controller.presentation, .companionRequested)
            XCTAssertEqual(controller.presentation?.requestsKeyboardFocus, false)
            XCTAssertEqual(controller.presentation?.shouldHideWhenQuiet(items: []), false)
            XCTAssertEqual(closes, 0)
            controller.showCompletion(item)
            XCTAssertEqual(controller.presentation, .companionRequested)
            XCTAssertEqual(store.items, originalItems)
            controller.close()
            XCTAssertEqual(store.items, originalItems)
        }
    }

    /// Builds an unread completion with an unanswered request for queue-state assertions.
    ///
    /// Returns:
    ///   A provider-qualified item whose pending input must survive showing or hiding the queue.
    private func fixture() -> AgentInboxItem {
        let session = AgentSessionDescriptor(
            sessionID: "12345678-1234-1234-1234-123456789abc", application: .codex,
            title: "Queue fixture", workspacePath: "/fixture/unused", updatedAt: 100,
            matchTexts: [], openCapability: .codexDeepLink
        )
        return AgentInboxItem(
            session: session, status: .completed,
            pendingRequests: [.init(id: "input", kind: .input, text: "Reply")],
            preview: "Original update", updatedAt: Date(timeIntervalSince1970: 100), isUnread: true
        )
    }
}
