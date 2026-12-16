import Foundation
import SwiftUI
import ReplicaEngine
import ReplicaTape
import ReplicaCockpit

/// How TAPE writes (Settings › Tape keeps the last choice): SPEC § 3.8.
enum TapeWriteMode: String, CaseIterable, Identifiable {
    /// One drive, one tape after the other: as before.
    case single
    /// The films split across the drives, each writing its own tape at the same time (one copy).
    case spread
    /// Every film on two tapes, one per drive, at the same time (two copies).
    case duplicate
    var id: String { rawValue }
    var title: String { self == .single ? "One drive" : self == .spread ? "Spread" : "Duplicate" }
    var help: String {
        switch self {
        case .single: return "One drive writes one tape after the other (the drive selected on the right)."
        case .spread: return "The films are split across the drives, each writing its own tape at the same time. A film is never split."
        case .duplicate: return "Every film is written on two tapes at once, one per drive. A film counts as archived once it is sealed on both."
        }
    }
}

/// What each drive is known to hold and what this AlphaReplica does with it (the DRIVES cards).
struct DriveInfo: Equatable, Identifiable {
    var id: String
    var model = ""
    var serial = ""
    var holds: TapeDriveScheduler.Holds = .unknown
    /// What the tape said of itself at the last look (name, free and total space).
    var info: TapeInfo?
    var heldBy: DriveHolder?
    /// A mount this AlphaReplica made (read-only to browse, or a session's).
    var mount: DriveCard.Mount?
    var activity: DriveCard.Activity?
    var problem: String?
    var seen: Date?
    var tape: String? { if case .tape(let t) = holds { return t }; return nil }
    /// Nothing of this AlphaReplica's runs on it and nobody else holds it (a read-only mount of ours
    /// is fine: a session unmounts it first).
    var isIdle: Bool { activity == nil && heldBy == nil }
}

/// One session the plan proposes (QUEUED in SESSIONS until Start).
struct PlannedSession: Identifiable, Equatable {
    var id: String { tapes.joined(separator: "+") }
    var mode: TapeWriteMode
    var drives: [String]
    var tapes: [String]
    /// Per tape: a new tape (formatted when its blank cartridge is found in the drive).
    var isNew: [Bool]
    var units: [String]
    var bytes: UInt64
    /// What is missing before it can start, in words (empty: ready).
    var missing: [String]
    var isReady: Bool { missing.isEmpty }
}

struct WritePlan: Equatable {
    var sessions: [PlannedSession] = []
    /// Films no tape of this plan can take (a later session, or bigger than a tape).
    var leftOver: [String] = []
    /// Why the mode cannot be used now (not enough free drives…).
    var problem: String?
}

/// A tape job in SESSIONS: a write on one drive, a duplicate on two, a restore.
@MainActor
final class TapeJob: ObservableObject, Identifiable {
    enum Kind: Equatable { case write, duplicate, restore }
    enum Phase: Equatable {
        /// Waiting for a tape (or two): what is missing.
        case waiting(String)
        case preparing, writing, indexing, readingBack, unmounting, restoring, ejecting
        case sealed(Date)
        /// Some items sealed (on every tape they were meant for), not all.
        case partial(String)
        case failed(String)
        case stopped
        var isActive: Bool {
            switch self { case .sealed, .partial, .failed, .stopped: return false; default: return true }
        }
        var isWaiting: Bool { if case .waiting = self { return true }; return false }
    }

    let id = UUID()
    let kind: Kind
    let tapes: [String]
    var drives: [String]
    let items: [TapeSession.Unit]
    let isNew: [Bool]
    let mode: TapeWriteMode
    var composition: CockpitBridge.Composition?
    let created = Date()
    @Published var phase: Phase
    /// One per tape: written and read back, per item.
    @Published var progress: [TapeSessionProgress]
    @Published var filesDone = 0
    @Published var filesTotal = 0
    @Published var currentFile: String?
    /// Per tape: the items sealed there, and those that failed (with why).
    @Published var sealed: [[String]]
    @Published var failed: [[String: String]]
    @Published var showChart = false
    @Published var finished: Date?
    @Published var writeStarted: Date?
    @Published var readBackStarted: Date?
    var session: TapeSession?
    /// The last problem said in the log while the job waits (a refusal at each poll is said once).
    var lastProblem: String?
    /// A job put back to waiting because its drive did not say what it holds: not tried before then.
    var notBefore: Date?
    // A restore.
    var restoreFiles: [TapeCatalog.FileRow] = []
    /// What the restore reads: folders whole and files (nil-empty: `restoreFiles`' paths).
    var restorePaths: [String] = []
    /// What the restored files are checked against when it is not the catalogue: a Cockpit tape
    /// consulted live, what Cockpit gave when the restore was queued (docs/bridge.md § 1c).
    var expectedFiles: [TapeCatalog.FileRow]?
    var destination: URL?
    var requestedBy: String?
    /// A restore's result in words (VERIFIED line).
    @Published var summary: String?

    init(kind: Kind, mode: TapeWriteMode, tapes: [String], drives: [String], items: [TapeSession.Unit], isNew: [Bool],
         phase: Phase = .preparing, alreadyUsed: [UInt64] = []) {
        self.kind = kind; self.mode = mode; self.tapes = tapes; self.drives = drives; self.items = items; self.isNew = isNew
        self.phase = phase
        progress = tapes.enumerated().map { i, t in
            TapeSessionProgress(tape: t, items: items.map { .init(name: $0.name, bytes: $0.bytes) }, alreadyUsed: alreadyUsed.count > i ? alreadyUsed[i] : 0)
        }
        sealed = tapes.map { _ in [] }
        failed = tapes.map { _ in [:] }
    }

    var bytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
    /// Items sealed on every tape of the job (a duplicate's film counts only then).
    var sealedEverywhere: [String] {
        guard let first = sealed.first else { return [] }
        return items.map(\.name).filter { n in first.contains(n) && sealed.allSatisfy { $0.contains(n) } }
    }
    var title: String {
        switch kind {
        case .restore: return "Restore · \(restoreFiles.count) file\(restoreFiles.count == 1 ? "" : "s")"
        case .duplicate: return tapes.joined(separator: " + ")
        case .write: return tapes.first ?? "Tape"
        }
    }
}
