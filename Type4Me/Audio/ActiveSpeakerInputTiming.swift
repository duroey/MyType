import Foundation

/// Immutable model cadence selected once for the actual camera source.
///
/// LR-ASD scales MFCC window/hop durations by 25 / videoFPS. This changes
/// feature timing, not PCM samples or the USB camera's requested frame rate.
enum ActiveSpeakerInputTiming: Int, CaseIterable, Sendable {
    case standard25 = 25
    case companion20 = 20

    var videoFrameInterval: TimeInterval { 1 / Double(rawValue) }
    var audioFrameLength: Int { ActiveSpeakerWindow.audioFrameLength * Self.standard25.rawValue / rawValue }
    var audioFrameStep: Int { ActiveSpeakerWindow.audioFrameStep * Self.standard25.rawValue / rawValue }

    /// Counts the original contiguous PCM samples required by this feature cadence.
    ///
    /// Args:
    ///   window: Explicit model tensor contract, independent of source cadence.
    /// Returns:
    ///   Exact sample count without padding, repeating or resampling input audio.
    func sampleCount(for window: ActiveSpeakerWindow) -> Int {
        sampleCount(forVideoFrames: window.rawValue)
    }

    func sampleCount(forVideoFrames count: Int) -> Int {
        (count * ActiveSpeakerWindow.audioFramesPerVideoFrame - 1) * audioFrameStep + audioFrameLength
    }
}
