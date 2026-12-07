import Foundation
import ReplicaEngine

/// Progress of a whole tape session, across its items. The whole batch is written first, then read
/// back in one pass: the session's bar shows both — bytes written and bytes read back — against what
/// was planned. Fed with the per-item copy events of both passes; gives the rate over the last
/// half-minute and the time left.
public struct TapeSessionProgress: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public var name: String
        public var bytes: UInt64
        public init(name: String, bytes: UInt64) { self.name = name; self.bytes = bytes }
    }

    public let tape: String
    public let items: [Item]
    public let startedAt: Date
    /// What was on the tape when the session began (the catalogue grows as items are sealed).
    public let alreadyUsed: UInt64
    /// The item being written or read back, its phase and file.
    public private(set) var current: String?
    public private(set) var phase: CopyPhase?
    public private(set) var currentFile: String?
    /// Per item: bytes written, bytes read back (scaled to its planned size). Never move back.
    private var written: [String: UInt64] = [:]
    private var verified: [String: UInt64] = [:]
    /// Items whose read-back has begun (their seal then means everything is verified).
    private var readingBack: Set<String> = []
    private var samples: [Sample] = []
    private struct Sample: Sendable, Equatable { var at: Date; var work: UInt64 }

    /// The session's speed over time, for the chart: one point every `pointInterval` seconds or more
    /// (written and read-back bytes alike), and zero while the drive stands still — the app ticks it
    /// between progress events. Long sessions are thinned so the whole of it stays drawable.
    public struct RatePoint: Sendable, Equatable {
        /// Seconds since the session started, at the end of the interval.
        public var seconds: Double
        public var bytesPerSecond: Double
        public var readingBack: Bool
        /// 1-based position of the item being written or read back.
        public var item: Int
        public init(seconds: Double, bytesPerSecond: Double, readingBack: Bool, item: Int) {
            self.seconds = seconds; self.bytesPerSecond = bytesPerSecond; self.readingBack = readingBack; self.item = item
        }
    }
    public private(set) var history: [RatePoint] = []
    public static let pointInterval: Double = 2
    public static let maxPoints = 720
    private var lastPoint: Sample?

    public init(tape: String, items: [Item], alreadyUsed: UInt64 = 0, startedAt: Date = Date()) {
        self.tape = tape; self.items = items; self.alreadyUsed = alreadyUsed; self.startedAt = startedAt
    }

    /// What the session puts on the tape.
    public var plannedBytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
    /// 1-based position of the current item.
    public var position: Int? { current.flatMap { c in items.firstIndex { $0.name == c } }.map { $0 + 1 } }
    /// Items fully written and read back.
    public var finished: Set<String> { Set(items.filter { b in verified[b.name] ?? 0 >= b.bytes && b.bytes > 0 }.map(\.name)) }
    /// True once the batch is written and being read back.
    public var isReadingBack: Bool { current.map { readingBack.contains($0) } ?? false }

    /// One item's bytes written and read back so far (its lane in the TAPE workspace).
    public func writtenBytes(of item: String) -> UInt64 { written[item] ?? 0 }
    public func verifiedBytes(of item: String) -> UInt64 { verified[item] ?? 0 }
    /// The item's read-back has begun.
    public func isReadingBack(_ item: String) -> Bool { readingBack.contains(item) }

    public var bytesWritten: UInt64 { min(written.values.reduce(0, +), plannedBytes) }
    public var bytesVerified: UInt64 { min(verified.values.reduce(0, +), plannedBytes) }

    /// Two passes over every byte: written, then read back.
    public var totalWork: UInt64 { max(plannedBytes, 1) * 2 }
    public var workDone: UInt64 { min(bytesWritten + bytesVerified, totalWork) }
    public var fraction: Double { Double(workDone) / Double(totalWork) }

    public mutating func update(item: String, _ p: CopyProgress, at now: Date = Date()) {
        current = item
        phase = p.phase
        currentFile = p.currentFile
        let planned = items.first { $0.name == item }?.bytes ?? p.totalBytes
        let total = p.totalBytes
        let lane = p.destinationBytes.first ?? 0
        var w: UInt64 = 0, v: UInt64 = 0
        switch p.phase {
        case .scanning: break
        case .copying: w = min(max(lane, p.sourceBytesRead), total)
        case .rereadingSource: w = total
        case .verifying, .healing: w = total; v = min(lane, total); readingBack.insert(item)
        case .sealing, .done: w = total; if readingBack.contains(item) { v = total }
        }
        // An incremental session skips what is already on tape: those bytes count as done,
        // so the bar matches the plan and never moves back.
        if planned > total {
            let skipped = planned - total
            w += skipped; v += skipped
        }
        written[item] = max(written[item] ?? 0, min(w, planned))
        verified[item] = max(verified[item] ?? 0, min(v, planned))
        samples.append(Sample(at: now, work: workDone))
        samples.removeAll { now.timeIntervalSince($0.at) > 30 }
        tick(at: now)
    }

    /// Adds a chart point if `pointInterval` has passed since the last one; with no new bytes, a zero.
    public mutating func tick(at now: Date = Date()) {
        guard let last = lastPoint else { lastPoint = Sample(at: now, work: workDone); return }
        let dt = now.timeIntervalSince(last.at)
        guard dt >= Self.pointInterval else { return }
        let rate = Double(workDone >= last.work ? workDone - last.work : 0) / dt
        history.append(RatePoint(seconds: now.timeIntervalSince(startedAt), bytesPerSecond: rate,
                                 readingBack: isReadingBack, item: position ?? 0))
        lastPoint = Sample(at: now, work: workDone)
        if history.count > Self.maxPoints { thin() }
    }

    /// Halves the points: neighbours of the same pass and item become one (time-weighted mean).
    private mutating func thin() {
        var out: [RatePoint] = []
        var i = 0
        var prevEnd = 0.0
        while i < history.count {
            let a = history[i]
            if i + 1 < history.count, history[i + 1].readingBack == a.readingBack, history[i + 1].item == a.item {
                let b = history[i + 1]
                let da = max(a.seconds - prevEnd, 0.001), db = max(b.seconds - a.seconds, 0.001)
                out.append(RatePoint(seconds: b.seconds, bytesPerSecond: (a.bytesPerSecond * da + b.bytesPerSecond * db) / (da + db),
                                     readingBack: a.readingBack, item: a.item))
                prevEnd = b.seconds
                i += 2
            } else {
                out.append(a); prevEnd = a.seconds; i += 1
            }
        }
        history = out
    }

    /// What the chart says in words: per pass, the average and the peak, and how long the drive stood still.
    public struct PassStats: Sendable, Equatable {
        public var average: Double
        public var peak: Double
        /// Seconds with (almost) nothing moving, after the pass got going.
        public var stalled: Double
        public var stalls: Int
    }

    public func stats(readingBack: Bool) -> PassStats? {
        var prev = 0.0
        var spans: [(d: Double, r: Double)] = []
        for p in history {
            defer { prev = p.seconds }
            if p.readingBack == readingBack { spans.append((max(p.seconds - prev, 0), p.bytesPerSecond)) }
        }
        let total = spans.reduce(0) { $0 + $1.d }
        guard total > 0 else { return nil }
        let average = spans.reduce(0) { $0 + $1.d * $1.r } / total
        let peak = spans.map(\.r).max() ?? 0
        // A stall: under a tenth of the pass's average. The pass's first moments (mount, positioning) count too.
        var stalled = 0.0, stalls = 0, inStall = false
        for s in spans {
            if s.r < average * 0.1 { stalled += s.d; if !inStall { stalls += 1 }; inStall = true } else { inStall = false }
        }
        return PassStats(average: average, peak: peak, stalled: stalled, stalls: stalls)
    }

    /// Bytes per second over the last half-minute (writing and reading back alike).
    public var rate: Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let dt = last.at.timeIntervalSince(first.at)
        guard dt >= 2, last.work > first.work else { return nil }
        return Double(last.work - first.work) / dt
    }

    public var secondsLeft: Double? {
        guard let r = rate, r > 0 else { return nil }
        return Double(totalWork - workDone) / r
    }
}
