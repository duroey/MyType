import AppKit
import XCTest
@testable import Type4Me

final class CameraCompanionPlacementRetentionTests: XCTestCase {
    private typealias Retention = CameraCompanionPlacementRetention

    /// Never shows a fresh companion before menu occupancy has been validated.
    func testInitialUnknownGeometryHasNoPlacement() {
        var retention = Retention()
        XCTAssertNil(resolve(&retention, at: 1))
        XCTAssertNil(retention.expiry)
    }

    /// Bridges the actual known-to-pending-to-known app-switch sequence without hiding.
    func testApplicationSwitchRetainsTheSameVisiblePlacement() {
        var retention = Retention()
        let safe = placement()
        XCTAssertEqual(resolve(&retention, candidate: safe, at: 0), safe)
        XCTAssertEqual(resolve(&retention, at: 1), safe)
        let oldDeadline = retention.expiry!
        XCTAssertEqual(resolve(&retention, candidate: safe, at: 1.12), safe)
        XCTAssertNil(retention.expiry)
        XCTAssertFalse(retention.expire(expectedDeadline: oldDeadline))
    }

    /// Repeated notifications cannot keep obsolete menu occupancy visible indefinitely.
    func testRepeatedUnknownSnapshotsDoNotExtendDeadline() throws {
        var retention = Retention()
        let safe = placement()
        _ = resolve(&retention, candidate: safe, at: 0)
        XCTAssertEqual(resolve(&retention, at: 1), safe)
        let deadline = try XCTUnwrap(retention.expiry)
        XCTAssertEqual(deadline, 1.45, accuracy: 0.000001)
        for time in [1.2, 1.44] {
            XCTAssertEqual(resolve(&retention, at: time), safe)
            XCTAssertEqual(retention.expiry, deadline)
        }
        XCTAssertTrue(retention.expire(expectedDeadline: deadline))
        XCTAssertNil(resolve(&retention, at: 1.46))
        XCTAssertNil(retention.expiry)
    }

    /// A delayed update cannot resurrect an already expired location.
    func testUpdateAtDeadlineClearsPlacement() throws {
        var retention = Retention()
        _ = resolve(&retention, candidate: placement(), at: 0)
        _ = resolve(&retention, at: 1)
        let deadline = try XCTUnwrap(retention.expiry)
        XCTAssertNil(resolve(&retention, at: deadline))
        XCTAssertNil(resolve(&retention, at: deadline + 0.1))
    }

    /// A real collision hides immediately instead of borrowing the pending-probe grace.
    func testKnownCollisionInvalidatesPreviousPlacement() {
        var retention = Retention()
        _ = resolve(&retention, candidate: placement(), at: 0)
        _ = resolve(&retention, at: 1)
        XCTAssertNil(resolve(&retention, unknown: false, at: 1.1))
        XCTAssertNil(resolve(&retention, at: 1.2))
        XCTAssertNil(retention.expiry)
    }

    /// Screen moves, menu hiding and scale changes invalidate old physical coordinates.
    func testDisplayContextChangesDoNotReusePlacement() {
        for changed in [context(displayID: 2), context(scale: 1),
                        context(visibleFrame: NSRect(x: 0, y: 0, width: 1600, height: 1000)),
                        context(menuBarHeight: 30), context(safeAreaTop: 40),
                        context(screenFrame: NSRect(x: 1600, y: 0, width: 1600, height: 1000)),
                        context(auxiliaryLeftArea: nil), context(auxiliaryRightArea: nil)] {
            var retention = Retention()
            _ = resolve(&retention, candidate: placement(), at: 0)
            XCTAssertNil(resolve(&retention, context: changed, at: 1))
            XCTAssertNil(resolve(&retention, at: 1.1))
        }
    }

    /// An explicit hide clears authority and prevents an old timeout from hiding fresh data.
    func testResetAndFreshPlacementRejectPreviousTimeout() throws {
        var retention = Retention()
        _ = resolve(&retention, candidate: placement(), at: 0)
        _ = resolve(&retention, at: 1)
        let deadline = try XCTUnwrap(retention.expiry)
        retention.reset()
        XCTAssertNil(resolve(&retention, at: 1.1))
        let fresh = placement(badge: .agent(2))
        XCTAssertEqual(resolve(&retention, candidate: fresh, at: 1.2), fresh)
        XCTAssertFalse(retention.expire(expectedDeadline: deadline))
        XCTAssertEqual(resolve(&retention, at: 1.3), fresh)
    }

    /// Retention never expands a count slot while the new owner's occupancy is unknown.
    func testRetainedPlacementKeepsItsValidatedBadgeOccupancy() {
        var retention = Retention()
        let count = placement(badge: .sessions(2))
        _ = resolve(&retention, candidate: count, at: 0)
        XCTAssertEqual(resolve(&retention, at: 1)?.badge, .sessions(2))
        XCTAssertEqual(resolve(&retention, at: 1.1)?.layout, count.layout)
        let agent = placement(badge: .agent(2))
        XCTAssertEqual(resolve(&retention, candidate: agent, at: 1.2), agent)
    }

    /// Hidden panels cannot acquire visibility merely because their old cache still exists.
    func testInvisiblePanelDoesNotStartGracePeriod() {
        var retention = Retention()
        _ = resolve(&retention, candidate: placement(), at: 0)
        XCTAssertNil(resolve(&retention, visible: false, at: 1))
        XCTAssertNil(resolve(&retention, at: 1.1))
    }

    /// Supplies explicit monotonic time and menu metadata without touching a real screen.
    ///
    /// Args:
    ///   retention: Policy under examination.
    ///   candidate: Fresh safe placement, if available.
    ///   context: Fixed display metadata, or the default notched fixture.
    ///   unknown: Whether menu metadata is pending.
    ///   visible: Whether the existing panel is visible.
    ///   time: Monotonic timestamp in seconds.
    /// Returns:
    ///   The placement allowed by this notification.
    private func resolve(_ retention: inout Retention, candidate: Retention.Placement? = nil,
                         context: Retention.Context? = nil, unknown: Bool = true,
                         visible: Bool = true, at time: TimeInterval) -> Retention.Placement? {
        retention.resolve(candidate: candidate, context: context ?? self.context(),
                          menuGeometryUnknown: unknown, mayRetainVisiblePlacement: visible, now: time)
    }

    /// Builds a complete panel occupancy, including its fixed leading status slot.
    ///
    /// Args:
    ///   badge: Status whose physical width must be preserved during pending probes.
    /// Returns:
    ///   Deterministic geometry for a safely placed companion.
    private func placement(badge: CameraCompanionBadge = .none) -> Retention.Placement {
        let size = CameraCompanionSurfaceLayout.panelSize(
            puppySize: NSSize(width: 36, height: 28), badge: badge
        )
        return .init(layout: .init(frame: NSRect(x: 692 - size.width, y: 965, width: size.width, height: size.height),
                                   compact: false), badge: badge)
    }

    /// Builds exact display metadata to exercise changes that make cached coordinates unsafe.
    ///
    /// Args:
    ///   displayID: Physical display identity.
    ///   scale: Backing pixel scale.
    ///   visibleFrame: Screen space excluding system chrome.
    ///   menuBarHeight: Current system menu thickness.
    ///   safeAreaTop: Notch exclusion height.
    ///   screenFrame: Global screen bounds.
    ///   auxiliaryLeftArea: Left notch-side strip, if available.
    ///   auxiliaryRightArea: Right notch-side strip, if available.
    /// Returns:
    ///   Context containing every placement-relevant display property.
    private func context(displayID: UInt32 = 1, scale: CGFloat = 2,
                         visibleFrame: NSRect = NSRect(x: 0, y: 40, width: 1600, height: 922),
                         menuBarHeight: CGFloat = 24, safeAreaTop: CGFloat = 38,
                         screenFrame: NSRect = NSRect(x: 0, y: 0, width: 1600, height: 1000),
                         auxiliaryLeftArea: NSRect? = NSRect(x: 0, y: 962, width: 700, height: 38),
                         auxiliaryRightArea: NSRect? = NSRect(x: 900, y: 962, width: 700, height: 38)) -> Retention.Context {
        .init(displayID: displayID, screenFrame: screenFrame, visibleFrame: visibleFrame,
              safeAreaTop: safeAreaTop, menuBarHeight: menuBarHeight, auxiliaryLeftArea: auxiliaryLeftArea,
              auxiliaryRightArea: auxiliaryRightArea, backingScale: scale)
    }
}
