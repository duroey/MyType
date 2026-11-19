import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// Keeps untimed preview/attention separate from synchronized speaker evidence.
enum PetWirelessVideoTimestamp {
    /// Validates source time when supplied, otherwise bounds only local preview latency.
    /// Args: timing: Sensor capture time; receivedAt: Local arrival; now: Consumer uptime;
    ///   maximumAge: Existing visual freshness limit.
    /// Returns: Analysis time, or nil for stale, future or invalid clock metadata.
    static func resolve(timing: CapturedAudioFrameTiming?, receivedAt: TimeInterval,
                        now: TimeInterval, maximumAge: TimeInterval) -> TimeInterval? {
        guard receivedAt.isFinite, now.isFinite, receivedAt <= now,
              now - receivedAt <= maximumAge else { return nil }
        if let timing {
            guard let capturedAt = timing.capturedAt, capturedAt <= now,
                  now - capturedAt <= maximumAge else { return nil }
            return capturedAt
        }
        return receivedAt
    }
}

/// Shared camera decoding for the visual worker and an explicitly requested preview.
enum PetWirelessCameraDecoder {
    static let maximumJPEGBytes = 256 * 1_024
    static let maximumPixels = 640 * 480
    static let maximumDimension = 640

    /// Decodes one complete, bounded JPEG without writing it to disk.
    /// Args: data: One complete sensor JPEG, after the transport header is removed.
    /// Returns: The decoded image, or nil for unsupported, truncated or oversized input.
    static func decodeImage(_ data: Data) -> CGImage? {
        guard data.count >= 4, data.count <= maximumJPEGBytes,
              data.starts(with: [0xFF, 0xD8]), data.suffix(2).elementsEqual([0xFF, 0xD9]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maximumDimension, height <= maximumDimension,
              width * height <= maximumPixels else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Produces the unmirrored BGRA format already consumed by the visual analysis pipeline.
    /// Args: data: One complete JPEG, with the same limits as the preview decoder.
    /// Returns: An owned pixel buffer or nil on invalid input/allocation failure.
    static func decodeJPEG(_ data: Data) -> CVPixelBuffer? {
        guard let image = decodeImage(data) else { return nil }
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true,
                          kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
                                  kCVPixelFormatType_32BGRA, attributes, &pixels) == kCVReturnSuccess,
              let pixels, CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let address = CVPixelBufferGetBaseAddress(pixels),
              let context = CGContext(data: address, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
}
