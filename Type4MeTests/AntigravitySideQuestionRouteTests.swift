import Foundation
import XCTest
@testable import Type4Me

final class AntigravitySideQuestionRouteTests: XCTestCase {
    private let ownerID = "00000000-0000-4000-8000-000000000001"
    private let otherID = "00000000-0000-4000-8000-000000000002"
    private let selectedID = "00000000-0000-4000-8000-000000000003"

    /// Resolves the owner and overview row by ID even when both questions share a title.
    func testSideQuestionsWithIdenticalTitlesUseNativeIDOrder() throws {
        let route = try XCTUnwrap(AntigravitySideQuestionRoute.resolve(
            sessionID: selectedID, summaries: catalog(), maximumRows: 20
        ))
        XCTAssertEqual(route.ownerID, ownerID)
        XCTAssertEqual(route.sessionID, selectedID)
        XCTAssertEqual(route.matchingRowIndex(["Same  title", "Same title"]), 1)
        XCTAssertNil(route.matchingRowIndex(["Same title"]))
        XCTAssertNil(route.matchingRowIndex(["An unexpected title", "Same title"]))
        XCTAssertNil(route.matchingRowIndex(["Same title", "Same title", "Another row"]))
    }

    /// Rejects missing, ambiguous and remote owners before touching the desktop.
    func testSideQuestionRequiresUniqueLocalOwner() throws {
        for summaries in [
            try catalog().filter { $0.key != ownerID },
            try catalog(additionalOwner: true),
            try catalog(ownerIsCloud: true),
        ] {
            XCTAssertThrowsError(try AntigravitySideQuestionRoute.resolve(
                sessionID: selectedID, summaries: summaries, maximumRows: 20
            ))
        }
        XCTAssertNil(try AntigravitySideQuestionRoute.resolve(
            sessionID: ownerID, summaries: catalog(), maximumRows: 20
        ))
    }

    /// Checks the exact active native tab and its content rather than a matching title or an inactive tab.
    func testReceiptRequiresActiveTabForExactSideQuestionAndOwner() throws {
        let route = try XCTUnwrap(AntigravitySideQuestionRoute.resolve(
            sessionID: selectedID, summaries: catalog(), maximumRows: 20
        ))
        XCTAssertTrue(try route.confirmsActiveTab(layout(activeID: selectedID)))
        XCTAssertFalse(try route.confirmsActiveTab(layout(activeID: otherID)))
        XCTAssertFalse(try route.confirmsActiveTab(layout(activeID: selectedID, misboundContent: true)))
        XCTAssertFalse(try route.confirmsActiveTab(layout(activeID: selectedID, storedOwner: otherID)))
        XCTAssertFalse(try route.confirmsActiveTab(layout(activeID: selectedID, version: 2)))
    }

    /// Uses a mounted tab only when its stored content and title identify the requested ID.
    func testMountedTabRequiresExactContentAndUnambiguousLabel() throws {
        let unique = try XCTUnwrap(AntigravitySideQuestionRoute.resolve(
            sessionID: selectedID, summaries: catalog(otherTitle: "Neighbor"), maximumRows: 20
        ))
        let ambiguous = try XCTUnwrap(AntigravitySideQuestionRoute.resolve(
            sessionID: selectedID, summaries: catalog(), maximumRows: 20
        ))
        XCTAssertEqual(try unique.tabState(layout(activeID: otherID)).directTitle, "Same title")
        XCTAssertFalse(try unique.tabState(layout(activeID: otherID)).active)
        XCTAssertTrue(try unique.tabState(layout(activeID: selectedID)).active)
        XCTAssertNil(try unique.tabState(layout(activeID: otherID, misboundContent: true)).directTitle)
        XCTAssertNil(try unique.tabState(layout(activeID: otherID, storedOwner: otherID)).directTitle)
        XCTAssertNil(try ambiguous.tabState(layout(activeID: otherID)).directTitle)
        XCTAssertEqual(try ambiguous.tabState(layout(activeID: selectedID, onlyTarget: true)).directTitle, "Same title")
    }

    /// Passive viewing identifies the active side tab only when its owner, ID and heading are corroborated.
    func testActiveViewingRouteRequiresExactOwnerAndUnambiguousMountedTab() throws {
        let summaries = try catalog(otherTitle: "Neighbor")
        let target = try AntigravitySideQuestionRoute.activeViewingRoute(ownerID: ownerID,
            data: layout(activeID: selectedID), summaries: summaries, maximumRows: 20)
        XCTAssertEqual(target?.sessionID, selectedID)
        let neighbor = try AntigravitySideQuestionRoute.activeViewingRoute(ownerID: ownerID,
            data: layout(activeID: otherID), summaries: summaries, maximumRows: 20)
        XCTAssertEqual(neighbor?.sessionID, otherID)

        for unverified in [
            try layout(activeID: selectedID, misboundContent: true),
            try layout(activeID: selectedID, storedOwner: otherID),
            try layout(activeID: selectedID, version: 2),
        ] {
            XCTAssertNil(try AntigravitySideQuestionRoute.activeViewingRoute(ownerID: ownerID,
                data: unverified, summaries: summaries, maximumRows: 20))
        }
        XCTAssertNil(try AntigravitySideQuestionRoute.activeViewingRoute(ownerID: ownerID,
            data: layout(activeID: selectedID), summaries: catalog(), maximumRows: 20))
        XCTAssertNil(try AntigravitySideQuestionRoute.activeViewingRoute(ownerID: ownerID,
            data: layout(activeID: selectedID, onlyTarget: true), summaries: catalog(), maximumRows: 20))
    }

    /// Makes native summary fixtures with the same title on both questions and the owner.
    private func catalog(additionalOwner: Bool = false, ownerIsCloud: Bool = false,
                         otherTitle: String = "Same title") throws -> [String: AntigravityNativeSummary] {
        let annotations = """
            {"sideQuestionCascadeIds":["\(selectedID)","\(otherID)"],
             "sideQuestionTitles":{"\(selectedID)":"Same title","\(otherID)":"\(otherTitle)"}}
            """
        let thirdOwner = additionalOwner ? """
            , "00000000-0000-4000-8000-000000000004":{"annotations":\(annotations)}
            """ : ""
        return try AntigravityInboxProjection.decodeSummaries(Data("""
            {"trajectorySummaries":{
             "\(ownerID)":{"summary":"Same title","cloud":\(ownerIsCloud),"annotations":\(annotations)},
             "\(selectedID)":{"summary":"Same title","trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION"},
             "\(otherID)":{"summary":"Same title","trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION"}
             \(thirdOwner)
            }}
            """.utf8))
    }

    /// Encodes a native auxiliary-pane receipt with independent owner, tab and conversation identities.
    private func layout(activeID: String, misboundContent: Bool = false, storedOwner: String? = nil,
                        version: Int = 1, onlyTarget: Bool = false) throws -> Data {
        let ids = onlyTarget ? [selectedID] : [otherID, selectedID]
        let tabs = ids.map { id -> [String: Any] in
            let conversation = id == selectedID && misboundContent ? otherID : id
            return [
                "id": "side_question__" + id,
                "content": [
                    "type": "sideQuestionView",
                    "sideQuestionView": ["cascadeId": conversation, "parentCascadeId": ownerID],
                ],
            ]
        }
        let inner = try JSONSerialization.data(withJSONObject: [
            "version": version,
            "conversationPanes": [storedOwner ?? ownerID: ["activeTabId": "side_question__" + activeID, "tabs": tabs]],
        ])
        return try JSONSerialization.data(withJSONObject: ["aux-pane-v2-session": String(decoding: inner, as: UTF8.self)])
    }
}
