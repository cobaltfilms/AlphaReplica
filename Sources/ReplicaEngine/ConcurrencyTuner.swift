import Foundation

/// How many copies to run at once, found by watching what they do (Paul, 2026-12-09). A few seconds of
/// writing measure a server's memory, not its disks: a Mac mini sharing a LaCie 5big over SMB took
/// 316 MB/s for 2.5 s, then 145 MB/s on average with seven copies — barely more than one copy alone
/// (94), the disks seeking between seven streams. So the speed check only sets where to start; then:
///
/// - each number of copies is given `settle` seconds to get going, then `window` seconds are averaged
///   (bytes copied and read back, every copy together), and kept for `retryAfter`;
/// - a number fewer measured faster (by `gain`): one copy fewer, and this number is not tried again
///   for `retryAfter` (the server may have changed by then);
/// - otherwise, with copies waiting, one more — unless one more is already known no faster, or the
///   last copy added gained next to nothing;
/// - a number a fifth slower than when it was last measured: things changed (another machine writes
///   to the server…). What was measured is forgotten and the copies come down one at a time while
///   one fewer goes faster than one more did.
/// The app starts it at two: going up costs nothing, coming down puts a copy back in the queue.
///
/// Pure: the app feeds it the bytes done and the copies running every second and acts on its answer.
public struct ConcurrencyTuner: Sendable {
    public enum Decision: Equatable, Sendable { case hold, grow, shrink }

    public var settle: TimeInterval = 30
    public var window: TimeInterval = 90
    public var gain = 1.05
    public var retryAfter: TimeInterval = 30 * 60
    /// A number this much slower than at its last measure: the server changed.
    public var drop = 0.8

    /// The copies allowed at once now.
    public private(set) var target: Int
    public let maximum: Int

    /// The average measured with each number of copies running, and when.
    public private(set) var measured: [Int: (rate: Double, at: Date)] = [:]
    /// A number found no better (or worse) than one fewer: not tried again until then.
    private var ceiling: (level: Int, until: Date)?
    private var level = 0
    private var measuringFrom: Date?
    private var baseline: UInt64?
    /// Coming down after a change, until one fewer is known slower.
    private var exploringDown = false

    public init(start: Int = 2, maximum: Int = 8) {
        self.maximum = max(maximum, 1)
        self.target = min(max(start, 1), self.maximum)
    }

    /// Every second or so: the copies running, whether another could start (a source drive free and
    /// a copy waiting), and the bytes done so far by every copy together (a counter that only grows;
    /// a smaller one starts the measure again).
    public mutating func observe(running: Int, canGrow: Bool, bytes: UInt64, at now: Date = Date()) -> Decision {
        if running != level || measuringFrom == nil || bytes < (baseline ?? 0) {
            level = running
            measuringFrom = now.addingTimeInterval(settle)
            baseline = nil
            return .hold
        }
        guard let from = measuringFrom, now >= from else { return .hold }
        guard let base = baseline else { baseline = bytes; measuringFrom = now; return .hold }
        let elapsed = now.timeIntervalSince(from)
        guard elapsed >= window, running > 0 else { return .hold }
        let rate = Double(bytes - base) / elapsed
        if let before = measured[level], rate < before.rate * drop {
            measured = [:]; ceiling = nil; exploringDown = level > 1
        }
        measured[level] = (rate, now)
        measuringFrom = now
        baseline = bytes
        if let c = ceiling, c.until <= now { ceiling = nil }

        measured = measured.filter { now.timeIntervalSince($0.value.at) < retryAfter }

        // After a change: one fewer, while coming down helps and one fewer is not known yet.
        if exploringDown {
            let above = measured[level + 1]
            if level > 1, measured[level - 1] == nil, above.map({ rate > $0.rate * gain }) ?? true {
                target = level - 1
                return .shrink
            }
            exploringDown = false
        }

        // A number fewer did better: come down one.
        if let best = measured.max(by: { $0.value.rate < $1.value.rate }), best.key < level, best.value.rate > rate * gain {
            ceiling = (level, now.addingTimeInterval(retryAfter))
            target = level - 1
            return .shrink
        }
        guard level >= target else { return .hold }          // still on the way up to the target
        let next = level + 1
        guard canGrow, next <= maximum, ceiling.map({ next < $0.level }) ?? true else { return .hold }
        if let more = measured[next], more.rate < rate * gain { return .hold }
        if let fewer = measured[level - 1], rate < fewer.rate * gain {
            // The last copy added gained next to nothing: a further one will not either.
            ceiling = (next, now.addingTimeInterval(retryAfter))
            return .hold
        }
        target = next
        return .grow
    }

    /// In words, for the strip above the transfers: "2 → 150 MB/s · 3 → 182 MB/s".
    public var summary: String {
        measured.keys.sorted().map { "\($0) → \(Int((measured[$0]!.rate / 1e6).rounded())) MB/s" }.joined(separator: " · ")
    }
}
