import Foundation

/// Where a batch is, as `replica batch status --json` prints it. The app keeps it up to date on disk.
/// Keys are only ever added (docs/scripting.md): scripts read this.
public struct BatchStatus: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// In the app, waiting for somebody to start it.
        case prepared
        /// Started: the app looks at the disks again before it copies.
        case checking
        case running
        /// Every job is done.
        case done
        /// Every job ended, at least one of them badly. Starting it again goes on with those.
        case failed
        /// Stopped by the operator or on request. Starting it again goes on.
        case stopped
        /// The app quit while it ran. Starting it again goes on.
        case interrupted
        /// Taken out of the app without being finished.
        case removed
        public var isActive: Bool { self == .checking || self == .running }
        public var isOver: Bool { self == .done || self == .removed }
        public var canStart: Bool { !isActive && !isOver }
    }
    public enum JobState: String, Codable, Sendable { case pending, queued, running, done, failed, stopped }

    public struct Failure: Codable, Sendable, Equatable {
        public var path: String
        public var kind: String
        public var detail: String
        public init(path: String, kind: String, detail: String) { self.path = path; self.kind = kind; self.detail = detail }
    }
    public struct Destination: Codable, Sendable, Equatable {
        public var path: String
        /// "pending", then "sealed" (read back, MHL written), "copied" (sizes only) or "failed".
        public var state = "pending"
        public var filesVerified = 0
        public var mhl: String?
        public var failureCount = 0
        /// The first 50.
        public var failures: [Failure] = []
        public init(path: String) { self.path = path }
    }
    public struct Job: Codable, Sendable, Equatable {
        public var id: String
        public var state: JobState = .pending
        /// Every copy of it was read back and matched. The key to look at before trusting a copy.
        public var sealed = false
        /// Its id in the job journal.
        public var journalID: UUID
        public var from: String
        public var label: String
        public var files: Int
        public var bytes: UInt64
        public var phase: String?
        /// Of the phase going on.
        public var percent: Double?
        public var bytesPerSecond: Double?
        public var destinations: [Destination]
        /// Warnings and errors of its log, the last 50.
        public var messages: [String] = []
        /// The source returned different data when read again, or could not be read: do not reuse it.
        public var sourceFailing = false
        public var certificate: String?
    }

    public var id: String
    public var name: String
    public var note: String
    public var state: State = .prepared
    public var sealed = false
    public var created: Date
    public var started: Date?
    public var finished: Date?
    /// Why it did not start, the last time it was asked to.
    public var problems: [BatchProblem] = []
    public var jobs: [Job]

    init(id: String, batch: Batch, plan: BatchPlan) {
        self.id = id; name = batch.name; note = batch.note; created = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        jobs = batch.jobs.map { j in
            let p = plan.jobs.first { $0.id == j.id }
            return Job(id: j.id, journalID: UUID(), from: j.from, label: j.shownLabel, files: p?.files ?? 0, bytes: p?.bytes ?? 0,
                       destinations: j.destinations.map { Destination(path: $0.path) })
        }
    }

    /// Jobs that still have something to copy.
    public var remaining: Set<String> { Set(jobs.filter { $0.state != .done }.map(\.id)) }

    /// Of `replica batch … --wait`: 0 done · 1 something failed, or it could not start · 4 stopped,
    /// interrupted or removed · 5 not finished.
    public var exitCode: Int32 {
        switch state {
        case .done: return 0
        case .failed: return 1
        case .stopped, .interrupted, .removed: return 4
        case .prepared: return problems.isEmpty ? 5 : 1
        case .checking, .running: return 5
        }
    }

    /// The state its jobs add up to, once it was started.
    public mutating func settle(now: Date = Date()) {
        let states = jobs.map(\.state)
        sealed = jobs.allSatisfy(\.sealed)
        if states.contains(.running) || states.contains(.queued) { state = .running; finished = nil; return }
        state = states.allSatisfy { $0 == .done } ? .done : states.contains(.failed) ? .failed : .stopped
        if finished == nil { finished = now }
    }

    /// Read again by a new run of the app: what was going on is not any more.
    public mutating func interrupt() {
        guard state.isActive else { return }
        for i in jobs.indices where jobs[i].state == .running || jobs[i].state == .queued {
            jobs[i].state = .stopped; jobs[i].phase = nil; jobs[i].percent = nil; jobs[i].bytesPerSecond = nil
        }
        state = .interrupted
    }
}

public enum BatchJSON {
    public static func text<T: Encodable>(_ v: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return String(decoding: try e.encode(v), as: UTF8.self)
    }
    public static func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try d.decode(type, from: Data(contentsOf: url))
    }
}
