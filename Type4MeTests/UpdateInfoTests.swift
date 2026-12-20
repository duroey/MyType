import XCTest
import Sparkle
@testable import Type4Me

final class UpdateInfoTests: XCTestCase {
    func testBuildNumberSelectsUpdateEvenIfMarketingVersionIsUnchanged() {
        XCTAssertEqual(SUStandardVersionComparator.default.compareVersion("2026122002", toVersion: "2026122001"),
                       .orderedDescending)
        XCTAssertEqual(SUStandardVersionComparator.default.compareVersion("2026122002", toVersion: "2026122002"),
                       .orderedSame)
    }

    func testOfflineInstallationsHaveTheirOwnFeed() {
        let root = "https://github.com/duroey/MyType/releases/latest/download/"
        XCTAssertEqual(MyTypeUpdatePolicy.feedURL(hasOfflineRuntime: false).absoluteString, root + "appcast.xml")
        XCTAssertEqual(MyTypeUpdatePolicy.feedURL(hasOfflineRuntime: true).absoluteString, root + "appcast-offline.xml")
    }

    func testChangingLanguageRelabelsTheSameOfferAndFullFallback() {
        let delta = UpdateInfo(version: "2.11.0", build: "2026122002",
                               notes: "修复听写\n\n---\n\nFixed dictation", isDelta: true, bytes: 12345)
        XCTAssertEqual(delta.releaseNotes(language: .zh), "修复听写")
        XCTAssertEqual(delta.releaseNotes(language: .en), "Fixed dictation")
        XCTAssertTrue(delta.downloadTitle(language: .zh).hasPrefix("下载增量更新"))
        XCTAssertTrue(delta.downloadTitle(language: .en).hasPrefix("Download Delta Update"))
        let full = UpdateInfo(version: delta.version, build: delta.build, notes: "Shared", isDelta: false, bytes: 0)
        XCTAssertEqual(full.downloadTitle(language: .en), "Download Full Update")
        XCTAssertEqual(full.downloadTitle(language: .zh), "下载完整更新")
        XCTAssertEqual(full.releaseNotes(language: .zh), full.releaseNotes(language: .en))
    }

    func testRestartWaitsForRecognitionQueueAndFollowUpEvenWhenBarIsHidden() {
        for phase in [FloatingBarPhase.preparing, .recording, .processing, .recovering] {
            XCTAssertFalse(MyTypeUpdatePolicy.canRestart(phase: phase, sessionIdle: true, hasFollowUp: false))
        }
        XCTAssertFalse(MyTypeUpdatePolicy.canRestart(phase: .hidden, sessionIdle: false, hasFollowUp: false))
        XCTAssertFalse(MyTypeUpdatePolicy.canRestart(phase: .done, sessionIdle: true, hasFollowUp: true))
        XCTAssertTrue(MyTypeUpdatePolicy.canRestart(phase: .hidden, sessionIdle: true, hasFollowUp: false))
    }
}
