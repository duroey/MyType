import Foundation
import XCTest
#if !PET_WIRELESS_CONTINUITY_STANDALONE
@testable import Type4Me
#endif

final class PetWirelessPCMContinuityTests: XCTestCase {
    /// A delayed ISR followed by the normal cadence cannot invent silence or spend the loss budget.
    func testSuccessorSeparatesISRDelayFromMissingSamples() {
        var record = PetWirelessPCMContinuity()
        var time: UInt64 = 1_000_000
        XCTAssertEqual(record.accept(captured: time, sampleCount: 160), .deliver(missingSamples: 0))
        for _ in 0..<8 {
            let packets = record.receivedPackets
            XCTAssertEqual(record.accept(captured: time + 16_000, sampleCount: 160), .awaitSuccessor)
            XCTAssertEqual(record.accept(captured: time + 16_000, sampleCount: 160), .awaitSuccessor)
            XCTAssertEqual(record.receivedPackets, packets)
            XCTAssertEqual(record.missingSamples, 0)
            XCTAssertEqual(record.accept(captured: time + 16_000, sampleCount: 160,
                                         successorUS: time + 20_000), .deliver(missingSamples: 0))
            time += 20_000
            XCTAssertEqual(record.accept(captured: time, sampleCount: 160), .deliver(missingSamples: 0))
        }
        XCTAssertEqual(record.receivedPackets, 17)
        XCTAssertEqual(record.missingSamples, 0)
        XCTAssertEqual(record.accept(captured: time + 70_000, sampleCount: 160,
                                     successorUS: time + 80_000), .deliver(missingSamples: 960))
    }

    /// A gap shared by both following timestamps is real; extra first-ISR delay is not another block.
    func testSuccessorConfirmsExactlyOneMissingBlock() {
        for delay: UInt64 in [0, 6_000] {
            var record = PetWirelessPCMContinuity()
            XCTAssertEqual(record.accept(captured: 1_000_000, sampleCount: 160), .deliver(missingSamples: 0))
            XCTAssertEqual(record.accept(captured: 1_020_000 + delay, sampleCount: 160), .awaitSuccessor)
            XCTAssertEqual(record.accept(captured: 1_020_000 + delay, sampleCount: 160,
                                         successorUS: 1_030_000), .deliver(missingSamples: 160))
            XCTAssertEqual(record.accept(captured: 1_030_000, sampleCount: 160), .deliver(missingSamples: 0))
            XCTAssertEqual(record.missingSamples, 160)
            XCTAssertEqual(record.receivedPackets, 3)
        }
    }

    /// Duplicate timestamps do not deliver twice or qualify as an independent successor.
    func testDuplicateDoesNotConfirmOrAdvance() {
        var record = PetWirelessPCMContinuity()
        _ = record.accept(captured: 1_000_000, sampleCount: 160)
        XCTAssertEqual(record.accept(captured: 1_000_000, sampleCount: 160), .duplicate)
        XCTAssertEqual(record.accept(captured: 1_016_000, sampleCount: 160,
                                     successorUS: 1_016_000), .awaitSuccessor)
        XCTAssertEqual(record.receivedPackets, 1)
        XCTAssertEqual(record.lastOffsetUS, 0)
        XCTAssertEqual(record.accept(captured: 1_016_000, sampleCount: 160,
                                     successorUS: 1_020_000), .deliver(missingSamples: 0))
    }

    /// A bounded flush resolves the last candidate once; a clearly excessive gap fails immediately.
    func testFinalizeAndExcessiveGapRemainBounded() {
        var record = PetWirelessPCMContinuity()
        _ = record.accept(captured: 1_000_000, sampleCount: 160)
        XCTAssertEqual(record.accept(captured: 1_020_000, sampleCount: 160), .awaitSuccessor)
        XCTAssertEqual(record.accept(captured: 1_020_000, sampleCount: 160, finalize: true),
                       .deliver(missingSamples: 160))
        XCTAssertEqual(record.accept(captured: 1_020_000, sampleCount: 160, finalize: true), .duplicate)
        XCTAssertEqual(record.accept(captured: 1_110_000, sampleCount: 160), .interrupted)
    }

    /// Confirmed losses retain the rolling budget, including after a deferred candidate.
    func testConfirmedLossBudgetExpiresWithoutResettingCadence() {
        var record = PetWirelessPCMContinuity()
        var time: UInt64 = 1_000_000
        _ = record.accept(captured: time, sampleCount: 160)
        for _ in 0..<6 {
            XCTAssertEqual(record.accept(captured: time + 20_000, sampleCount: 160,
                                         successorUS: time + 30_000), .deliver(missingSamples: 160))
            time += 30_000
            XCTAssertEqual(record.accept(captured: time, sampleCount: 160), .deliver(missingSamples: 0))
        }
        XCTAssertEqual(record.accept(captured: time + 20_000, sampleCount: 160), .awaitSuccessor)
        XCTAssertEqual(record.accept(captured: time + 20_000, sampleCount: 160,
                                     successorUS: time + 30_000), .interrupted)
        for _ in 0..<101 {
            time += 10_000
            XCTAssertEqual(record.accept(captured: time, sampleCount: 160), .deliver(missingSamples: 0))
        }
        XCTAssertEqual(record.accept(captured: time + 20_000, sampleCount: 160,
                                     successorUS: time + 30_000), .deliver(missingSamples: 160))
    }

    /// Invalid or reversed source times cannot overflow arithmetic or become a huge silence allocation.
    func testInvalidSuccessorAndSampleCountsAreRejected() {
        for successor: UInt64 in [0, 1_015_000, UInt64.max] {
            var record = PetWirelessPCMContinuity()
            _ = record.accept(captured: 1_000_000, sampleCount: 160)
            XCTAssertEqual(record.accept(captured: 1_016_000, sampleCount: 160,
                                         successorUS: successor), .interrupted)
            XCTAssertEqual(record.receivedPackets, 1)
            XCTAssertEqual(record.missingSamples, 0)
        }
        var record = PetWirelessPCMContinuity()
        XCTAssertEqual(record.accept(captured: 0, sampleCount: 160), .interrupted)
        XCTAssertEqual(record.accept(captured: UInt64.max, sampleCount: 160), .interrupted)
        XCTAssertEqual(record.accept(captured: 1_000_000, sampleCount: 0), .interrupted)
        XCTAssertEqual(record.accept(captured: 1_000_000, sampleCount: Int.max), .interrupted)
    }

    /// The lookahead expectation uses this packet's actual duration, not a fixed packet size.
    func testSuccessorUsesActualPacketDuration() {
        var record = PetWirelessPCMContinuity()
        XCTAssertEqual(record.accept(captured: 1_000_000, sampleCount: 320), .deliver(missingSamples: 0))
        XCTAssertEqual(record.accept(captured: 1_026_000, sampleCount: 320,
                                     successorUS: 1_040_000), .deliver(missingSamples: 0))
        XCTAssertEqual(record.accept(captured: 1_040_000, sampleCount: 320), .deliver(missingSamples: 0))
    }
}
