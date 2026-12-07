import Foundation

/// What AlphaReplica keeps of the version 1 compositions it writes (docs/bridge.md § 12), on disk
/// so a restart forgets nothing: per composition its items, what each finished job of it archived,
/// whether it was reported, and the reports the planner has not accepted yet.
///
/// A composition is reported once, when nothing more of it can happen in this session: no job of
/// it runs or waits, and every item not archived has left the operator's list (removed by hand, or
/// the list replaced) — an item that failed and is still listed may be tried again, and version 1
/// takes one report per composition (`POST …/archived` closes it). A report goes to `pending`
/// first and leaves it only once the planner answered 2xx; until then it is sent again, also after
/// a restart (`due`, with a growing pause between tries).
public final class CompositionLedger {
    /// An item of a composition: `id` tells it apart (where it is read from and where it lands on
    /// the tape), `name` is what the report carries.
    public struct Item: Codable, Equatable, Hashable, Sendable {
        public var id: String
        public var name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    public struct Track: Codable, Equatable, Sendable {
        public var composition: CockpitBridge.Composition
        public var items: [Item]
        public var outcomes: [CockpitBridge.Archived.JobOutcome] = []
        public var reported = false
        /// The ids some finished job archived.
        public var archived: Set<String> { outcomes.reduce(into: Set<String>()) { $0.formUnion($1.archived) } }
        public var ids: Set<String> { Set(items.map(\.id)) }
    }

    /// A report the planner has not accepted yet.
    public struct Pending: Codable, Equatable, Sendable {
        public var id: String
        public var report: CockpitBridge.Archived
        public var attempts = 0
        public var lastError: String?
        public var nextTry: Date
    }

    struct State: Codable {
        var tracks: [String: Track] = [:]
        var pending: [Pending] = []
    }

    /// nil: kept in memory only (tests, snapshots).
    public let url: URL?
    private var state = State()
    /// Why the file could not be read (it was set aside, never overwritten), once.
    public private(set) var problem: String?

    public init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            state = try Self.decoder.decode(State.self, from: Data(contentsOf: url))
        } catch {
            let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: aside)
            problem = "The record of Cockpit compositions could not be read (\(error)); it was set aside as \(aside.lastPathComponent) and a new one started."
        }
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    private func save() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(state).write(to: url, options: .atomic)
        } catch {
            problem = "The record of Cockpit compositions could not be saved (\(error))."
        }
    }

    public func track(_ id: String) -> Track? { state.tracks[id] }
    public var tracks: [Track] { Array(state.tracks.values) }

    /// The operator plans composition `c` with these items. What earlier jobs of it archived is kept
    /// (a composition used again after a restart, or after a failure), and it may be reported again
    /// if it was not accepted.
    public func begin(_ c: CockpitBridge.Composition, items: [Item]) {
        var t = state.tracks[c.id] ?? Track(composition: c, items: items)
        t.composition = c
        // Items an earlier use knew keep their place; new ones are added.
        for i in items where !t.items.contains(where: { $0.id == i.id }) { t.items.append(i) }
        if !pending.contains(where: { $0.id == c.id }) { t.reported = false }
        state.tracks[c.id] = t
        save()
    }

    /// A job of composition `id` is over.
    public func jobEnded(_ id: String, _ outcome: CockpitBridge.Archived.JobOutcome) {
        guard state.tracks[id] != nil else { return }
        state.tracks[id]!.outcomes.append(outcome)
        save()
    }

    /// The report of composition `id` if it is due now: no job of it active, and none of its items
    /// not archived still `listed` (ids in the operator's list). A due report is moved to `pending`
    /// (sent until the planner accepts it) and the composition marked reported.
    public func reportIfDue(_ id: String, active: Int, listed: Set<String>, now: Date = Date()) -> CockpitBridge.Archived? {
        guard let t = state.tracks[id], !t.reported else { return nil }
        let waiting = listed.intersection(t.ids).subtracting(t.archived)
        guard let report = CockpitBridge.Archived.report(items: t.items, finished: t.outcomes, active: active, pending: waiting) else { return nil }
        state.tracks[id]!.reported = true
        state.pending.removeAll { $0.id == id }
        state.pending.append(Pending(id: id, report: report, nextTry: now))
        save()
        return report
    }

    public var pending: [Pending] { state.pending }
    /// The reports to send now.
    public func due(now: Date = Date()) -> [Pending] { state.pending.filter { $0.nextTry <= now } }

    /// The planner accepted the report (2xx).
    public func sent(_ id: String) {
        state.pending.removeAll { $0.id == id }
        save()
    }

    /// Sending failed: tried again after a pause that doubles, from a minute up to `maxPause`.
    public static let maxPause: TimeInterval = 1800
    public func failed(_ id: String, _ why: String, now: Date = Date()) {
        guard let i = state.pending.firstIndex(where: { $0.id == id }) else { return }
        state.pending[i].attempts += 1
        state.pending[i].lastError = why
        state.pending[i].nextTry = now.addingTimeInterval(min(Self.maxPause, 60 * pow(2, Double(state.pending[i].attempts - 1))))
        save()
    }
}
