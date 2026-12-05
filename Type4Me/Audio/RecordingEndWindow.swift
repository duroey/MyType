import Foundation

/// Measures the share of a complete rolling time window using microseconds of observed media.
struct RecordingEndWindow: Sendable {
    static let defaultSeconds: TimeInterval = 1.0
    static let requiredFraction = 0.925
    private let length: Int64
    private var elapsed: Int64 = 0
    private var matching: Int64 = 0
    private var intervals: [Range<Int64>] = []
    private var first = 0

    init(seconds: TimeInterval) {
        let duration = Self.normalizedSeconds(seconds)
        length = Int64(exactly: (duration * 1_000_000).rounded()) ?? .max
    }

    static func normalizedSeconds(_ seconds: TimeInterval) -> TimeInterval {
        seconds.isFinite ? max(seconds, 0.1) : defaultSeconds
    }

    mutating func reset() {
        elapsed = 0
        matching = 0
        first = 0
        intervals.removeAll(keepingCapacity: true)
    }

    mutating func append(matches: Bool, microseconds: Int64) -> Bool {
        guard microseconds > 0 else { return false }
        let start = elapsed
        elapsed += microseconds
        if matches {
            if let last = intervals.last, last.upperBound == start {
                intervals[intervals.count - 1] = last.lowerBound..<elapsed
            } else {
                intervals.append(start..<elapsed)
            }
            matching += microseconds
        }

        let cutoff = elapsed - length
        while first < intervals.count, intervals[first].upperBound <= cutoff {
            let expired = intervals[first]
            matching -= expired.upperBound - expired.lowerBound
            first += 1
        }
        if first < intervals.count, intervals[first].lowerBound < cutoff {
            matching -= cutoff - intervals[first].lowerBound
            intervals[first] = cutoff..<intervals[first].upperBound
        }
        if first > 0, first >= intervals.count - first {
            intervals.removeFirst(first)
            first = 0
        }
        return elapsed >= length && Double(matching) / Double(length) >= Self.requiredFraction
    }
}

/// A camera observation describes the interval until the next fresh frame on the same capture.
struct FaceAbsenceEndWindow: Sendable {
    private let startedAt: TimeInterval
    private var previous: (time: TimeInterval, present: Bool?)?
    private var window: RecordingEndWindow

    init(seconds: TimeInterval, startedAt: TimeInterval) {
        self.startedAt = startedAt
        window = RecordingEndWindow(seconds: seconds)
    }

    mutating func consume(present: Bool?, at time: TimeInterval, now: TimeInterval,
                          maximumAge: TimeInterval) -> Bool {
        guard time.isFinite, now.isFinite, time <= now, maximumAge.isFinite, maximumAge > 0 else {
            previous = nil
            window.reset()
            return false
        }
        guard time >= startedAt,
              previous.map({ time > $0.time || (time == $0.time && present == nil) }) ?? true else { return false }
        let last = previous
        let fresh = now - time <= maximumAge
        previous = (time, fresh ? present : nil)
        guard fresh, present != nil, let last, let wasPresent = last.present,
              time - last.time <= maximumAge else {
            window.reset()
            return false
        }
        // Round the two boundaries so adjacent camera intervals sum to their true elapsed time.
        let start = ((last.time - startedAt) * 1_000_000).rounded()
        let end = ((time - startedAt) * 1_000_000).rounded()
        guard let microseconds = Int64(exactly: end - start) else { return false }
        return window.append(matches: !wasPresent, microseconds: microseconds)
    }
}
