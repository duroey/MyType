import ApplicationServices
import Foundation
import XCTest
@testable import Type4Me

final class ChatGPTDesktopSidebarActivityTests: XCTestCase {
    private typealias Sidebar = ChatGPTDesktopSidebarActivity
    private let first = "6b060000-1111-4222-8333-111111111111"
    private let second = "6b060000-1111-4222-8333-222222222222"
    private let now = Date(timeIntervalSince1970: 100)

    private final class Node {
        var metadata: Sidebar.Metadata
        let descendants: [Node]
        var readable = true
        var visits = 0
        var fixtureIdentity: Int64?
        var titleReads = 0

        init(_ role: String, subrole: String? = nil, label: String? = nil, url: String? = nil,
             row: Bool = false, hidden: Bool = false, _ children: [Node] = []) {
            metadata = .init(role: role, subrole: subrole, row: row, hidden: hidden, url: url.flatMap(URL.init(string:)), label: label)
            descendants = children
        }
    }

    private var access: Sidebar.Access<Node> {
        .init(metadata: { node, _ in node.visits += 1; return node.readable ? node.metadata : nil },
              children: { node, limit in node.readable && node.descendants.count <= limit ? node.descendants : nil },
              title: { node in node.titleReads += 1; return node.metadata.label },
              identity: { node, _ in node.fixtureIdentity.map { .init(window: 1, node: $0) } })
    }

    private func shell(_ children: [Node], url: String = "app://-/index.html") -> [Node] {
        [Node("AXWindow", [Node("AXWebArea", url: url, children)])]
    }

    private func nav(_ children: [Node], _ label: String = "Chat history", renderer: Bool = true) -> Node {
        let node = Node("AXGroup", subrole: "AXLandmarkNavigation", label: label, children)
        node.metadata.rendererNavigation = renderer
        return node
    }

    private func status(_ label: String) -> Node {
        Node("AXGroup", subrole: "AXApplicationStatus", label: label)
    }

    private func link(_ path: String) -> Node {
        Node("AXLink", label: "相同的会话标题", url: "app://-" + path)
    }

    private func row(_ children: [Node], hidden: Bool = false) -> Node {
        Node("AXGroup", row: true, hidden: hidden, children)
    }

    private func named(_ title: String, token: Int64, state: String? = nil) -> (row: Node, primary: Node) {
        let primary = Node("AXButton", label: title)
        primary.metadata.primaryTitleControl = true
        let node = row([primary] + (state.map { [status($0)] } ?? []))
        node.fixtureIdentity = token
        node.metadata.nativeThreadRow = true
        return (node, primary)
    }

    func testLocalizationsAndActualLinkArePairedOnlyInsideTheirOwnRow() {
        for (label, heading, route) in [("Working", "Chat history", "/c/"),
                                         ("处理中", "首页", "/index.html#/c/"),
                                         ("處理中", "對話紀錄", "/g/g-p-project/c/")] {
            var monitor = Sidebar()
            let other = row([link("/c/" + second)])
            let working = row([Node("AXGroup", [link(route + first.uppercased())]), status(label)])
            let events = monitor.snapshot(windows: shell([nav([other, working], heading)]), pid: 17, now: now, access: access)
            XCTAssertEqual(events, [.init(conversationID: first, timestamp: now, activity: .running)])
        }
    }

    func testUntrustedWebOriginsAndContentCannotProvideAChatIndicator() {
        var monitor = Sidebar()
        let fakeBody = row([link("/c/" + first), status("Working")])
        let article = Node("AXGroup", subrole: "AXLandmarkMain", [nav([fakeBody])])
        let iframe = Node("AXWebArea", url: "app://-/index.html", [nav([fakeBody])])
        let relatedOnlyByParent = nav([status("Working"), row([link("/c/" + first)])])
        let fakeNavigation = nav([fakeBody], "应用导航")
        let unsignedLink = Node("AXLink", url: "https://chatgpt.com/c/" + second)
        let badPaths = ["/c/short", "/c/" + first + "/extra", "/g//c/" + first, "/c/%2f" + first]
        let invalidRows = badPaths.map { row([link($0), status("Working")]) } + [
            row([unsignedLink, status("Working")]), row([link("/c/" + first), link("/c/" + second), status("Working")]),
            row([link("/c/" + first), status("Working")], hidden: true)
        ]
        let unrecognizedLandmark = nav([fakeBody], renderer: false)
        let validWindows = shell([article, iframe, relatedOnlyByParent, fakeNavigation, unrecognizedLandmark, nav(invalidRows)])
        XCTAssertEqual(monitor.snapshot(windows: validWindows, pid: 17, now: now, access: access), [])
        XCTAssertEqual(fakeBody.visits, 0)
        XCTAssertEqual(monitor.snapshot(windows: shell([nav([fakeBody])], url: "https://chatgpt.com/"),
                                        pid: 17, now: now, access: access), [])
        XCTAssertEqual(fakeBody.visits, 0)
    }

    func testTwoClearReadsOfPreviouslyWorkingRowEndItsIndicatorOnlyOnce() {
        var monitor = Sidebar()
        let running = shell([nav([row([link("/c/" + first), status("Working")])])])
        let idle = shell([nav([row([link("/c/" + first)]), row([link("/c/" + second)])])])
        let masked = shell([nav([row([link("/c/" + first), status("Awaiting approval")])])])
        let truncated = row([link("/c/" + first)])
        let unreadable = Node("AXGroup")
        unreadable.readable = false
        let incomplete = shell([nav([row([link("/c/" + first), unreadable])])])
        func read(_ windows: [Node], _ i: Double, _ pid: Int32 = 17) -> [ChatGPTDesktopActivityLog.Activity] {
            monitor.snapshot(windows: windows, pid: pid, now: now.addingTimeInterval(i), access: access).map(\.activity)
        }
        XCTAssertEqual(read(idle, 0), [])
        XCTAssertEqual(read(running, 1), [.running])
        XCTAssertEqual(read(idle, 2), [])
        XCTAssertEqual(read(masked, 3), [])
        XCTAssertEqual(read(idle, 4), [])
        XCTAssertEqual(read([], 5), [])
        XCTAssertEqual(read(incomplete, 6), [])
        XCTAssertEqual(read(shell([nav([truncated])]), 7), [])
        XCTAssertEqual(read(idle, 8), [.idle])
        XCTAssertEqual(read(idle, 9), [])
        XCTAssertEqual(read(running, 10), [.running])
        XCTAssertEqual(read(idle, 11, 19), [])
        XCTAssertEqual(read(idle, 12, 19), [])
    }

    func testDuplicateRowsCannotOverridePositiveOrMaskingEvidence() {
        var monitor = Sidebar()
        let visible = row([link("/c/" + first)])
        let masked = row([link("/c/" + first), status("其他状态")])
        let working = row([link("/c/" + first), status("处理中")])
        func read(_ rows: [Node], _ i: Double) -> [ChatGPTDesktopActivityLog.Activity] {
            monitor.snapshot(windows: shell([nav(rows)]), pid: 17, now: now.addingTimeInterval(i), access: access).map(\.activity)
        }
        XCTAssertEqual(read([visible, masked, working], 0), [.running])
        XCTAssertEqual(read([visible, masked], 1), [])
        XCTAssertEqual(read([visible, masked], 2), [])
        XCTAssertEqual(read([visible], 3), [])
        XCTAssertEqual(read([visible], 4), [.idle])
    }

    func testLinkRowRootAndHiddenOrHoveredRows() {
        var monitor = Sidebar()
        let href = "app://-/c/" + first
        let working = Node("AXLink", url: href, row: true, [status("Working")])
        let idle = Node("AXLink", url: href, row: true)
        func read(_ row: Node, _ presentation: Sidebar.Presentation, _ i: Double) -> [ChatGPTDesktopActivityLog.Activity] {
            var currentAccess = access
            currentAccess.presentation = { _, _ in presentation }
            return monitor.snapshot(windows: shell([nav([row])]), pid: 17, now: now.addingTimeInterval(i),
                                    access: currentAccess).map(\.activity)
        }
        XCTAssertEqual(read(working, .unavailable, 0), [])
        XCTAssertEqual(read(working, .visible, 1), [.running])
        XCTAssertEqual(read(idle, .visible, 2), [])
        XCTAssertEqual(read(idle, .hovered, 3), [])
        XCTAssertEqual(read(idle, .visible, 4), [])
        XCTAssertEqual(read(idle, .visible, 5), [.idle])
    }

    func testNativeInvalidRangeIsAnEmptyChildListOnlyWhenAXConfirmsCountZero() {
        XCTAssertTrue(Sidebar.confirmedEmptyRange(.illegalArgument) { (.success, 0) })
        XCTAssertFalse(Sidebar.confirmedEmptyRange(.illegalArgument) { (.success, 1) })
        XCTAssertFalse(Sidebar.confirmedEmptyRange(.illegalArgument) { (.cannotComplete, 0) })
        XCTAssertFalse(Sidebar.confirmedEmptyRange(.invalidUIElement) {
            XCTFail("A different AX failure cannot establish an empty collection")
            return (.success, 0)
        })
    }

    func testChromiumNodeIdentifierAcceptsOnlyPositiveDecimalNumbersAndCFStrings() {
        XCTAssertEqual(Sidebar.renderedNodeNumber("30179" as CFString), 30_179)
        XCTAssertEqual(Sidebar.renderedNodeNumber(NSNumber(value: 30_179)), 30_179)
        for malformed: Any in ["0", "01", "+1", "-2", "4 ", "1.0", "９", "92833720368547758070", NSNumber(value: true)] {
            XCTAssertNil(Sidebar.renderedNodeNumber(malformed))
        }
    }

    func testNodeAndChildLimitsDoNotTurnIncompleteRowsIntoIdle() {
        var bounds = Sidebar.Configuration()
        bounds.maximumChildren = 3
        bounds.maximumNodes = 10
        var monitor = Sidebar(configuration: bounds)
        let visible = row([link("/c/" + first)])
        let working = row([link("/c/" + first), status("Working")])
        func read(_ rows: [Node], _ i: Double) -> [ChatGPTDesktopActivityLog.Activity] {
            monitor.snapshot(windows: shell([nav(rows)]), pid: 17, now: now.addingTimeInterval(i), access: access).map(\.activity)
        }
        XCTAssertEqual(read([working], 1), [.running])
        XCTAssertEqual(read([visible], 2), [])
        XCTAssertEqual(read([visible, Node("AXGroup"), Node("AXGroup"), Node("AXGroup")], 3), [])
        let deep = Node("AXGroup", [Node("AXGroup", [Node("AXGroup", [Node("AXGroup", [Node("AXGroup", [Node("AXGroup")])])])])])
        XCTAssertEqual(read([visible, deep], 4), [])
        XCTAssertEqual(read([visible], 5), [])
        XCTAssertEqual(read([visible], 6), [.idle])
    }

    func testNativeButtonTitleRequiresWorkingThenTheSameRenderedRowToWithdraw() {
        var monitor = Sidebar()
        let title = "评估论文写作技能"
        let working = named(title, token: 6, state: "处理中")
        let idle = named(title, token: 6)
        let replacement = named(title, token: 8)
        func read(_ nodes: [Node], _ i: Double) -> [Sidebar.TitleObservation] {
            let direct = monitor.snapshot(windows: shell([nav(nodes)]), pid: 17, now: now.addingTimeInterval(i), access: access)
            XCTAssertTrue(direct.isEmpty)
            return monitor.titleObservations
        }
        XCTAssertEqual(read([idle.row], 0), [])
        XCTAssertEqual(idle.primary.titleReads, 0)
        let row = Sidebar.RenderedRow(window: 1, node: 6)
        XCTAssertEqual(read([working.row], 1), [.init(title: title, row: row, timestamp: now.addingTimeInterval(1), activity: .running)])
        XCTAssertEqual(read([replacement.row], 2), [])
        XCTAssertEqual(read([replacement.row], 3), [])
        XCTAssertEqual(read([idle.row], 4), [])
        XCTAssertEqual(read([], 5), [])
        XCTAssertEqual(read([idle.row], 6), [])
        XCTAssertEqual(read([idle.row], 7), [.init(title: title, row: row, timestamp: now.addingTimeInterval(7), activity: .idle)])
        XCTAssertEqual(read([idle.row], 8), [])
    }

    func testTitleResolutionRejectsDuplicateUnknownIncompleteAndNonTitleControls() {
        var monitor = Sidebar()
        let working = named("common", token: 3, state: "Working")
        let duplicate = named("common", token: 4)
        let action = Node("AXButton", label: "common")
        let decoy = row([action, status("Working")])
        let unidentified = named("other", token: 5, state: "Working")
        unidentified.row.fixtureIdentity = nil
        let unverified = named("unverified", token: 7, state: "Working")
        unverified.row.metadata.nativeThreadRow = false
        func read(_ nodes: [Node]) -> [Sidebar.TitleObservation] {
            _ = monitor.snapshot(windows: shell([nav(nodes)]), pid: 17, now: now, access: access)
            return monitor.titleObservations
        }
        XCTAssertEqual(read([working.row, duplicate.row, decoy]), [])
        XCTAssertEqual(read([unverified.row, unidentified.row]), [])
        XCTAssertEqual(action.titleReads, 0)
        XCTAssertEqual(unverified.primary.titleReads, 0)
        let unreadable = Node("AXGroup")
        unreadable.readable = false
        XCTAssertEqual(read([working.row, unreadable]), [])
        XCTAssertEqual(read([working.row]), [.init(title: "common", row: .init(window: 1, node: 3), timestamp: now, activity: .running)])
    }

    func testOnlyAProvenOutOfWindowDuplicateCanBeIgnoredForAWorkingTitle() {
        let inWindow = named("visible work", token: 4, state: "处理中").row
        let another = named("visible work", token: 8, state: "处理中").row
        func read(duplicate: Sidebar.Presentation, separateWindows: Bool = false) -> [Sidebar.TitleObservation] {
            var monitor = Sidebar()
            var reading = access
            reading.presentation = { row, _ in row === another ? duplicate : .visible }
            let windows = separateWindows ? shell([nav([inWindow])]) + shell([nav([another])]) : shell([nav([inWindow, another])])
            _ = monitor.snapshot(windows: windows, pid: 17, now: now, access: reading)
            return monitor.titleObservations
        }
        XCTAssertEqual(read(duplicate: .outsideWindow), [
            .init(title: "visible work", row: .init(window: 1, node: 4), timestamp: now, activity: .running)
        ])
        XCTAssertEqual(read(duplicate: .unavailable), [])
        XCTAssertEqual(read(duplicate: .visible), [])
        XCTAssertEqual(read(duplicate: .visible, separateWindows: true), [])
    }

    func testCollapsedRowRequiresIndependentMatchingFrameOnOrBeyondWindowEdge() {
        let window = CGRect(x: 40, y: 80, width: 600, height: 500)
        let edge = CGRect(x: 50, y: 580, width: 180, height: 0)
        let inside = CGRect(x: 50, y: 300, width: 180, height: 0)
        XCTAssertTrue(Sidebar.collapsedOutsideWindow(edge, window: window, frame: edge))
        XCTAssertFalse(Sidebar.collapsedOutsideWindow(edge, window: window, frame: nil))
        XCTAssertFalse(Sidebar.collapsedOutsideWindow(edge, window: window, frame: inside))
        XCTAssertFalse(Sidebar.collapsedOutsideWindow(inside, window: window, frame: inside))
        XCTAssertFalse(Sidebar.collapsedOutsideWindow(.zero, window: window, frame: .zero))
    }
}
