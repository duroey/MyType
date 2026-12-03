import AVFoundation

struct LookToSpeakCameraFormat {
    let width: Int32
    let height: Int32
    let minFrameDuration: CMTime

    // VGA is the existing capture resolution for face recognition and lip landmarks.
    private var meetsFaceResolution: Bool { min(width, height) >= 480 && max(width, height) >= 640 }
    private var pixels: Int64 { Int64(width) * Int64(height) }

    func isPreferred(to other: Self) -> Bool {
        if meetsFaceResolution != other.meetsFaceResolution { return meetsFaceResolution }
        if minFrameDuration != other.minFrameDuration { return minFrameDuration < other.minFrameDuration }
        return meetsFaceResolution ? pixels < other.pixels : pixels > other.pixels
    }

    /// At standby use the slowest supported rate that still supplies the model's real frame grid.
    /// Devices with only slower modes retain their fastest available rate.
    static func frameDuration(in ranges: [ClosedRange<CMTime>], standby: Bool) -> CMTime? {
        let fastest = ranges.map(\.lowerBound).min()
        guard standby else { return fastest }
        let target = CMTime(value: 1, timescale: Int32(ActiveSpeakerInputTiming.standard25.rawValue))
        return ranges.filter { $0.lowerBound <= target }.map { min(target, $0.upperBound) }.max() ?? fastest
    }

    static func frameDuration(for format: AVCaptureDevice.Format, standby: Bool) -> CMTime? {
        let ranges: [ClosedRange<CMTime>] = format.videoSupportedFrameRateRanges.compactMap { range in
            let fast = range.minFrameDuration, slow = range.maxFrameDuration
            guard fast.isNumeric, slow.isNumeric, fast > .zero, slow >= fast else { return nil }
            return fast...slow
        }
        return frameDuration(in: ranges, standby: standby)
    }

    static func preferred(for device: AVCaptureDevice) -> (format: AVCaptureDevice.Format, mode: Self)? {
        var best: (format: AVCaptureDevice.Format, mode: Self)?
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard size.width > 0, size.height > 0,
                  let interval = format.videoSupportedFrameRateRanges.map(\.minFrameDuration)
                    .filter({ $0.isNumeric && $0 > .zero }).min() else { continue }
            let mode = Self(width: size.width, height: size.height, minFrameDuration: interval)
            if let best, !mode.isPreferred(to: best.mode) { continue }
            best = (format, mode)
        }
        return best
    }
}
