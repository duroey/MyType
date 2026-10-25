import Foundation
import XCTest
@testable import Type4Me

final class LearnedCorrectionReferenceStorageTests: XCTestCase {
    func testAtomicPrivateRoundTripAndMissingFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("references.json")
        XCTAssertEqual(try LearnedCorrectionReferenceStorage.load(from: url), [])
        let reference = LearnedCorrectionReference(wrongText: "加号", correctedText: "佳豪", bundleIdentifier: "test")
        try LearnedCorrectionReferenceStorage.save([reference], to: url)
        XCTAssertEqual(try LearnedCorrectionReferenceStorage.load(from: url), [reference])
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        try LearnedCorrectionReferenceStorage.save([], to: url)
        XCTAssertEqual(try LearnedCorrectionReferenceStorage.load(from: url), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["references.json"])
    }

    func testMalformedOrOversizedDataDoesNotBecomeAnEmptyTable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("references.json")
        try Data("invalid".utf8).write(to: url)
        XCTAssertThrowsError(try LearnedCorrectionReferenceStorage.load(from: url))
        var config = ProperNounReferenceConfiguration()
        config.maximumReferenceFileBytes = 8
        try Data(repeating: 32, count: 9).write(to: url)
        XCTAssertThrowsError(try LearnedCorrectionReferenceStorage.load(from: url, configuration: config))
        XCTAssertEqual(try Data(contentsOf: url), Data(repeating: 32, count: 9))
    }

    func testOverCapacitySavePreservesPreviousTable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("references.json")
        let reference = LearnedCorrectionReference(wrongText: "ghosty", correctedText: "Ghostty", bundleIdentifier: "test")
        try LearnedCorrectionReferenceStorage.save([reference], to: url)
        var config = ProperNounReferenceConfiguration()
        config.maximumStoredReferences = 1
        XCTAssertThrowsError(try LearnedCorrectionReferenceStorage.save([reference, reference], to: url, configuration: config))
        XCTAssertEqual(try LearnedCorrectionReferenceStorage.load(from: url), [reference])
    }
}
