import CoreGraphics
import CoreML
import CoreVideo
import XCTest
@testable import Type4Me

final class OwnerFaceEncoderTests: XCTestCase {
    /// All five reference landmarks remain exact after rotation, translation and scale.
    func testFivePointAlignmentRecoversPoseTransform() throws {
        let angle: CGFloat = 0.31
        let scale: CGFloat = 2.4
        let sourceTransform = CGAffineTransform(
            a: scale * cos(angle), b: scale * sin(angle),
            c: -scale * sin(angle), d: scale * cos(angle), tx: 141, ty: 73
        )
        let source = OwnerFaceAlignment.referencePoints.map { $0.applying(sourceTransform) }
        let recovered = try XCTUnwrap(OwnerFaceAlignment.similarityTransform(source: source))
        for (point, expected) in zip(source, OwnerFaceAlignment.referencePoints) {
            let aligned = point.applying(recovered)
            XCTAssertEqual(aligned.x, expected.x, accuracy: 1e-7)
            XCTAssertEqual(aligned.y, expected.y, accuracy: 1e-7)
        }
        XCTAssertGreaterThan(recovered.a * recovered.d - recovered.b * recovered.c, 0)
    }

    /// Missing, nonfinite and collapsed landmarks never produce a usable transform.
    func testDegenerateAlignmentIsRejected() {
        XCTAssertNil(OwnerFaceAlignment.similarityTransform(source: []))
        XCTAssertNil(OwnerFaceAlignment.similarityTransform(source: Array(repeating: .zero, count: 5)))
        var invalid = OwnerFaceAlignment.referencePoints
        invalid[2].x = .nan
        XCTAssertNil(OwnerFaceAlignment.similarityTransform(source: invalid))
    }

    /// Native image preprocessing preserves RGB plane order and pads outside pixels with black.
    func testBGRAWarpPreservesChannelsAndBlackBorder() throws {
        let buffer = try makeBuffer(width: 112, height: 112)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<112 {
            for x in 0..<112 {
                let index = y * rowBytes + x * 4
                address[index] = 17
                address[index + 1] = 73
                address[index + 2] = 201
                address[index + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let rgb = try OwnerFaceAlignment.alignedRGB(pixelBuffer: buffer, transform: .identity)
        let plane = 112 * 112
        XCTAssertEqual(rgb.count, 3 * plane)
        XCTAssertTrue(rgb[..<plane].allSatisfy { $0 == 201 })
        XCTAssertTrue(rgb[plane..<(2 * plane)].allSatisfy { $0 == 73 })
        XCTAssertTrue(rgb[(2 * plane)...].allSatisfy { $0 == 17 })
        let translated = try OwnerFaceAlignment.alignedRGB(
            pixelBuffer: buffer, transform: CGAffineTransform(translationX: 4, y: 0)
        )
        XCTAssertEqual(translated[0], 0)
        XCTAssertEqual(translated[4], 201)
    }

    /// Exact fractional sampling prevents spatial offsets from silently changing embeddings.
    func testBilinearSamplingUsesInverseAlignment() throws {
        let buffer = try makeBuffer(width: 112, height: 112)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<112 {
            for x in 0..<112 {
                let index = y * rowBytes + x * 4
                address[index] = 0
                address[index + 1] = UInt8(y)
                address[index + 2] = UInt8(x)
                address[index + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let rgb = try OwnerFaceAlignment.alignedRGB(pixelBuffer: buffer,
            transform: CGAffineTransform(translationX: -0.5, y: -0.25))
        XCTAssertEqual(rgb[20 * 112 + 10], 10.5, accuracy: 1e-6)
        XCTAssertEqual(rgb[112 * 112 + 20 * 112 + 10], 20.25, accuracy: 1e-6)
    }

    /// Fractional alignment must keep valid saturated pixels inside the model's byte-valued domain.
    func testFractionalAlignmentKeepsSaturatedPixelsWithinModelInputRange() throws {
        let buffer = try makeBuffer(width: 128, height: 128)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let byteCount = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
        for index in 0..<byteCount { address[index] = UInt8.max }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let transforms = [
            CGAffineTransform(translationX: -0.00007, y: -0.25),
            CGAffineTransform(translationX: -0.25, y: -0.75),
            CGAffineTransform(rotationAngle: 0.1),
        ]
        for transform in transforms {
            let rgb = try OwnerFaceAlignment.alignedRGB(pixelBuffer: buffer, transform: transform)
            XCTAssertTrue(rgb.allSatisfy { $0.isFinite && (0...Float(UInt8.max)).contains($0) })
            let interior = 50 * OwnerFaceEncoder.inputSide + 50
            for channel in 0..<OwnerFaceEncoder.inputChannels {
                XCTAssertEqual(rgb[channel * OwnerFaceEncoder.inputSide * OwnerFaceEncoder.inputSide + interior],
                               Float(UInt8.max), accuracy: 1e-5)
            }
        }
    }

    /// Preprocessing bounds do not permit malformed external model inputs to bypass strict validation.
    func testModelInputStillRejectsOutOfRangeAndNonfinitePixels() {
        let encoder = OwnerFaceEncoder(modelURL: URL(fileURLWithPath: "/nonexistent-model.mlmodelc"))
        for invalid in [-Float.ulpOfOne, Float(UInt8.max).nextUp, Float.nan, Float.infinity] {
            var pixels = Array(repeating: Float(128), count: 3 * 112 * 112)
            pixels[0] = invalid
            XCTAssertThrowsError(try encoder.encode(alignedRGB: pixels)) { error in
                guard case OwnerFaceEncoder.Failure.unsupportedPixelBuffer = error else {
                    return XCTFail("Malformed pixels must fail before model loading")
                }
            }
        }
    }

    /// Profile vectors are unit length; invalid model values cannot become identity evidence.
    func testEmbeddingNormalizationRejectsMalformedValues() throws {
        let raw = Array(repeating: Float(2), count: OwnerFaceEncoder.dimension)
        let normalized = try XCTUnwrap(OwnerFaceEncoder.normalized(raw))
        XCTAssertEqual(normalized.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 1e-6)
        XCTAssertNil(OwnerFaceEncoder.normalized([]))
        XCTAssertNil(OwnerFaceEncoder.normalized(Array(repeating: 0, count: OwnerFaceEncoder.dimension)))
        var invalid = raw
        invalid[0] = .infinity
        XCTAssertNil(OwnerFaceEncoder.normalized(invalid))
    }

    /// The shipped model contract is checked using synthetic pixels, without capturing anyone.
    func testBundledModelContractAndNormalizedOutput() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = repository.appendingPathComponent("Type4Me/Resources/OwnerFace/OwnerFace.mlpackage")
        let compiled = try MLModel.compileModel(at: source)
        defer { try? FileManager.default.removeItem(at: compiled) }
        let encoder = OwnerFaceEncoder(modelURL: compiled)
        let result = try encoder.encode(alignedRGB: Array(repeating: 128, count: 3 * 112 * 112))
        XCTAssertEqual(result.count, OwnerFaceEncoder.dimension)
        XCTAssertEqual(result.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 1e-5)
    }

    /// Creates a private in-memory fixture; it neither opens capture devices nor writes media.
    ///
    /// Args:
    ///   width: Test image pixel width.
    ///   height: Test image pixel height.
    /// Returns:
    ///   Mutable BGRA fixture with the requested dimensions.
    private func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                        nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }
}
