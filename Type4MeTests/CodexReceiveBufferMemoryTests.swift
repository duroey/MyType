import Darwin
import Foundation
import os
import XCTest
@testable import Type4Me

final class CodexReceiveBufferMemoryTests: XCTestCase {
    private enum Limits {
        static let compactionBytes = 65_536
        static let sustainedBytes = 134_217_728
        static let allowedAllocationGrowth = 33_554_432
        static let warmupFrames = 256
        static let sampleFrames = 256
    }

    /// Parsing the last frame must release its backing allocation, not retain an empty slice.
    func testFullyConsumedFrameReleasesBackingAllocation() throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        var buffer = tracked(frame(payloadBytes: 4_096), releases: releases)
        try autoreleasepool {
            XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 8_192)?["id"] as? Int, 1)
        }
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.startIndex, 0)
        XCTAssertEqual(releases.withLock { $0 }, 1)
    }

    /// A small next-header fragment must not keep a much larger consumed frame alive.
    func testCompactionReleasesBackingWhilePreservingPartialHeader() throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let packet = frame(payloadBytes: Limits.compactionBytes)
        var buffer = tracked(packet + Data([8, 0]), releases: releases)
        try autoreleasepool {
            XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)?["id"] as? Int, 1)
        }
        XCTAssertEqual(buffer, Data([8, 0]))
        XCTAssertEqual(buffer.startIndex, 0)
        XCTAssertEqual(releases.withLock { $0 }, 1)
        buffer.append(contentsOf: [0, 0])
        buffer.append(Data("{\"id\":2}".utf8))
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)?["id"] as? Int, 2)
        XCTAssertTrue(buffer.isEmpty)
    }

    /// A large coalesced queue is compacted geometrically, rather than copied after every frame.
    func testCoalescedQueueAvoidsCopyingLargerTailAfterEveryFrame() throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let packet = frame(payloadBytes: Limits.compactionBytes)
        var buffer = tracked(packet + packet + packet, releases: releases)
        _ = try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)
        XCTAssertEqual(buffer.startIndex, packet.count)
        XCTAssertEqual(releases.withLock { $0 }, 0)
        _ = try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)
        XCTAssertEqual(buffer.count, packet.count)
        XCTAssertEqual(buffer.startIndex, 0)
        XCTAssertEqual(releases.withLock { $0 }, 1)
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)?["id"] as? Int, 1)
        XCTAssertTrue(buffer.isEmpty)
    }

    /// Draining an oversized payload must release whole read chunks even when no JSON is returned.
    func testOversizedDrainReleasesConsumedBackingBeforeNextRead() throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let declaredBytes = 2 * Limits.compactionBytes
        var data = header(declaredBytes)
        data.append(Data(repeating: 120, count: Limits.compactionBytes))
        var buffer = tracked(data, releases: releases)
        var remaining = 0
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                     discardRemainingBytes: &remaining))
        XCTAssertEqual(remaining, Limits.compactionBytes)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.startIndex, 0)
        XCTAssertEqual(releases.withLock { $0 }, 1)
        buffer.append(Data(repeating: 120, count: Limits.compactionBytes))
        buffer.append(frame(payloadBytes: 32))
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                       discardRemainingBytes: &remaining)?["id"] as? Int, 1)
        XCTAssertEqual(remaining, 0)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.startIndex, 0)
    }

    /// An oversized header alone must also release its exhausted buffer before the payload arrives.
    func testOversizedHeaderResetsEmptyStorage() throws {
        var buffer = header(2_048)
        var remaining = 0
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                     discardRemainingBytes: &remaining))
        XCTAssertEqual(remaining, 2_048)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.startIndex, 0)
    }

    /// Reclamation must not consume malformed JSON or unsupported root objects.
    func testInvalidJSONPreservesBytesAndReadPosition() {
        for body in [Data("invalid".utf8), Data("[]".utf8)] {
            let original = header(body.count) + body
            var buffer = original
            XCTAssertThrowsError(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024))
            XCTAssertEqual(buffer, original)
            XCTAssertEqual(buffer.startIndex, 0)
        }
    }

    /// Cumulative complete-frame traffic must not become cumulative live allocation.
    func testSustainedCompleteFramesKeepLiveAllocationBounded() throws {
        try verifySustainedStream(retainingPartialHeader: false)
    }

    /// A stream that always leaves two next-header bytes must also reclaim consumed prefixes.
    func testSustainedPartialHeadersKeepLiveAllocationBounded() throws {
        try verifySustainedStream(retainingPartialHeader: true)
    }

    /// Exercises the real parser against a bounded synthetic stream without opening a socket.
    ///
    /// Args:
    ///   retainingPartialHeader: Whether every successful read leaves the next frame's first two bytes.
    /// Raises:
    ///   Error: Synthetic data was not parsed successfully.
    private func verifySustainedStream(retainingPartialHeader: Bool) throws {
        let packet = frame(payloadBytes: retainingPartialHeader ? 8_192 : Limits.compactionBytes)
        let chunk = retainingPartialHeader ? packet.dropFirst(2) + packet.prefix(2) : packet
        var buffer = retainingPartialHeader ? Data(packet.prefix(2)) : Data()
        let iterations = max(Limits.warmupFrames + Limits.sampleFrames, Limits.sustainedBytes / packet.count)
        var baseline = 0
        var peakGrowth = 0
        var largestPrefix = 0
        for index in 0..<iterations {
            try autoreleasepool {
                buffer.append(chunk)
                let object = try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: packet.count)
                XCTAssertEqual(object?["id"] as? Int, 1)
            }
            largestPrefix = max(largestPrefix, buffer.startIndex)
            if index == Limits.warmupFrames - 1 { baseline = liveAllocatedBytes() }
            if index >= Limits.warmupFrames, (index + 1).isMultiple(of: Limits.sampleFrames) {
                peakGrowth = max(peakGrowth, liveAllocatedBytes() - baseline)
            }
        }
        peakGrowth = max(peakGrowth, liveAllocatedBytes() - baseline)
        XCTAssertEqual(buffer.count, retainingPartialHeader ? 2 : 0)
        XCTAssertLessThan(largestPrefix, Limits.compactionBytes)
        XCTAssertLessThan(peakGrowth, Limits.allowedAllocationGrowth,
                          "Active allocations grew with cumulative bytes, despite a nearly empty receive buffer")
        print("Codex receive memory: fragmented=\(retainingPartialHeader) bytes=\(iterations * packet.count) "
              + "peakLiveGrowth=\(peakGrowth) largestConsumedPrefix=\(largestPrefix)")
    }

    /// Reads live malloc allocations rather than RSS, which can include cached allocator pages.
    ///
    /// Returns:
    ///   Current bytes in use across malloc zones in this test process.
    private func liveAllocatedBytes() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }

    /// Builds an independently owned allocation with an observable release callback.
    ///
    /// Args:
    ///   contents: Nonempty synthetic bytes copied into this allocation.
    ///   releases: Counter incremented when the original backing storage is freed.
    /// Returns:
    ///   Data whose deallocator provides direct evidence of storage reclamation.
    private func tracked(_ contents: Data, releases: OSAllocatedUnfairLock<Int>) -> Data {
        let allocation = UnsafeMutableRawPointer.allocate(byteCount: contents.count, alignment: 1)
        contents.copyBytes(to: allocation.assumingMemoryBound(to: UInt8.self), count: contents.count)
        return Data(bytesNoCopy: allocation, count: contents.count, deallocator: .custom { pointer, _ in
            pointer.deallocate()
            releases.withLock { $0 += 1 }
        })
    }

    /// Creates a repeatable JSON object with a little-endian length prefix.
    ///
    /// Args:
    ///   payloadBytes: Number of ASCII characters in its synthetic payload.
    /// Returns:
    ///   One complete framed message containing no user data.
    private func frame(payloadBytes: Int) -> Data {
        let body = Data(("{\"id\":1,\"payload\":\"" + String(repeating: "x", count: payloadBytes) + "\"}").utf8)
        return header(body.count) + body
    }

    /// Encodes a payload length without alignment assumptions.
    ///
    /// Args:
    ///   size: Synthetic JSON or oversized-payload length.
    /// Returns:
    ///   Four-byte little-endian frame header.
    private func header(_ size: Int) -> Data {
        var size = UInt32(size).littleEndian
        return withUnsafeBytes(of: &size) { Data($0) }
    }
}
