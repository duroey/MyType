import Foundation
import XCTest
@testable import Type4Me

/// Exercises the actual Mac encoder against the C implementation pinned by this MyType checkout.
final class PetWirelessInteropTests: XCTestCase {
    func testPinnedPetReceivesTheSamePairingAndStateMessages() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let pet = repo.appendingPathComponent("hardware/pet")
        let fixture = pet.appendingPathComponent("tools/tests/pet-wireless-contract.c")
        guard FileManager.default.fileExists(atPath: pet.appendingPathComponent("device/CMakeLists.txt").path) else {
            throw XCTSkip("Initialize hardware/pet to test the paired firmware.")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let tool = temp.appendingPathComponent("pet-contract")
        let source = pet.appendingPathComponent("device/main")
        _ = try run(URL(fileURLWithPath: "/usr/bin/clang"), ["-std=c11", "-I", source.path,
            source.appendingPathComponent("pet_wireless_protocol.c").path, fixture.path, "-o", tool.path])

        let key = Data(0..<32), transaction: UInt8 = 71
        let blob = try PetWirelessProtocol.pairingBlob(ssid: "Pet 配对", password: "sample-fixture",
            host: "studio-Mac.local", key: key)
        let reports = PetWirelessProtocol.pairingReports(blob: blob, transaction: transaction)
        let receipt = try run(tool, ["hid-saved"], input: Data(reports.joined()))
        XCTAssertEqual(receipt.count, reports.count * 64)
        let last = receipt.suffix(64)
        XCTAssertEqual(Array(last.prefix(7)), [10, 80, 87, 1, 3, transaction, 0])
        XCTAssertTrue(last.dropFirst(7).allSatisfy { $0 == 0 })
        let invalid = try run(tool, ["hid"], input: Data(reports.first! + reports.last!))
        XCTAssertEqual(invalid.suffix(64).dropFirst(4).first, 4)

        let snapshot = HardwareCompanionSnapshot(pose: .listening, notice: .none, badge: .agent,
            badgeValue: 1, language: .chinese, reduceMotion: false)
        let id1 = Data(snapshot.featureReport(enabled: true, stateRevision: 7, heartbeatSequence: 9))
        var clock = PetWirelessClock()
        let ping = clock.ping(at: 4)
        let messages = PetWirelessProtocol.frame(.state, id1)
            + PetWirelessProtocol.frame(.subscriptions, Data([3])) + PetWirelessProtocol.frame(.ping, ping)
        let output = try run(tool, ["frames"], input: messages)
        let json = try output.split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        XCTAssertEqual(json.compactMap { $0["type"] as? Int }, [1, 2, 5])
        XCTAssertEqual(json.compactMap { $0["length"] as? Int }, [64, 1, 8])
        XCTAssertEqual(json.first?["payload_hex"] as? String, id1.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(json[1]["payload_hex"] as? String, "03")
        let reply = try run(tool, ["pong", "2000000"], input: ping)
        XCTAssertEqual(PetWirelessProtocol.incomingHeader(Data(reply.prefix(8)))?.0, .pong)
        XCTAssertTrue(clock.pong(Data(reply.dropFirst(8)), now: 4.02))
        guard case .captured(let timing) = clock.deliveryTime(2_000_000, now: 4.02) else { return XCTFail() }
        XCTAssertEqual(timing.capturedAt ?? 0, 4.01, accuracy: 0.00001)
    }

    /// Runs a bounded local compiler or the pinned frame parser using synthetic bytes only.
    private func run(_ program: URL, _ arguments: [String], input: Data = Data()) throws -> Data {
        let process = Process(), output = Pipe(), stdin = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = output
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: "PetContract", code: Int(process.terminationStatus)) }
        return data
    }
}
