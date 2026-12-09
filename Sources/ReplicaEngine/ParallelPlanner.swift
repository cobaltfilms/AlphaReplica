import Foundation

/// Which queued copies to start now, so that the destinations get as much as they take without two
/// copies fighting over one drive (Paul, 2026-12-09). Pure: the app measures (`SpeedProbe`) and asks.
///
/// - a source device (a card, a drive, a server) is read by one copy at a time: two readers on one
///   spinning drive seek between them, and a card reader is one bus;
/// - a destination that is markedly slower with several writers (`takesSeveral` false: a single
///   spinning drive), or never measured, gets one copy at a time — the old rule, kept only there;
/// - one that does gets another copy while what runs to it leaves room for at least half of what the
///   new copy will send (the slower of its source and the destination's one-stream speed);
/// - never more than `limit` copies in all; with nothing running, the first copy always starts.
public enum ParallelPlanner {
    public struct Candidate: Sendable, Equatable {
        public var id: UUID
        public var sourceDevice: String
        public var destinations: [String]
        /// Bytes per second the source reads (nil: not measured).
        public var sourceRate: Double?
        public init(id: UUID, sourceDevice: String, destinations: [String], sourceRate: Double?) {
            self.id = id; self.sourceDevice = sourceDevice; self.destinations = destinations; self.sourceRate = sourceRate
        }
    }

    public struct Running: Sendable, Equatable {
        public var sourceDevice: String
        public var destinations: [String]
        /// What it sends to each destination, bytes per second (its measured speed while it copies,
        /// what was expected until then, halved once it only reads back).
        public var rate: Double
        public init(sourceDevice: String, destinations: [String], rate: Double) {
            self.sourceDevice = sourceDevice; self.destinations = destinations; self.rate = rate
        }
    }

    /// What a copy is expected to send: the slower of its source and its destinations' one-stream speeds.
    public static func expectedRate(_ c: Candidate, capacities: [String: SpeedProbe.WriteSpeed]) -> Double {
        var r = c.sourceRate ?? .infinity
        for d in c.destinations { if let cap = capacities[d] { r = min(r, cap.single) } }
        return r.isFinite ? r : 0
    }

    /// The candidates to start now, in queue order (`queued` is oldest first).
    public static func pick(queued: [Candidate], running: [Running], capacities: [String: SpeedProbe.WriteSpeed],
                            limit: Int) -> [UUID] {
        var busy = Set(running.map(\.sourceDevice))
        var load: [String: Double] = [:], writers: [String: Int] = [:]
        for r in running { for d in Set(r.destinations) { load[d, default: 0] += r.rate; writers[d, default: 0] += 1 } }
        var count = running.count
        var out: [UUID] = []
        for c in queued {
            if count >= max(limit, 1) { break }
            if busy.contains(c.sourceDevice) { continue }
            let rate = expectedRate(c, capacities: capacities)
            var fits = true
            for d in Set(c.destinations) where writers[d, default: 0] > 0 {
                guard let cap = capacities[d], cap.takesSeveral else { fits = false; break }
                let wants = rate > 0 ? min(rate, cap.single) : cap.single
                if cap.capacity - load[d, default: 0] < wants * 0.5 { fits = false; break }
            }
            guard fits else { continue }
            out.append(c.id)
            busy.insert(c.sourceDevice)
            for d in Set(c.destinations) { load[d, default: 0] += rate; writers[d, default: 0] += 1 }
            count += 1
        }
        return out
    }

    /// With a fixed number chosen by the operator: only the one-reader-per-source rule and the number.
    public static func pickFixed(queued: [Candidate], running: [Running], limit: Int) -> [UUID] {
        var busy = Set(running.map(\.sourceDevice))
        var count = running.count
        var out: [UUID] = []
        for c in queued where count < max(limit, 1) && !busy.contains(c.sourceDevice) {
            out.append(c.id); busy.insert(c.sourceDevice); count += 1
        }
        return out
    }
}
