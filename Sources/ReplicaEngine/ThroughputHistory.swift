import Foundation

/// The speed of every copy running at once in OFFLOAD or COPY, together, over a batch: bytes copied
/// (read from the sources) and bytes read back from the destinations, as the TAPE session chart shows
/// them (Paul, 2026-12-09). A batch starts when a copy starts with none running, and stays on the chart
/// until the next one. Fed with each job's progress; a point every `pointInterval` seconds, zero when
/// nothing moved (the app ticks it between events); long batches are thinned.
public struct ThroughputHistory: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        /// Seconds since the batch started, at the end of the interval.
        public var seconds: Double
        public var copying: Double
        public var readingBack: Double
        /// Copies running during the interval.
        public var running: Int
        public var total: Double { copying + readingBack }
        public init(seconds: Double, copying: Double, readingBack: Double, running: Int) {
            self.seconds = seconds; self.copying = copying; self.readingBack = readingBack; self.running = running
        }
    }

    /// A copy starting, for a tick on the chart.
    public struct Start: Sendable, Equatable {
        public var seconds: Double
        public var label: String
    }

    public struct Stats: Sendable, Equatable {
        public var average: Double
        public var peak: Double
    }

    public static let pointInterval: Double = 2
    public static let maxPoints = 720

    public private(set) var startedAt: Date?
    public private(set) var points: [Point] = []
    public private(set) var starts: [Start] = []
    /// The most copies that ran at once.
    public private(set) var mostAtOnce = 0
    /// What the destinations were measured to take, all writers together (a line on the chart).
    public var capacity: Double?

    private struct Seen: Sendable, Equatable { var phase: CopyPhase; var value: UInt64 }
    private var seen: [UUID: Seen] = [:]
    private var copied: UInt64 = 0
    private var readBack: UInt64 = 0
    private var last: (at: Date, copied: UInt64, readBack: UInt64)?
    private var maxRunning = 0

    public init() {}

    public var isEmpty: Bool { startedAt == nil }

    public static func == (a: Self, b: Self) -> Bool {
        a.startedAt == b.startedAt && a.points == b.points && a.starts == b.starts && a.capacity == b.capacity && a.mostAtOnce == b.mostAtOnce
    }

    /// A copy starts. With none running (`othersRunning` 0), a new batch begins.
    public mutating func begin(job: UUID, label: String, othersRunning: Int, at now: Date = Date()) {
        if othersRunning == 0 {
            self = ThroughputHistory()
            startedAt = now
            last = (now, 0, 0)
        }
        starts.append(Start(seconds: now.timeIntervalSince(startedAt ?? now), label: label))
        seen[job] = nil
        maxRunning = max(maxRunning, othersRunning + 1)
        mostAtOnce = max(mostAtOnce, othersRunning + 1)
    }

    /// A copy's progress: what it read from its source while copying, and what it read back (every
    /// destination together) while verifying. A new phase starts its counter again.
    public mutating func update(job: UUID, _ p: CopyProgress) {
        guard startedAt != nil else { return }
        let value: UInt64
        switch p.phase {
        case .copying: value = p.sourceBytesRead
        case .verifying, .healing: value = p.destinationBytes.reduce(0, +)
        case .rereadingSource: value = p.sourceBytesRead
        case .scanning, .sealing, .done: value = 0
        }
        defer { seen[job] = Seen(phase: p.phase, value: value) }
        guard let s = seen[job], s.phase == p.phase, value > s.value else { return }
        if p.phase == .copying { copied += value - s.value } else { readBack += value - s.value }
    }

    public mutating func finish(job: UUID) { seen[job] = nil }

    /// Bytes copied and read back since the batch began (only grows, until the next batch).
    public var bytesDone: UInt64 { copied + readBack }

    /// Adds a point if `pointInterval` has passed since the last one.
    public mutating func tick(running: Int, at now: Date = Date()) {
        guard let start = startedAt, let l = last else { return }
        maxRunning = max(maxRunning, running)
        let dt = now.timeIntervalSince(l.at)
        guard dt >= Self.pointInterval else { return }
        points.append(Point(seconds: now.timeIntervalSince(start), copying: Double(copied - l.copied) / dt,
                            readingBack: Double(readBack - l.readBack) / dt, running: maxRunning))
        last = (now, copied, readBack)
        maxRunning = running
        if points.count > Self.maxPoints { thin() }
    }

    /// Bytes per second now: copied and read back together, over the last point.
    public var rate: Double? { points.last.map(\.total) }

    /// Average and peak of one kind, over the time it was moving (copies read back now and then, between
    /// copying: the time nothing was read back does not count against it).
    public func stats(readingBack: Bool) -> Stats? {
        var sum = 0.0, time = 0.0, peak = 0.0
        for (i, p) in points.enumerated() {
            let v = readingBack ? p.readingBack : p.copying
            guard v > 0 else { continue }
            let d = p.seconds - (i > 0 ? points[i - 1].seconds : 0)
            sum += v * d; time += d; peak = max(peak, v)
        }
        return time > 0 ? Stats(average: sum / time, peak: peak) : nil
    }

    /// Halves the points: neighbours become one (time-weighted mean, the most copies of the two).
    private mutating func thin() {
        var out: [Point] = []
        var i = 0, prevEnd = 0.0
        while i < points.count {
            let a = points[i]
            if i + 1 < points.count {
                let b = points[i + 1]
                let da = max(a.seconds - prevEnd, 0.001), db = max(b.seconds - a.seconds, 0.001)
                out.append(Point(seconds: b.seconds, copying: (a.copying * da + b.copying * db) / (da + db),
                                 readingBack: (a.readingBack * da + b.readingBack * db) / (da + db), running: max(a.running, b.running)))
                prevEnd = b.seconds; i += 2
            } else {
                out.append(a); prevEnd = a.seconds; i += 1
            }
        }
        points = out
    }
}
