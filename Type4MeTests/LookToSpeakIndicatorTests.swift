import AppKit
import XCTest
@testable import Type4Me

final class LookToSpeakIndicatorTests: XCTestCase {
    /// Keeps the enabled feature discoverable before attention is acquired.
    func testStandbyAndWaitingRetainAVisibleStatusSurface() {
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: .disabled, preparing: false), .standby)
        for state in [LookToSpeakState.waitingForFace, .waitingForAttention] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false), .waiting)
        }
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: .attentive, preparing: false), .ready)
    }

    /// Prevents stale camera readiness from claiming an unfinished audio start.
    func testPendingPreparationOverridesEveryVisualState() {
        let states: [LookToSpeakState] = [
            .disabled, .requestingPermission, .permissionDenied, .cameraUnavailable,
            .calibrating, .waitingForFace, .waitingForAttention, .attentive, .analysisUnavailable,
        ]
        for state in states {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: true), .preparing)
        }
    }

    /// Keeps an intentionally paused input feature visible without claiming readiness.
    func testPausedFocusNeverReportsCameraReadiness() {
        let states: [LookToSpeakState] = [.disabled, .waitingForAttention, .attentive, .permissionDenied]
        for state in states {
            XCTAssertEqual(
                LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false, paused: true),
                .paused
            )
        }
    }

    /// Requires both languages for visible guidance and screen-reader-only states.
    func testNoticeAndAccessibleCopyChangesWithTheSuppliedLanguage() {
        let notices: [LookToSpeakIndicatorNotice] = [
            .cameraPermission, .permissionDenied, .cameraUnavailable, .calibration, .analysisUnavailable,
        ]
        for notice in notices {
            XCTAssertFalse(notice.message(language: .zh).isEmpty)
            XCTAssertFalse(notice.message(language: .en).isEmpty)
            XCTAssertNotEqual(notice.message(language: .zh), notice.message(language: .en))
        }
        let presentations: [LookToSpeakIndicatorPresentation] = [.standby, .paused, .waiting, .preparing, .ready] + notices.map { .notice($0) }
        for presentation in presentations {
            let chinese = presentation.accessibilityLabel(language: .zh)
            let english = presentation.accessibilityLabel(language: .en)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
            XCTAssertEqual(chinese, presentation.accessibilityLabel(language: .zh))
        }
    }

    /// Protects the notch even when fullscreen or auto-hide expands visibleFrame.
    func testNotchedScreenFrameStaysBelowBothSystemChromeBoundaries() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = NSRect(x: 0, y: 40, width: 1512, height: 942)
        let frame = LookToSpeakIndicatorGeometry.frame(
            size: NSSize(width: 72, height: 18), screenFrame: screen, visibleFrame: visible,
            safeAreaTop: 38, menuBarHeight: 24, anchorX: 756, backingScale: 2
        )
        XCTAssertLessThan(frame.maxY, screen.maxY - 38)
        XCTAssertLessThan(frame.maxY, screen.maxY - 24)
        XCTAssertLessThan(frame.maxY, visible.maxY)
        XCTAssertEqual(frame.midX, 756)
        XCTAssertEqual(frame.minY * 2, (frame.minY * 2).rounded())
    }

    /// Preserves the menu bar clearance on a plain external display at negative X.
    func testNonNotchedExternalDisplayUsesItsOwnCenterAndMenuClearance() {
        let screen = NSRect(x: -1920, y: -100, width: 1920, height: 1080)
        let frame = LookToSpeakIndicatorGeometry.frame(
            size: NSSize(width: 72, height: 18), screenFrame: screen, visibleFrame: screen,
            safeAreaTop: 0, menuBarHeight: 24, backingScale: 1
        )
        XCTAssertEqual(frame.midX, screen.midX)
        XCTAssertLessThan(frame.maxY, screen.maxY - 24)
        XCTAssertTrue(screen.contains(frame))
    }

    /// Bounds a temporary notice to the available horizontal display area.
    func testNarrowVisibleFrameClampsThePanelWithinItsScreen() {
        let screen = NSRect(x: 1200, y: 0, width: 240, height: 800)
        let visible = NSRect(x: 1220, y: 0, width: 200, height: 776)
        let frame = LookToSpeakIndicatorGeometry.frame(
            size: NSSize(width: 360, height: 49), screenFrame: screen, visibleFrame: visible,
            safeAreaTop: 0, menuBarHeight: 24, anchorX: 1430, backingScale: 2
        )
        XCTAssertGreaterThanOrEqual(frame.minX, visible.minX)
        XCTAssertLessThanOrEqual(frame.maxX, visible.maxX)
    }
}
