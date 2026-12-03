import Foundation

enum LookToSpeakCameraPhase: String, Sendable {
    case responsive, verifiedQuiet

    func analysisRate(for configuration: LookToSpeakSettings.Configuration) -> Double {
        // Four 25 fps frames between checks, with time for one late frame before freshness expires.
        let interval = 4 * ActiveSpeakerInputTiming.standard25.videoFrameInterval
        guard self == .verifiedQuiet,
              configuration.visualMaximumAge >= interval + ActiveSpeakerInputTiming.standard25.videoFrameInterval
        else { return configuration.cameraFramesPerSecond }
        return min(configuration.cameraFramesPerSecond, 1 / interval)
    }
}

/// Keeps landmark analysis responsive through the current model window after an audible PCM packet.
struct LookToSpeakSpeechActivity {
    private var lastAudibleAt: TimeInterval?

    mutating func observe(rms: Float, floor: Double, capturedAt: TimeInterval, now: TimeInterval) {
        guard floor.isFinite, floor > 0, rms.isFinite, Double(rms) >= floor,
              capturedAt.isFinite, capturedAt >= 0, now >= capturedAt,
              now - capturedAt <= ActiveSpeakerTiming.maximumCaptureAge else { return }
        lastAudibleAt = max(lastAudibleAt ?? capturedAt, capturedAt)
    }

    func phase(verifiedGaze: Bool, now: TimeInterval) -> LookToSpeakCameraPhase {
        guard verifiedGaze else { return .responsive }
        if let lastAudibleAt, now >= lastAudibleAt, now - lastAudibleAt <= ActiveSpeakerTiming.maximumCaptureAge {
            return .responsive
        }
        return .verifiedQuiet
    }
}

/// Capture-time scheduling for the first gaze vote and steady-state landmark analysis.
struct LookToSpeakAnalysisCadence {
    private var nextAnalysisAt: TimeInterval?
    private var lastAnalysisAt: TimeInterval?
    private var startupFramesRemaining: Int?

    /// The first positive identity match can use the next real camera frames immediately.
    /// Later identity renewals leave the normal analysis rate alone.
    @discardableResult
    mutating func recognizedOwner() -> Bool {
        guard startupFramesRemaining == nil else { return false }
        // Four distinct observations can settle the default eight-frame vote.
        startupFramesRemaining = 4
        return true
    }

    /// Focus or loss of a settled gaze can use the very next distinct capture.
    mutating func analyzeNextFrame() { nextAnalysisAt = nil }

    mutating func shouldAnalyze(at timestamp: TimeInterval, framesPerSecond: Double) -> Bool {
        guard timestamp.isFinite, lastAnalysisAt.map({ timestamp > $0 }) ?? true else { return false }
        let interval = 1 / framesPerSecond
        if let remaining = startupFramesRemaining, remaining > 0 {
            startupFramesRemaining = remaining - 1
            nextAnalysisAt = timestamp + interval
        } else {
            guard nextAnalysisAt.map({ timestamp >= $0 }) ?? true else { return false }
            let next = (nextAnalysisAt ?? timestamp) + interval
            nextAnalysisAt = next > timestamp ? next : timestamp + interval
        }
        lastAnalysisAt = timestamp
        return true
    }
}

/// First milestones in one focus-triggered camera request, all on the uptime clock.
struct LookToSpeakStartupTiming {
    enum Stage: String, CaseIterable, Sendable {
        case streamRequest, streamStarted, firstImage, ownerMatched, ownerFrame
        case microphone, gazeVote, synchronizedInput, visualReady, microphoneCapture
    }

    let requestedAt: TimeInterval
    let focusAt: TimeInterval?
    let clickAt: TimeInterval?
    let resumedStandby: Bool
    let ownerReadyAtFocus: Bool
    private var times: [Stage: TimeInterval] = [:]

    init(requestedAt: TimeInterval, focusAt: TimeInterval?, clickAt: TimeInterval?,
         resumedStandby: Bool = false, ownerReadyAtFocus: Bool = false) {
        self.requestedAt = requestedAt
        self.focusAt = focusAt
        self.clickAt = clickAt
        self.resumedStandby = resumedStandby
        self.ownerReadyAtFocus = ownerReadyAtFocus
    }

    mutating func record(_ stage: Stage, at time: TimeInterval) {
        if times[stage] == nil { times[stage] = time }
    }

    func recordedAt(_ stage: Stage) -> TimeInterval? { times[stage] }

    func logFields(endedAt: TimeInterval, ready: Bool = true) -> String {
        func milliseconds(from start: TimeInterval?, to end: TimeInterval?) -> String {
            guard let start, let end, let value = Int(exactly: ((end - start) * 1000).rounded()) else { return "na" }
            return String(value)
        }
        // Keep the original timing fields comparable with previous builds.
        // A warm frame captured before focus can be delivered after it. Retain its
        // actual capture offset below while reporting only the wait that followed focus.
        let owner = ownerReadyAtFocus ? requestedAt : times[.ownerFrame].map { max(requestedAt, $0) }
        let summary = "requestToOwnerMs=\(milliseconds(from: requestedAt, to: owner))"
            + " ownerToReadyMs=\(milliseconds(from: owner, to: ready ? endedAt : nil)) totalMs=\(milliseconds(from: requestedAt, to: endedAt))"
        let origin = "clickToFocusMs=\(milliseconds(from: clickAt, to: focusAt))"
            + " focusToRequestMs=\(milliseconds(from: focusAt, to: requestedAt))"
            + " clickToReadyMs=\(milliseconds(from: clickAt, to: ready ? endedAt : nil))"
            + " resumedStandby=\(resumedStandby) ownerReadyAtFocus=\(ownerReadyAtFocus)"
        let stages = Stage.allCases.map { "\($0.rawValue)Ms=\(milliseconds(from: requestedAt, to: times[$0]))" }
        return ([summary, origin] + stages).joined(separator: " ")
    }
}
