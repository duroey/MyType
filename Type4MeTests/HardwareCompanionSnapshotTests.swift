import XCTest
@testable import Type4Me

final class HardwareCompanionSnapshotTests: XCTestCase {
    /// Existing firmware receives whole-second upper bounds without a premature zero badge.
    func testFractionalCalibrationPreservesVersionOneCountdownUnits() {
        for (seconds, expected) in [(1.5, UInt16(2)), (1.0, 1), (0.5, 1), (0.0, 0)] {
            let snapshot = HardwareCompanionSnapshot(
                presentation: .preparing, badge: .quietCalibration(seconds), language: .zh, reduceMotion: false
            )
            XCTAssertEqual(snapshot.badgeValue, expected)
            XCTAssertEqual(snapshot.featureReport(enabled: true, stateRevision: 1, heartbeatSequence: 1)[3], 1)
        }
    }

    /// Freezes the cross-device byte contract, including the nonzero report identifier.
    func testFeatureReportMatchesTheVersionOneGoldenBytes() {
        let snapshot = HardwareCompanionSnapshot(
            presentation: .listening, badge: .agent(300), language: .zh, reduceMotion: true
        )
        let report = snapshot.featureReport(
            enabled: true, stateRevision: 0x12345678, heartbeatSequence: 0x9ABCDEF0
        )
        XCTAssertEqual(report.count, 64)
        XCTAssertEqual(Array(report.prefix(19)), [
            1, 0x4D, 0x54, 1, 7, 0, 5, 3,
            0x78, 0x56, 0x34, 0x12, 0xF0, 0xDE, 0xBC, 0x9A, 0x2C, 0x01, 1,
        ])
        XCTAssertTrue(report.dropFirst(19).allSatisfy { $0 == 0 })
    }

    /// Disabling the bridge cannot leave a recording expression or badge on the board.
    func testDisabledReportClearsAllActiveFeedback() {
        let snapshot = HardwareCompanionSnapshot(
            presentation: .notice(.identityUnavailable), badge: .agent(10), language: .en, reduceMotion: false
        )
        let report = snapshot.featureReport(enabled: false, stateRevision: 8, heartbeatSequence: 12)
        XCTAssertEqual(Array(report[4...7]), [0, 0, 0, 0])
        XCTAssertEqual(Array(report[16...18]), [0, 0, 0])
        let listening = HardwareCompanionSnapshot(
            presentation: .listening, badge: .quietCalibration(5), language: .zh, reduceMotion: true
        ).featureReport(enabled: false, stateRevision: 9, heartbeatSequence: 13)
        XCTAssertEqual(Array(listening[4...7]), [0, 0, 0, 2])
        XCTAssertEqual(Array(listening[16...18]), [0, 0, 1])
    }

    /// Keeps every desktop expression available even if Mac placement hides the character.
    func testAllDesktopPosesHaveStableWireCodes() {
        let cases: [(LookToSpeakIndicatorPresentation, UInt8)] = [
            (.hidden, 0), (.minimal, 1), (.standby, 2), (.paused, 3), (.waiting, 4),
            (.preparing, 5), (.ready, 6), (.listening, 7), (.thinking, 8),
            (.notice(.cameraPermission), 9),
        ]
        for (presentation, expected) in cases {
            let snapshot = HardwareCompanionSnapshot(
                presentation: presentation, badge: .none, language: .en, reduceMotion: false
            )
            XCTAssertEqual(snapshot.pose.rawValue, expected, "\(presentation)")
            if expected != 9 { XCTAssertEqual(snapshot.notice, .none) }
        }
        XCTAssertEqual(cases.count, HardwareCompanionSnapshot.Pose.allCases.count)
        XCTAssertNil(HardwareCompanionSnapshot.Pose(rawValue: 10))
        XCTAssertNil(HardwareCompanionSnapshot.Pose(rawValue: UInt8.max))
    }

    /// Preserves actionable reasons instead of collapsing every notice to one generic state.
    func testAllNoticesHaveStableWireCodes() {
        let cases: [(LookToSpeakIndicatorNotice, UInt8)] = [
            (.cameraPermission, 1), (.permissionDenied, 2), (.cameraUnavailable, 3),
            (.calibration, 4), (.analysisUnavailable, 5), (.speakerUnavailable, 6),
            (.enrollmentRequired, 7), (.identityUnavailable, 8),
        ]
        for (notice, expected) in cases {
            let snapshot = HardwareCompanionSnapshot(
                presentation: .notice(notice), badge: .none, language: .en, reduceMotion: false
            )
            XCTAssertEqual(snapshot.pose, .notice)
            XCTAssertEqual(snapshot.notice.rawValue, expected)
        }
        XCTAssertEqual(cases.count + 1, HardwareCompanionSnapshot.Notice.allCases.count)
        XCTAssertNil(HardwareCompanionSnapshot.Notice(rawValue: 9))
    }

    /// Clamps corrupt or oversized counts without losing the badge's semantic identity.
    func testBadgeCountsAreBoundedAndPausedReasonsRemainDistinct() {
        let cases: [(CameraCompanionBadge, UInt8, UInt16)] = [
            (.none, 0, 0), (.quietCalibration(37), 1, 37),
            (.quietCalibration(Double(Int.min)), 1, 0), (.quietCalibration(Double(Int.max)), 1, UInt16.max),
            (.quietCalibrationPaused(.speech), 2, 0),
            (.quietCalibrationPaused(.audioUnavailable), 3, 0),
            (.sessions(99), 4, 99), (.sessions(Int.max), 4, UInt16.max),
            (.sessions(-1), 4, 0), (.agent(0), 5, 0), (.agent(4), 5, 4),
            (.agent(Int.max), 5, UInt16.max), (.agent(Int.min), 5, 0),
        ]
        for (badge, expectedCode, expectedValue) in cases {
            let snapshot = HardwareCompanionSnapshot(
                presentation: .ready, badge: badge, language: .en, reduceMotion: false
            )
            XCTAssertEqual(snapshot.badge.rawValue, expectedCode)
            XCTAssertEqual(snapshot.badgeValue, expectedValue)
        }
        XCTAssertNil(HardwareCompanionSnapshot.Badge(rawValue: 6))
    }

    /// Language changes alter only the display language, never the underlying task state.
    func testSwitchingChineseAndEnglishPreservesSemanticFields() {
        let english = HardwareCompanionSnapshot(
            presentation: .notice(.speakerUnavailable), badge: .quietCalibrationPaused(.speech),
            language: .en, reduceMotion: true
        ).featureReport(enabled: true, stateRevision: 17, heartbeatSequence: 18)
        let chinese = HardwareCompanionSnapshot(
            presentation: .notice(.speakerUnavailable), badge: .quietCalibrationPaused(.speech),
            language: .zh, reduceMotion: true
        ).featureReport(enabled: true, stateRevision: 17, heartbeatSequence: 18)
        XCTAssertEqual(english[18], 0)
        XCTAssertEqual(chinese[18], 1)
        XCTAssertEqual(english.prefix(18), chinese.prefix(18))
        XCTAssertEqual(english.dropFirst(19), chinese.dropFirst(19))
    }

    /// A heartbeat changes only its counter, so the firmware can avoid replaying actions.
    func testHeartbeatKeepsSemanticRevisionAndPayloadStable() {
        let snapshot = HardwareCompanionSnapshot(
            presentation: .ready, badge: .sessions(3), language: .zh, reduceMotion: false
        )
        let first = snapshot.featureReport(enabled: true, stateRevision: UInt32.max, heartbeatSequence: UInt32.max)
        let second = snapshot.featureReport(enabled: true, stateRevision: UInt32.max, heartbeatSequence: 0)
        XCTAssertEqual(first.prefix(12), second.prefix(12))
        XCTAssertEqual(first.dropFirst(16), second.dropFirst(16))
        XCTAssertEqual(Array(first[12...15]), [255, 255, 255, 255])
        XCTAssertEqual(Array(second[12...15]), [0, 0, 0, 0])
    }

    /// Keeps reduced-motion preference independent of recording and notice state.
    func testReducedMotionChangesOnlyItsFlag() {
        let moving = HardwareCompanionSnapshot(
            presentation: .listening, badge: .none, language: .en, reduceMotion: false
        ).featureReport(enabled: true, stateRevision: 0, heartbeatSequence: 0)
        let still = HardwareCompanionSnapshot(
            presentation: .listening, badge: .none, language: .en, reduceMotion: true
        ).featureReport(enabled: true, stateRevision: 0, heartbeatSequence: 0)
        XCTAssertEqual(moving[7], 1)
        XCTAssertEqual(still[7], 3)
        XCTAssertEqual(moving.prefix(7), still.prefix(7))
        XCTAssertEqual(moving.dropFirst(8), still.dropFirst(8))
    }
}
