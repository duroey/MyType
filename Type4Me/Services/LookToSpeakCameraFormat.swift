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
