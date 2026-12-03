import AVFoundation

struct LookToSpeakCameraFormat {
    let width: Int32
    let height: Int32
    let frameDuration: CMTime

    // VGA is the existing capture resolution for face recognition and lip landmarks.
    private var meetsFaceResolution: Bool { min(width, height) >= 480 && max(width, height) >= 640 }
    private var pixels: Int64 { Int64(width) * Int64(height) }

    func isPreferred(to other: Self, target: CMTime?) -> Bool {
        if meetsFaceResolution != other.meetsFaceResolution { return meetsFaceResolution }
        if frameDuration != other.frameDuration {
            if let target, frameDuration <= target, other.frameDuration <= target {
                return frameDuration > other.frameDuration
            }
            return frameDuration < other.frameDuration
        }
        return meetsFaceResolution ? pixels < other.pixels : pixels > other.pixels
    }

    /// Pick the slowest supported rate that supplies distinct frames on the model grid.
    /// A nil target preserves the companion camera's existing capture negotiation.
    static func frameDuration(in ranges: [ClosedRange<CMTime>], target: CMTime?) -> CMTime? {
        let fastest = ranges.map(\.lowerBound).min()
        guard let target else { return fastest }
        return ranges.filter { $0.lowerBound <= target }.map { min(target, $0.upperBound) }.max() ?? fastest
    }

    static func preferred(for device: AVCaptureDevice, inputTiming: ActiveSpeakerInputTiming) -> (format: AVCaptureDevice.Format, mode: Self)? {
        let target = inputTiming == .standard25 ? CMTime(value: 1, timescale: Int32(inputTiming.rawValue)) : nil
        var best: (format: AVCaptureDevice.Format, mode: Self)?
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let ranges: [ClosedRange<CMTime>] = format.videoSupportedFrameRateRanges.compactMap { range in
                let fast = range.minFrameDuration, slow = range.maxFrameDuration
                guard fast.isNumeric, slow.isNumeric, fast > .zero, slow >= fast else { return nil }
                return fast...slow
            }
            guard size.width > 0, size.height > 0, let interval = frameDuration(in: ranges, target: target) else { continue }
            let mode = Self(width: size.width, height: size.height, frameDuration: interval)
            if let best, !mode.isPreferred(to: best.mode, target: target) { continue }
            best = (format, mode)
        }
        return best
    }
}
