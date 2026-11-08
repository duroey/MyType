import Foundation
import XCTest
@testable import Type4Me

final class AntigravityDesktopNavigatorTests: XCTestCase {
    private let sessionID = "00000000-0000-4000-8000-000000000001"
    private let httpsPort = 52123
    private let debugPort = 52120

    /// Builds an exact native UUID route without carrying a previous conversation's project query.
    func testDestinationUsesExactNativeConversation() throws {
        let url = try AntigravityDesktopNavigator.destinationURL(sessionID: sessionID.uppercased(), httpsPort: httpsPort)
        XCTAssertEqual(url.absoluteString, "https://127.0.0.1:52123/c/" + sessionID)
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.query)
        XCTAssertThrowsError(try AntigravityDesktopNavigator.destinationURL(sessionID: "../other", httpsPort: httpsPort))
        XCTAssertThrowsError(try AntigravityDesktopNavigator.destinationURL(sessionID: sessionID, httpsPort: 65536))
    }

    /// Requires Electron's browser identifier as well as a valid exact port spelling.
    func testDebuggerPortRejectsMalformedMetadata() throws {
        XCTAssertEqual(try AntigravityDesktopNavigator.debuggerPort(Data("52120\n/devtools/browser/fixture-id\n".utf8)), debugPort)
        for value in ["52120", "0\n/devtools/browser/id", "052120\n/devtools/browser/id",
                      "52120\n/devtools/browser/../page/id", "52120\n/devtools/page/id", "52120\n/devtools/browser/id\nextra"] {
            XCTAssertThrowsError(try AntigravityDesktopNavigator.debuggerPort(Data(value.utf8)))
        }
    }

    /// Prefers a verified native renderer already showing the selected conversation.
    func testSelectsMatchingNativeRenderer() throws {
        let other = target(id: "A", url: "https://127.0.0.1:52123/settings")
        let exact = target(id: "B", url: "https://127.0.0.1:52123/c/" + sessionID + "?project=old-project")
        let result = try AntigravityDesktopNavigator.selectTarget([other, exact], sessionID: sessionID,
                                                                  httpsPort: httpsPort, debugPort: debugPort)
        XCTAssertEqual(result.id, "B")
    }

    /// Does not choose splash pages, remote sites, other native ports or embedded browser targets.
    func testRejectsNonNativePagesAndMismatchedDebuggerIdentity() {
        let rejected = [
            target(id: "A", url: "data:text/html,splash"),
            target(id: "B", url: "https://example.com/c/" + sessionID),
            target(id: "C", url: "https://127.0.0.1:52124/c/" + sessionID),
            target(id: "D", url: "https://127.0.0.1:52123/", type: "iframe"),
            target(id: "E", url: "https://127.0.0.1:52123/", socket: "ws://127.0.0.1:52120/devtools/page/OTHER"),
            target(id: "F", url: "https://127.0.0.1:52123/", socket: "ws://example.com:52120/devtools/page/F"),
            target(id: "G", url: "https://127.0.0.1:52123/", socket: "ws://127.0.0.1:52120/devtools/page/G?redirect=other")
        ]
        for candidate in rejected {
            XCTAssertNil(AntigravityDesktopNavigator.socketURL(target: candidate, httpsPort: httpsPort, debugPort: debugPort))
        }
        XCTAssertThrowsError(try AntigravityDesktopNavigator.selectTarget(rejected, sessionID: sessionID,
                                                                         httpsPort: httpsPort, debugPort: debugPort))
    }

    /// Requires the root frame's exact conversation and origin rather than an incidental child-frame match.
    func testReceiptConfirmsOnlyExactRootFrame() {
        let url = "https://127.0.0.1:52123/c/" + sessionID
        XCTAssertTrue(AntigravityDesktopNavigator.confirmsConversation(receipt(url), sessionID: sessionID, httpsPort: httpsPort))
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(receipt("https://example.com/c/" + sessionID),
                                                                        sessionID: sessionID, httpsPort: httpsPort))
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(receipt("https://127.0.0.1:52123/settings"),
                                                                        sessionID: sessionID, httpsPort: httpsPort))
        let childOnly: [String: Any] = ["frameTree": ["frame": ["url": "https://127.0.0.1:52123/"],
                                                     "childFrames": [["frame": ["url": url]]]]]
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(childOnly, sessionID: sessionID, httpsPort: httpsPort))
    }

    /// Constructs one pure debugger target fixture without connecting to an application.
    ///
    /// Args:
    ///   id: Opaque native target ID.
    ///   url: Page origin and route under test.
    ///   type: Native target category.
    ///   socket: Optional deliberately mismatched WebSocket endpoint.
    /// Returns:
    ///   An immutable decoder-compatible target record.
    private func target(id: String, url: String, type: String = "page", socket: String? = nil) -> AntigravityDesktopNavigator.Target {
        .init(id: id, type: type, url: url,
              webSocketDebuggerUrl: socket ?? "ws://127.0.0.1:52120/devtools/page/\(id)")
    }

    /// Constructs a minimal native root-frame response for receipt validation.
    ///
    /// Args:
    ///   url: Root frame location returned by CDP.
    /// Returns:
    ///   The command result without a CDP transport envelope.
    private func receipt(_ url: String) -> [String: Any] {
        ["frameTree": ["frame": ["url": url]]]
    }
}
