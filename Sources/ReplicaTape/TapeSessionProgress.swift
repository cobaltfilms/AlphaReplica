import Foundation
import ReplicaEngine

/// Progress of a whole tape session, across its items. Each item is written, then read back:
/// the session's bar shows both — bytes written and bytes read back — against what was planned.
/// Fed with the per-item copy events; gives the rate over the last half-minute and the time left.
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
    /// Items fully written and read back.
    public private(set) var finished: Set<String> = []
    /// The current item's bytes written and read back, scaled to its planned size.
    private var currentWritten: UInt64 = 0
    private var currentRead: UInt64 = 0
    private var samples: [Sample] = []
    private struct Sample: Sendable, Equatable { var at: Date; var work: UInt64 }

    public init(tape: String, items: [Item], alreadyUsed: UInt64 = 0, startedAt: Date = Date()) {
        self.tape = tape; self.items = items; self.alreadyUsed = alreadyUsed; self.startedAt = startedAt
    }

    /// What the session puts on the tape.
    public var plannedBytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
    /// 1-based position of the current item.
    public var position: Int? { current.flatMap { c in items.firstIndex { $0.name == c } }.map { $0 + 1 } }

    private var finishedBytes: UInt64 {
        items.filter { finished.contains($0.name) && $0.name != current }.reduce(0) { $0 + $1.bytes }
    }
    public var bytesWritten: UInt64 { min(finishedBytes + currentWritten, plannedBytes) }
    public var bytesVerified: UInt64 { min(finishedBytes + currentRead, plannedBytes) }

    /// Two passes over every byte: written, then read back.
    public var totalWork: UInt64 { max(plannedBytes, 1) * 2 }
    public var workDone: UInt64 { min(bytesWritten + bytesVerified, totalWork) }
    public var fraction: Double { Double(workDone) / Double(totalWork) }

    public mutating func update(item: String, _ p: CopyProgress, at now: Date = Date()) {
        if item != current {
            if let c = current { finished.insert(c) }
            current = item
            currentWritten = 0; currentRead = 0
        }
        phase = p.phase
        currentFile = p.currentFile
        let planned = items.first { $0.name == item }?.bytes ?? p.totalBytes
        let total = p.totalBytes
        let lane = p.destinationBytes.first ?? 0
        var written: UInt64, read: UInt64
        switch p.phase {
        case .scanning: written = 0; read = 0
        case .copying: written = min(max(lane, p.sourceBytesRead), total); read = 0
        case .verifying, .rereadingSource, .healing: written = total; read = min(lane, total)
        case .sealing, .done: written = total; read = total
        }
        // An incremental session skips what is already on tape: those bytes count as done,
        // so the bar matches the plan and never moves back.
        if planned > total {
            let skipped = planned - total
            written += skipped; read += skipped
        }
        currentWritten = min(written, planned)
        currentRead = min(read, planned)
        if p.phase == .done || p.phase == .sealing { finished.insert(item) }
        samples.append(Sample(at: now, work: workDone))
        samples.removeAll { now.timeIntervalSince($0.at) > 30 }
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
