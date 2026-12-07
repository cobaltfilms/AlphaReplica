import Foundation

/// What goes on which tape. A *unit* (a film, a shoot day, a card folder — the
/// operator decides) is never split across two tapes: it goes whole or waits.
/// Filling is a knapsack, not a sort by size — three 4 TB films fill an LTO-8
/// where one 11 TB film leaves it a quarter empty. Same algorithm as Cockpit's
/// tape composer (`archivage.ts`): sizes rounded *up* to a step, so a tape is a
/// little under-filled rather than a write running out of space at the end.
public enum TapePlanner {
    public struct Unit: Equatable, Sendable, Codable, Identifiable {
        public var id: String
        public var bytes: UInt64
        public init(id: String, bytes: UInt64) { self.id = id; self.bytes = bytes }
    }

    public struct Tape: Equatable, Sendable {
        public var name: String
        /// Usable free bytes (index reserve already taken off).
        public var free: UInt64
        public var isNew: Bool
        public init(name: String, free: UInt64, isNew: Bool = false) { self.name = name; self.free = free; self.isNew = isNew }
    }

    public struct Assignment: Equatable, Sendable {
        public var tape: String
        public var units: [String]
        public var bytes: UInt64
        public var isNew: Bool
    }

    public struct Plan: Equatable, Sendable {
        public var assignments: [Assignment]
        /// Units bigger than any tape can take.
        public var tooBig: [String]
        public var newTapesNeeded: Int { assignments.filter(\.isNew).count }
    }

    /// The best subset of `candidates` fitting in `room` bytes (ids in input order).
    public static func fill(_ candidates: [Unit], room: UInt64, step: UInt64 = 10_000_000_000) -> [String] {
        let usable = candidates.filter { $0.bytes > 0 && $0.bytes <= room }
        guard !usable.isEmpty, room > 0, step > 0 else { return [] }
        let cells = Int(room / step)
        guard cells > 0 else { return [] }
        let weights = usable.map { Int(($0.bytes + step - 1) / step) }
        var best = [Int](repeating: 0, count: cells + 1)
        var took: [[Bool]] = []
        for i in usable.indices {
            var row = [Bool](repeating: false, count: cells + 1)
            if weights[i] <= cells {
                for j in stride(from: cells, through: weights[i], by: -1) {
                    let with = best[j - weights[i]] + weights[i]
                    if with > best[j] { best[j] = with; row[j] = true }
                }
            }
            took.append(row)
        }
        var kept = Set<String>()
        var j = cells
        for i in usable.indices.reversed() where took[i][j] {
            kept.insert(usable[i].id)
            j -= weights[i]
        }
        return candidates.filter { kept.contains($0.id) }.map(\.id)
    }

    /// Fill existing tapes first (in the given order), then as many new tapes as needed.
    /// `newTapeName(n)` names the n-th new tape (0-based).
    public static func plan(units: [Unit], tapes: [Tape], newTapeCapacity: UInt64, newTapeName: (Int) -> String,
                            step: UInt64 = 10_000_000_000) -> Plan {
        var remaining = units
        var out: [Assignment] = []
        let tooBig = units.filter { u in u.bytes > newTapeCapacity && !tapes.contains { t in t.free >= u.bytes } }.map(\.id)
        remaining.removeAll { tooBig.contains($0.id) }
        for t in tapes where !remaining.isEmpty {
            let ids = fill(remaining, room: t.free, step: step)
            guard !ids.isEmpty else { continue }
            let bytes = remaining.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.bytes }
            out.append(Assignment(tape: t.name, units: ids, bytes: bytes, isNew: t.isNew))
            remaining.removeAll { ids.contains($0.id) }
        }
        var n = 0
        while !remaining.isEmpty {
            let ids = fill(remaining, room: newTapeCapacity, step: step)
            guard !ids.isEmpty else { break }
            let bytes = remaining.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.bytes }
            out.append(Assignment(tape: newTapeName(n), units: ids, bytes: bytes, isNew: true))
            remaining.removeAll { ids.contains($0.id) }
            n += 1
        }
        return Plan(assignments: out, tooBig: tooBig + remaining.map(\.id))
    }

    // MARK: Two drives (SPEC § 3.8 steps 5–6)

    /// *Spread*: the items split across `tapes` (one per drive), balanced by bytes so the drives
    /// finish together — not the first tape filled first —, each within its tape's free space, an
    /// item never split. Biggest first, each to the tape with the fewest bytes planned that still has
    /// room (sizes rounded up to `step`, as `fill`). What fits on no tape is `tooBig`: left for a
    /// later session. Every tape gets an assignment, empty or not, in the order given.
    public static func spread(units: [Unit], tapes: [Tape], step: UInt64 = 10_000_000_000) -> Plan {
        let rounded = { (b: UInt64) -> UInt64 in step > 0 ? (b + step - 1) / step * step : b }
        var planned = [UInt64](repeating: 0, count: tapes.count)
        var room = tapes.map(\.free)
        var chosen = [[String]](repeating: [], count: tapes.count)
        var left: [String] = []
        let order = units.enumerated().sorted { ($0.element.bytes, -$0.offset) > ($1.element.bytes, -$1.offset) }
        for (_, u) in order {
            let need = rounded(u.bytes)
            let fits = tapes.indices.filter { room[$0] >= need && u.bytes > 0 }
            guard let t = fits.min(by: { (planned[$0], $0) < (planned[$1], $1) }) else { left.append(u.id); continue }
            chosen[t].append(u.id)
            planned[t] += u.bytes
            room[t] -= need
        }
        // Within a tape, the items in the order the operator gave them.
        let position = Dictionary(units.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let out = tapes.indices.map { i in
            Assignment(tape: tapes[i].name, units: chosen[i].sorted { position[$0]! < position[$1]! }, bytes: planned[i], isNew: tapes[i].isNew)
        }
        return Plan(assignments: out, tooBig: left.sorted { position[$0]! < position[$1]! })
    }

    /// An assignment of items to tapes made elsewhere (a planner): checked, never changed. Each item
    /// on exactly one of `tapes`, no tape or item unknown, each tape's items within its free space —
    /// sizes rounded up to `step`, as `spread` and `fill` count them, so an assignment is held to the
    /// same margin as AlphaReplica's own plan. The problems, in words; none when it can be written as it is.
    public static func checkSpread(_ assignment: [String: [String]], units: [Unit], tapes: [Tape], step: UInt64 = 10_000_000_000) -> [String] {
        let rounded = { (b: UInt64) -> UInt64 in step > 0 ? (b + step - 1) / step * step : b }
        var problems: [String] = []
        let byID = Dictionary(units.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen: [String: String] = [:]
        for (tape, ids) in assignment.sorted(by: { $0.key < $1.key }) {
            guard let t = tapes.first(where: { $0.name == tape }) else { problems.append("\(tape) is not one of the tapes of this write"); continue }
            var bytes: UInt64 = 0, counted: UInt64 = 0
            for id in ids {
                guard let u = byID[id] else { problems.append("\(id) on \(tape) is not an item of this write"); continue }
                if let other = seen[id] { problems.append("\(id) is on both \(other) and \(tape)"); continue }
                seen[id] = tape
                bytes += u.bytes
                counted += rounded(u.bytes)
            }
            if counted > t.free {
                problems.append("\(tape) has room for \(t.free) bytes, its items need \(bytes)\(counted != bytes ? " (\(counted) counted with the planning margin: each item rounded up to \(step) bytes)" : "")")
            }
        }
        for u in units where seen[u.id] == nil { problems.append("\(u.id) is on no tape") }
        return problems
    }

    /// *Duplicate*: every item on both tapes. What fits on the tape with less room (the best fill, as
    /// `fill`) goes on both; the rest is `tooBig`, left for the next pair of tapes.
    public static func duplicate(units: [Unit], tapes: [Tape], step: UInt64 = 10_000_000_000) -> Plan {
        guard tapes.count == 2 else { return Plan(assignments: [], tooBig: units.map(\.id)) }
        let room = min(tapes[0].free, tapes[1].free)
        let ids = fill(units, room: room, step: step)
        let bytes = units.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.bytes }
        return Plan(assignments: tapes.map { Assignment(tape: $0.name, units: ids, bytes: bytes, isNew: $0.isNew) },
                    tooBig: units.map(\.id).filter { !ids.contains($0) })
    }
}
