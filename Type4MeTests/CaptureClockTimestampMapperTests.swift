import XCTest
@testable import Type4Me

/// Checks clock conversion without opening capture devices or changing preferences.
final class CaptureClockTimestampMapperTests: XCTestCase {
    /// The first capture keeps its actual age instead of using callback arrival time.
    func testFirstCapturePreservesPresentationAge() throws {
        var mapper = CaptureClockTimestampMapper()
        let timestamp = try XCTUnwrap(mapper.map(hostPresentation: 199.75, uptime: 1_000, hostNow: 200))
        XCTAssertEqual(timestamp, 999.75, accuracy: 1e-9)
    }

    /// A later read-clock delay must not insert a discontinuity into continuous PCM.
    func testLaterClockReadDelayDoesNotMoveCaptureTime() throws {
        var mapper = CaptureClockTimestampMapper()
        let first = try XCTUnwrap(mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01))
        let second = try XCTUnwrap(mapper.map(hostPresentation: 200.01, uptime: 1_000.02, hostNow: 200.0202))
        let third = try XCTUnwrap(mapper.map(hostPresentation: 200.02, uptime: 1_000.03, hostNow: 200.03))
        XCTAssertEqual(second - first, 0.01, accuracy: 1e-9)
        XCTAssertEqual(third - second, 0.01, accuracy: 1e-9)
    }

    /// Delayed delivery remains stale so downstream capture-age guards can reject it.
    func testLateCallbackDoesNotRenewOldPresentationTime() throws {
        var mapper = CaptureClockTimestampMapper()
        _ = mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01)
        let delayed = try XCTUnwrap(mapper.map(hostPresentation: 200.02, uptime: 1_002, hostNow: 202))
        XCTAssertEqual(delayed, 1_000.02, accuracy: 1e-9)
        XCTAssertEqual(1_002 - delayed, 1.98, accuracy: 1e-9)
    }

    /// Invalid clock fields fail closed without creating an anchor for the next input.
    func testInvalidInitialValuesDoNotPoisonTheAnchor() throws {
        for invalid in [Double.nan, .infinity, -.infinity, -1] {
            for field in 0..<3 {
                var mapper = CaptureClockTimestampMapper()
                let fields = [field == 0 ? invalid : 200,
                              field == 1 ? invalid : 1_000,
                              field == 2 ? invalid : 200]
                XCTAssertNil(mapper.map(hostPresentation: fields[0], uptime: fields[1], hostNow: fields[2]))
                let valid = try XCTUnwrap(mapper.map(hostPresentation: 500, uptime: 1_000.01, hostNow: 500.01))
                XCTAssertEqual(valid, 1_000, accuracy: 1e-9)
            }
        }
    }

    /// Unknown PTS must not reset a healthy mapping or obtain a guessed timestamp.
    func testUnknownPresentationDoesNotReplaceExistingAnchor() throws {
        var mapper = CaptureClockTimestampMapper()
        _ = mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01)
        XCTAssertNil(mapper.map(hostPresentation: .nan, uptime: 1_000.02, hostNow: 200.02))
        let next = try XCTUnwrap(mapper.map(hostPresentation: 200.02, uptime: 1_000.03, hostNow: 200.03))
        XCTAssertEqual(next, 1_000.02, accuracy: 1e-9)
    }

    /// Future host PTS and a mapped future uptime are both rejected independently.
    func testFutureCaptureTimesAreRejected() throws {
        var mapper = CaptureClockTimestampMapper()
        XCTAssertNil(mapper.map(hostPresentation: 200.01, uptime: 1_000, hostNow: 200))
        _ = mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01)
        XCTAssertNil(mapper.map(hostPresentation: 200.03, uptime: 999.9, hostNow: 200.04))
        let valid = try XCTUnwrap(mapper.map(hostPresentation: 200.04, uptime: 1_000.05, hostNow: 200.05))
        XCTAssertEqual(valid, 1_000.04, accuracy: 1e-9)
    }

    /// A new capture generation must bind its own host-clock origin after reset.
    func testResetStartsANewClockMapping() throws {
        var mapper = CaptureClockTimestampMapper()
        _ = mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01)
        mapper.reset()
        let next = try XCTUnwrap(mapper.map(hostPresentation: 20, uptime: 2_000.01, hostNow: 20.01))
        XCTAssertEqual(next, 2_000, accuracy: 1e-9)
    }

    /// Real capture gaps remain gaps instead of being filled by nominal frame timing.
    func testMissingSourceSamplesAreNotStitchedTogether() throws {
        var mapper = CaptureClockTimestampMapper()
        let first = try XCTUnwrap(mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01))
        let next = try XCTUnwrap(mapper.map(hostPresentation: 200.04, uptime: 1_000.05, hostNow: 200.05))
        XCTAssertEqual(next - first, 0.04, accuracy: 1e-9)
    }

    /// A presentation that maps before uptime zero is not a usable capture sample.
    func testNegativeMappedUptimeIsRejectedWithoutCreatingAnAnchor() throws {
        var mapper = CaptureClockTimestampMapper()
        XCTAssertNil(mapper.map(hostPresentation: 0, uptime: 1, hostNow: 100))
        let valid = try XCTUnwrap(mapper.map(hostPresentation: 1, uptime: 10, hostNow: 1))
        XCTAssertEqual(valid, 10, accuracy: 1e-9)
    }

    /// A preempted first read must not bind a lasting offset to later healthy samples.
    func testSlowInitialClockReadIsRejectedAndNextInputRecovers() throws {
        var mapper = CaptureClockTimestampMapper()
        XCTAssertNil(mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.06,
                                uptimeAfterHostRead: 1_000.06))
        let next = try XCTUnwrap(mapper.map(hostPresentation: 200.10, uptime: 1_000.11, hostNow: 200.11,
                                           uptimeAfterHostRead: 1_000.1101))
        XCTAssertEqual(next, 1_000.10, accuracy: 1e-9)
    }

    /// Once bound, later long reads preserve old capture time for downstream age rejection.
    func testLaterLongReadDoesNotReplaceAnchorOrRenewOldPTS() throws {
        var mapper = CaptureClockTimestampMapper()
        _ = mapper.map(hostPresentation: 200, uptime: 1_000.01, hostNow: 200.01,
                       uptimeAfterHostRead: 1_000.0101)
        let delayed = try XCTUnwrap(mapper.map(hostPresentation: 200.02, uptime: 1_002, hostNow: 202.08,
                                              uptimeAfterHostRead: 1_002.08))
        XCTAssertEqual(delayed, 1_000.02, accuracy: 1e-9)
        XCTAssertEqual(1_002 - delayed, 1.98, accuracy: 1e-9)
    }

    /// Nonfinite and reversed initial read bounds cannot create a capture anchor.
    func testInvalidInitialReadBoundsDoNotPoisonTheAnchor() throws {
        for invalidAfter in [Double.nan, .infinity, -.infinity, 999.99] {
            var mapper = CaptureClockTimestampMapper()
            XCTAssertNil(mapper.map(hostPresentation: 200, uptime: 1_000, hostNow: 200,
                                    uptimeAfterHostRead: invalidAfter))
            let valid = try XCTUnwrap(mapper.map(hostPresentation: 500, uptime: 1_000.01, hostNow: 500.01,
                                                uptimeAfterHostRead: 1_000.0101))
            XCTAssertEqual(valid, 1_000, accuracy: 1e-9)
        }
    }
}
