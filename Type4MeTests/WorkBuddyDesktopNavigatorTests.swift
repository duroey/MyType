import Foundation
import XCTest
@testable import Type4Me

final class WorkBuddyDesktopNavigatorTests: XCTestCase {
    /// Uses the shipped native existing-chat route with no inherited prompt, query or fragment.
    func testExactNativeChatRoute() throws {
        for id in ["00000000-0000-4000-8000-000000000001", "local:task_2.1"] {
            let url = try WorkBuddyDesktopNavigator.destinationURL(sessionID: id)
            XCTAssertEqual(url.scheme, "workbuddy")
            XCTAssertEqual(url.host, "chat")
            XCTAssertEqual(url.path, "/" + id)
            XCTAssertNil(url.query)
            XCTAssertNil(url.fragment)
        }
        for id in ["", "../other", "id/other", "id?prompt=send", "id#fragment", "id%2Fother", "id\0value"] {
            XCTAssertThrowsError(try WorkBuddyDesktopNavigator.destinationURL(sessionID: id))
        }
    }

    /// Accepted opening, another conversation, unavailable unread state and background focus are insufficient.
    func testNativeReadConfirmationRequiresExactIdentityAndEligibility() {
        let original = row("original", unread: false)
        let unread = row("original", unread: true)
        XCTAssertTrue(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: original, eligible: true))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: original, session: original, eligible: true))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: original, eligible: false))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: row("other", unread: false), eligible: true))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: row("original", unread: true), eligible: true))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: row("original", unread: nil), eligible: true))
        XCTAssertFalse(WorkBuddyDesktopNavigator.confirmsRead(sessionID: "original", before: unread, session: nil, eligible: true))
    }

    /// Builds one synthetic native row without opening an app or reading its profile.
    private func row(_ id: String, unread: Bool?) -> WorkBuddyNativeSession {
        .init(id: id, title: "Same title", status: "completed", unread: unread,
              updatedAt: Date(), lastActivityAt: Date(), workspacePath: nil)
    }
}
