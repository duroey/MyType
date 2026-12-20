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

extension FocusCaptureRing: Sendable where Element: Sendable {}

/// Immutable microphone packets and one vote per real camera exposure. All interval
/// comparisons for a decision use the same capture-clock correlation.
struct FocusSpeechWindow {
    static let duration: TimeInterval = 0.960
    static let packetCount = Int((duration / ActiveSpeakerTiming.packetDuration).rounded())

    static func pictureCount(frameInterval: TimeInterval) -> Int {
        max(1, Int((duration / frameInterval).rounded()))
    }

    struct Packet {
        let number: Int
        let data: Data
        let timing: CapturedAudioFrameTiming
        let rms: Float
    }

    struct Picture: Equatable {
        let time: TimeInterval
        let owner: Bool?
        var turnedAway = false
    }

    enum VisualEnd: String { case ownerAbsent, ownerTurnedAway }

    let packets: [Packet]
    let pictures: [Picture]
    let start: TimeInterval
    let end: TimeInterval
    let expectedPictures: Int
    let threshold: Float

    var firstPacket: Int { packets.first!.number }
    var lastPacket: Int { packets.last!.number }

    // Missing or not-yet-captured slots contribute no votes. Both thresholds
    // are measured against the complete window, even just after focus.
    static func opens(_ votes: Int, of total: Int) -> Bool { total > 0 && votes * 2 >= total }
    static func closes(_ votes: Int, of total: Int) -> Bool { total > 0 && votes * 8 >= total * 7 }

    var hasOwner: Bool { Self.opens(pictures.filter { $0.owner == true }.count, of: max(pictures.count, expectedPictures)) }
    var isLoud: Bool { Self.opens(packets.filter { $0.rms >= threshold }.count, of: Self.packetCount) }

    /// Preserve identity for admission. Once recording, a verified owner who
    /// has turned to the side and an observed absence both vote to finish.
    static func visualEnd(_ pictures: [Picture], expected: Int) -> VisualEnd? {
        let total = max(expected, pictures.count)
        var absent = 0
        var turned = 0
        for picture in pictures {
            if picture.owner == false { absent += 1 }
            else if picture.owner == true && picture.turnedAway { turned += 1 }
        }
        if closes(absent, of: total) { return .ownerAbsent }
        return closes(absent + turned, of: total) ? .ownerTurnedAway : nil
    }
}

/// Only scalar votes are duplicated beside the capture FIFO. The microphone endpoint
/// remains live even while the camera is unplugged or the user disables visual input.
struct FocusWindowSilence: Sendable {
    let threshold: Float
    private var levels = FocusCaptureRing<Bool>(capacity: FocusSpeechWindow.packetCount)

    init(threshold: Float) { self.threshold = threshold }

    mutating func reset() { levels.clear() }

    mutating func consume(_ level: Float) -> Bool {
        levels.append(level.isFinite && level >= 0 && level < threshold)
        return FocusSpeechWindow.closes(levels.filter { $0 }.count, of: FocusSpeechWindow.packetCount)
    }
}
