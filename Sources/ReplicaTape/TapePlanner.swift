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
}
