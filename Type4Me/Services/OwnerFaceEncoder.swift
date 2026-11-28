import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import Vision

/// Native, caller-serialized identity encoder; never saves camera frames or downloads models.
final class OwnerFaceEncoder {
    static let modelVersion = OwnerFaceSettings.modelVersion
    static let dimension = OwnerFaceSettings.dimension
    static let inputSide = 112
    static let inputChannels = 3

    enum Failure: Error {
        case modelMissing
        case invalidModelContract
        case invalidLandmarks
        case unsupportedPixelBuffer
        case invalidEmbedding
    }

    private let suppliedModelURL: URL?
    private var model: MLModel?

    /// Creates a dormant encoder; tests may supply an isolated compiled model resource.
    ///
    /// Args:
    ///   modelURL: Compiled model URL, or nil to resolve the application resource.
    init(modelURL: URL? = nil) {
        suppliedModelURL = modelURL
    }

    /// Loads and validates the immutable local model on the caller's serial worker.
    ///
    /// Throws:
    ///   A missing-resource, tensor-contract or Core ML loading error.
    func prepare() throws {
        guard model == nil else { return }
        guard let url = suppliedModelURL ?? Bundle.main.url(
            forResource: "OwnerFace", withExtension: "mlmodelc", subdirectory: "OwnerFace"
        ) else { throw Failure.modelMissing }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        guard loaded.modelDescription.inputDescriptionsByName["face_rgb"]?
            .multiArrayConstraint?.shape.map(\.intValue) == [1, Self.inputChannels, Self.inputSide, Self.inputSide],
              loaded.modelDescription.outputDescriptionsByName["embedding"]?
            .multiArrayConstraint?.shape.map(\.intValue) == [1, Self.dimension],
              (loaded.modelDescription.metadata[.creatorDefinedKey] as? [String: String])?["model_version"]
                == Self.modelVersion else { throw Failure.invalidModelContract }
        model = loaded
    }

    /// Encodes only the supplied face using five-landmark alignment and raw RGB pixels.
    ///
    /// Args:
    ///   cvPixelBuffer: Upright, unmirrored BGRA camera image retained by the caller.
    ///   face: Selected Vision face rectangle in lower-left normalized image coordinates.
    ///   landmarks: Landmarks belonging to this exact face and camera frame.
    /// Returns:
    ///   Finite, L2-normalized identity vector suitable for cosine matching.
    /// Throws:
    ///   Invalid image/landmark, model loading or model inference errors.
    func encode(cvPixelBuffer: CVPixelBuffer, face: VNFaceObservation,
                landmarks: VNFaceLandmarks2D) throws -> [Float] {
        let size = CGSize(width: CVPixelBufferGetWidth(cvPixelBuffer), height: CVPixelBufferGetHeight(cvPixelBuffer))
        guard let points = OwnerFaceAlignment.imagePoints(face: face.boundingBox, landmarks: landmarks,
                                                         imageSize: size) else {
            throw Failure.invalidLandmarks
        }
        return try encode(cvPixelBuffer: cvPixelBuffer, facePoints: points)
    }

    /// Encodes a face using image-space alignment points from this exact frame.
    func encode(cvPixelBuffer: CVPixelBuffer, facePoints: [CGPoint]) throws -> [Float] {
        guard let transform = OwnerFaceAlignment.similarityTransform(source: facePoints) else {
            throw Failure.invalidLandmarks
        }
        return try encode(alignedRGB: OwnerFaceAlignment.alignedRGB(
            pixelBuffer: cvPixelBuffer, transform: transform
        ))
    }

    /// Runs the fixed tensor contract independently of capture for isolated model checks.
    ///
    /// Args:
    ///   alignedRGB: Planar RGB values in 0...255, already aligned to 112 by 112 pixels.
    /// Returns:
    ///   L2-normalized face vector with exactly 512 components.
    /// Throws:
    ///   A malformed input, unavailable model or nonfinite/zero-output error.
    func encode(alignedRGB: [Float]) throws -> [Float] {
        let count = Self.inputChannels * Self.inputSide * Self.inputSide
        guard alignedRGB.count == count,
              alignedRGB.allSatisfy({ $0.isFinite && (0...255).contains($0) }) else {
            throw Failure.unsupportedPixelBuffer
        }
        try prepare()
        guard let model else { throw Failure.modelMissing }
        let array = try MLMultiArray(shape: [1, NSNumber(value: Self.inputChannels),
                                            NSNumber(value: Self.inputSide), NSNumber(value: Self.inputSide)],
                                    dataType: .float32)
        alignedRGB.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                array.dataPointer.assumingMemoryBound(to: Float.self).update(from: base, count: count)
            }
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["face_rgb": MLFeatureValue(multiArray: array)])
        let result = try model.prediction(from: features)
        guard let output = result.featureValue(for: "embedding")?.multiArrayValue,
              output.count == Self.dimension else { throw Failure.invalidEmbedding }
        let raw = (0..<Self.dimension).map { output[$0].floatValue }
        guard let normalized = Self.normalized(raw) else { throw Failure.invalidEmbedding }
        return normalized
    }

    /// Normalizes model vectors while refusing invalid components or degenerate norms.
    ///
    /// Args:
    ///   values: Raw model output, never an identity decision by itself.
    /// Returns:
    ///   A finite unit vector, or nil for invalid input.
    static func normalized(_ values: [Float]) -> [Float]? {
        guard values.count == dimension, values.allSatisfy(\.isFinite) else { return nil }
        let squaredNorm = values.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard squaredNorm.isFinite, squaredNorm > Double.ulpOfOne else { return nil }
        let norm = sqrt(squaredNorm)
        return values.map { Float(Double($0) / norm) }
    }
}

/// Pure alignment geometry matching the orientation-preserving ArcFace five-point contract.
enum OwnerFaceAlignment {
    /// Shared ArcFace training coordinates for an upright 112-square face image.
    static let referencePoints: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]
    static let minimumEyeSeparation: CGFloat = 6

    /// Converts Vision features to image-left eye, image-right eye, nose and mouth corners.
    ///
    /// Args:
    ///   face: Face rectangle relative to the lower-left image origin.
    ///   landmarks: The selected face's Vision landmarks from the same image.
    ///   imageSize: Original camera pixel dimensions.
    /// Returns:
    ///   Five image-space landmarks in ArcFace order, or nil for missing/degenerate features.
    static func imagePoints(face: CGRect, landmarks: VNFaceLandmarks2D,
                            imageSize: CGSize) -> [CGPoint]? {
        guard face.minX.isFinite, face.minY.isFinite, face.width.isFinite, face.height.isFinite,
              face.width > 0, face.height > 0, imageSize.width > 0, imageSize.height > 0 else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let region else { return [] }
            return region.normalizedPoints.map { point in
                CGPoint(x: (face.minX + point.x * face.width) * imageSize.width,
                        y: (1 - face.minY - point.y * face.height) * imageSize.height)
            }
        }
        func center(_ points: [CGPoint]) -> CGPoint? {
            guard !points.isEmpty, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                           y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
        }
        guard let firstEye = center(points(landmarks.leftEye)),
              let secondEye = center(points(landmarks.rightEye)) else { return nil }
        let eyes = [firstEye, secondEye].sorted { $0.x < $1.x }
        let horizontal = CGPoint(x: eyes[1].x - eyes[0].x, y: eyes[1].y - eyes[0].y)
        guard hypot(horizontal.x, horizontal.y) >= minimumEyeSeparation else { return nil }
        let downward = CGPoint(x: -horizontal.y, y: horizontal.x)
        let crest = points(landmarks.noseCrest)
        let lips = points(landmarks.outerLips)
        guard crest.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              lips.count >= 4, lips.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let nose = crest.max(by: {
                  $0.x * downward.x + $0.y * downward.y < $1.x * downward.x + $1.y * downward.y
              }),
              let leftMouth = lips.min(by: {
                  $0.x * horizontal.x + $0.y * horizontal.y < $1.x * horizontal.x + $1.y * horizontal.y
              }),
              let rightMouth = lips.max(by: {
                  $0.x * horizontal.x + $0.y * horizontal.y < $1.x * horizontal.x + $1.y * horizontal.y
              }) else { return nil }
        return [eyes[0], eyes[1], nose, leftMouth, rightMouth]
    }

    /// Fits a nonreflecting similarity transform using all five landmarks.
    ///
    /// Args:
    ///   source: Five image-space points in the same order as referencePoints.
    /// Returns:
    ///   Source-to-aligned transform, or nil for nonfinite/degenerate geometry.
    static func similarityTransform(source: [CGPoint]) -> CGAffineTransform? {
        guard source.count == referencePoints.count,
              source.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let count = CGFloat(source.count)
        let sourceCenter = CGPoint(x: source.map(\.x).reduce(0, +) / count,
                                   y: source.map(\.y).reduce(0, +) / count)
        let targetCenter = CGPoint(x: referencePoints.map(\.x).reduce(0, +) / count,
                                   y: referencePoints.map(\.y).reduce(0, +) / count)
        var denominator: CGFloat = 0
        var dot: CGFloat = 0
        var cross: CGFloat = 0
        for (sourcePoint, targetPoint) in zip(source, referencePoints) {
            let sx = sourcePoint.x - sourceCenter.x, sy = sourcePoint.y - sourceCenter.y
            let tx = targetPoint.x - targetCenter.x, ty = targetPoint.y - targetCenter.y
            denominator += sx * sx + sy * sy
            dot += sx * tx + sy * ty
            cross += sx * ty - sy * tx
        }
        guard denominator.isFinite, denominator > CGFloat.ulpOfOne else { return nil }
        let a = dot / denominator, b = cross / denominator
        let determinant = a * a + b * b
        guard a.isFinite, b.isFinite, determinant > CGFloat.ulpOfOne else { return nil }
        return CGAffineTransform(a: a, b: b, c: -b, d: a,
            tx: targetCenter.x - a * sourceCenter.x + b * sourceCenter.y,
            ty: targetCenter.y - b * sourceCenter.x - a * sourceCenter.y)
    }

    /// Warps BGRA into fixed planar RGB with bilinear sampling and black borders.
    ///
    /// Args:
    ///   pixelBuffer: Read-only camera image with no ownership transfer.
    ///   transform: Source-to-aligned transform fitted from the same image.
    /// Returns:
    ///   RGB channel planes in 0...255; no image is stored on disk.
    /// Throws:
    ///   An unsupported/invalid pixel-buffer error.
    static func alignedRGB(pixelBuffer: CVPixelBuffer, transform: CGAffineTransform) throws -> [Float] {
        let coefficients = [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
        guard coefficients.allSatisfy(\.isFinite),
              abs(transform.a * transform.d - transform.b * transform.c) > CGFloat.ulpOfOne,
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            throw OwnerFaceEncoder.Failure.unsupportedPixelBuffer
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, rowBytes >= width * 4,
              let address = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw OwnerFaceEncoder.Failure.unsupportedPixelBuffer
        }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        let inverse = transform.inverted()
        let side = OwnerFaceEncoder.inputSide
        let plane = side * side
        var result = [Float](repeating: 0, count: plane * OwnerFaceEncoder.inputChannels)
        func channel(_ x: Int, _ y: Int, _ offset: Int) -> Float {
            guard x >= 0, y >= 0, x < width, y < height else { return 0 }
            return Float(bytes[y * rowBytes + x * 4 + offset])
        }
        for y in 0..<side {
            for x in 0..<side {
                let source = CGPoint(x: x, y: y).applying(inverse)
                guard source.x.isFinite, source.y.isFinite,
                      source.x > -2, source.y > -2,
                      source.x < CGFloat(width + 1), source.y < CGFloat(height + 1) else { continue }
                let x0 = Int(floor(source.x)), y0 = Int(floor(source.y))
                let fx = Float(source.x - CGFloat(x0)), fy = Float(source.y - CGFloat(y0))
                for (planeIndex, offset) in [2, 1, 0].enumerated() {
                    let top = channel(x0, y0, offset) * (1 - fx) + channel(x0 + 1, y0, offset) * fx
                    let bottom = channel(x0, y0 + 1, offset) * (1 - fx) + channel(x0 + 1, y0 + 1, offset) * fx
                    // Rounding at saturated pixels can slightly exceed the byte range.
                    let value = top * (1 - fy) + bottom * fy
                    result[planeIndex * plane + y * side + x] = min(Float(UInt8.max), max(0, value))
                }
            }
        }
        return result
    }
}
