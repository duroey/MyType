import Foundation

/// Capture owns the slots. Readers retain immutable Data or image values before a slot wraps.
struct FocusCaptureRing<Element>: RandomAccessCollection {
    private var slots: [Element?]
    private(set) var startIndex = 0
    private(set) var endIndex = 0

    init(capacity: Int) { slots = Array(repeating: nil, count: capacity) }

    subscript(index: Int) -> Element {
        precondition(indices.contains(index))
        return slots[index % slots.count]!
    }

    mutating func append(_ element: Element) {
        if count == slots.count { startIndex += 1 }
        slots[endIndex % slots.count] = element
        endIndex += 1
    }

    mutating func discardFirst() {
        slots[startIndex % slots.count] = nil
        startIndex += 1
    }

    mutating func clear() {
        while !isEmpty { discardFirst() }
    }
}

/// Immutable microphone packets and one vote per real camera exposure. All interval
/// comparisons for a decision use the same capture-clock correlation.
struct FocusSpeechWindow {
    static let closingDuration: TimeInterval = 0.960
    static let closingPacketCount = Int((closingDuration / ActiveSpeakerTiming.packetDuration).rounded())

    struct Packet {
        let number: Int
        let data: Data
        let timing: CapturedAudioFrameTiming
        let rms: Float
    }

    struct Picture: Equatable {
        let time: TimeInterval
        let owner: Bool?
    }

    let packets: [Packet]
    let pictures: [Picture]
    let start: TimeInterval
    let end: TimeInterval
    let expectedPictures: Int
    let threshold: Float

    var firstPacket: Int { packets.first!.number }
    var lastPacket: Int { packets.last!.number }

    // A missing exposure occupies a place in the denominator, without voting either way.
    private var denominator: Int { max(pictures.count, expectedPictures) }
    static func sevenEighths(_ votes: Int, of total: Int) -> Bool { total > 0 && votes * 8 >= total * 7 }
    private func visualQuorum(_ count: Int) -> Bool { Self.sevenEighths(count, of: denominator) }

    var hasOwner: Bool { visualQuorum(pictures.filter { $0.owner == true }.count) }
    var isLoud: Bool { packets.filter { $0.rms >= threshold }.count * 2 >= packets.count }

    func hasSpeaker(_ scores: [TimeInterval: Bool]) -> Bool {
        visualQuorum(pictures.filter { $0.owner == true && scores[$0.time] == true }.count)
    }

    static func ownerStopped(_ pictures: [Picture], scores: [TimeInterval: Bool], expected: Int) -> Bool {
        let stopped = pictures.filter { $0.owner == true && scores[$0.time] == false }.count
        return sevenEighths(stopped, of: max(expected, pictures.count))
    }

    func canStillMatch(_ speaking: Bool, scores: [TimeInterval: Bool]) -> Bool {
        visualQuorum(pictures.filter { $0.owner == true && (scores[$0.time].map { $0 == speaking } ?? true) }.count)
    }

    static func ownerAbsent(_ pictures: [Picture], expected: Int) -> Bool {
        sevenEighths(pictures.filter { $0.owner == false }.count, of: max(expected, pictures.count))
    }
}

/// Only scalar votes are duplicated beside the capture FIFO. The microphone endpoint
/// remains live even while the camera is unplugged or the user disables visual input.
struct FocusWindowSilence {
    let threshold: Float
    private var levels = FocusCaptureRing<Bool>(capacity: FocusSpeechWindow.closingPacketCount)

    init(threshold: Float) { self.threshold = threshold }

    mutating func consume(_ level: Float) -> Bool {
        levels.append(level.isFinite && level >= 0 && level < threshold)
        return levels.count == FocusSpeechWindow.closingPacketCount && FocusSpeechWindow.sevenEighths(levels.filter { $0 }.count, of: levels.count)
    }
}

extension ActiveSpeakerInputTiming {
    var decisionPacketCount: Int {
        let modelSeconds = Double(sampleCount(for: ActiveSpeakerTiming.modelWindow)) / Double(ActiveSpeakerMFCC.sampleRate)
        return Int(ceil((modelSeconds + videoFrameInterval) / ActiveSpeakerTiming.packetDuration)) + 1
    }

    var decisionDuration: TimeInterval { Double(decisionPacketCount) * ActiveSpeakerTiming.packetDuration }
    var decisionPictureCount: Int { Int((decisionDuration / videoFrameInterval).rounded()) }
    var closingPictureCount: Int { Int((FocusSpeechWindow.closingDuration / videoFrameInterval).rounded()) }
}
