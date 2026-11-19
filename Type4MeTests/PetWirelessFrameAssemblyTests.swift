import Foundation
import XCTest
@testable import Type4Me

final class PetWirelessFrameAssemblyTests: XCTestCase {
    private typealias Wire = PetWirelessProtocol

    private func chunk(_ capture: UInt64, _ total: UInt32, _ offset: UInt32, _ bytes: [UInt8]) -> Data {
        var result = Wire.timeBytes(capture)
        for word in [total, offset] {
            withUnsafeBytes(of: word.bigEndian) { result.append(contentsOf: $0) }
        }
        result.append(contentsOf: bytes)
        return result
    }

    func testEmitsOnlyACompleteImageWithItsOriginalTimestamp() {
        var assembler = PetWirelessJPEGAssembler()
        XCTAssertNil(assembler.consume(chunk(98, 5, 0, [1, 2])))
        XCTAssertNil(assembler.consume(chunk(98, 5, 2, [3])))
        XCTAssertEqual(assembler.consume(chunk(98, 5, 3, [4, 5])), Wire.timeBytes(98) + Data([1, 2, 3, 4, 5]))
        XCTAssertNil(assembler.consume(chunk(98, 5, 3, [4, 5])))
    }

    func testReplacedAbandonedAndMalformedFramesCannotMixAcrossPictures() {
        var assembler = PetWirelessJPEGAssembler()
        XCTAssertNil(assembler.consume(chunk(98, 5, 0, [1, 2])))
        XCTAssertNil(assembler.consume(chunk(100, 4, 0, [6])))
        XCTAssertEqual(assembler.consume(chunk(100, 4, 1, [7, 8, 9])), Wire.timeBytes(100) + Data([6, 7, 8, 9]))
        XCTAssertNil(assembler.consume(chunk(101, 4, 0, [1])))
        XCTAssertNil(assembler.consume(chunk(101, 4, 2, [2])))
        XCTAssertNil(assembler.consume(chunk(101, 4, 1, [2, 3, 4])))
        XCTAssertNil(assembler.consume(chunk(103, 4, 0, [1])))
        assembler.reset()
        XCTAssertNil(assembler.consume(chunk(103, 4, 1, [2, 3, 4])))
        XCTAssertNil(assembler.consume(chunk(104, UInt32.max, 0, [3, 4])))
        XCTAssertNil(assembler.consume(chunk(104, 4, UInt32.max, [3, 4])))
        XCTAssertNil(assembler.consume(chunk(105, 5, 0, [])))
        XCTAssertNil(assembler.consume(chunk(106, 6, 0, [1, 2, 3, 4])))
        XCTAssertNil(assembler.consume(chunk(106, 5, 4, [5])))
        XCTAssertNil(assembler.consume(chunk(107, 2_049, 0, Array(repeating: 1, count: 2_049))))
        XCTAssertNil(assembler.consume(chunk(0, 4, 0, [1, 2, 3, 4])))
    }

    func testBoardReportDecodesSignedTlsErrorsAndCountsWithoutAnyMedia() throws {
        var body = Data([1, 9, 8, 0])
        for field: UInt32 in [2, 48_291, 1_550, 320, 1_040, UInt32(bitPattern: -76), 0] {
            withUnsafeBytes(of: field.bigEndian) { body.append(contentsOf: $0) }
        }
        let report = try XCTUnwrap(PetWirelessSessionReport(body))
        XCTAssertEqual(report.reason, "tlsWrite")
        XCTAssertEqual(report.sessionCount, 2)
        XCTAssertEqual(report.durationMS, 48_291)
        XCTAssertEqual(report.sinceProgressMS, 1_550)
        XCTAssertEqual(report.sentBytes, 320)
        XCTAssertEqual(report.frameBytes, 1_040)
        XCTAssertEqual(report.tlsError, -76)
        XCTAssertEqual(report.wifiReason, 0)
        XCTAssertNil(PetWirelessSessionReport(Data(body.dropLast())))
        body[0] = 2
        XCTAssertNil(PetWirelessSessionReport(body))
    }
}
