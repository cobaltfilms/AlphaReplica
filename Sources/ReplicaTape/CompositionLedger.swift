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
/// a restart (`due`, with a growing pause between tries) — unless the planner refused it for good
/// (400, 404, 409, 410, 422): it is then kept, marked `refused` with the planner's message, and
/// not sent again on its own; the operator may send it again (`sendAgain`). Not authorised (401,
/// 403: the planner token) is not for good: it waits (`unauthorised`) until the settings change
/// (`settingsChanged`) or the next launch, then is sent again. Any other answer is tried again
/// later. A composition reported (accepted or not) is never reported a second time.
///
/// The file decodes with defaults for keys it lacks (a record written by another version); a
/// record that cannot be read is left out and the file copied aside first; a file that cannot be
/// parsed at all is set aside whole. A save that fails is said when it happens (`onProblem`).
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
        public init(composition: CockpitBridge.Composition, items: [Item], outcomes: [CockpitBridge.Archived.JobOutcome] = [], reported: Bool = false) {
            self.composition = composition; self.items = items; self.outcomes = outcomes; self.reported = reported
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            composition = try c.decode(CockpitBridge.Composition.self, forKey: .composition)
            items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
            outcomes = try c.decodeIfPresent([CockpitBridge.Archived.JobOutcome].self, forKey: .outcomes) ?? []
            reported = try c.decodeIfPresent(Bool.self, forKey: .reported) ?? false
        }
    }

    /// A report the planner has not accepted yet.
    public struct Pending: Codable, Equatable, Sendable {
        public var id: String
        public var report: CockpitBridge.Archived
        public var attempts = 0
        public var lastError: String?
        public var nextTry: Date
        /// The planner refused it for good (its message): kept, shown, not sent again unless the
        /// operator asks (`sendAgain`).
        public var refused: String?
        /// The planner answered « not authorised » (its message): waits for the settings to change
        /// (`settingsChanged`) or the next launch.
        public var unauthorised: String?
        public init(id: String, report: CockpitBridge.Archived, attempts: Int = 0, lastError: String? = nil, nextTry: Date,
                    refused: String? = nil, unauthorised: String? = nil) {
            self.id = id; self.report = report; self.attempts = attempts; self.lastError = lastError; self.nextTry = nextTry
            self.refused = refused; self.unauthorised = unauthorised
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            report = try c.decode(CockpitBridge.Archived.self, forKey: .report)
            attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
            lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
            nextTry = try c.decodeIfPresent(Date.self, forKey: .nextTry) ?? Date(timeIntervalSince1970: 0)
            refused = try c.decodeIfPresent(String.self, forKey: .refused)
            unauthorised = try c.decodeIfPresent(String.self, forKey: .unauthorised)
        }
    }

    /// One record of the file, read on its own: a record that cannot be read is left out, not the file.
    struct Lossy<T: Decodable>: Decodable {
        var value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    struct State: Codable {
        var tracks: [String: Track] = [:]
        var pending: [Pending] = []
        init() {}
        enum CodingKeys: String, CodingKey { case tracks, pending }
        /// Records left out because they could not be read.
        var dropped = 0
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let t = try c.decodeIfPresent([String: Lossy<Track>].self, forKey: .tracks) ?? [:]
            let p = try c.decodeIfPresent([Lossy<Pending>].self, forKey: .pending) ?? []
            tracks = t.compactMapValues(\.value)
            pending = p.compactMap(\.value)
            dropped = (t.count - tracks.count) + (p.count - pending.count)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(tracks, forKey: .tracks)
            try c.encode(pending, forKey: .pending)
        }
    }

    /// nil: kept in memory only (tests, snapshots).
    public let url: URL?
    private var state = State()
    /// Why the file could not be read or saved (it was set aside, never overwritten), the last time.
    public private(set) var problem: String?
    /// Told at once when the record cannot be saved (the app's log), and of a refusal for good.
    public var onProblem: ((String) -> Void)?

    public init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        do {
            state = try Self.decoder.decode(State.self, from: Data(contentsOf: url))
            if state.dropped > 0 {
                let copy = url.appendingPathExtension("partly-unreadable-\(stamp)")
                try? FileManager.default.copyItem(at: url, to: copy)
                problem = "\(state.dropped) record\(state.dropped == 1 ? "" : "s") of Cockpit compositions could not be read and \(state.dropped == 1 ? "was" : "were") left out; the file as it was is kept as \(copy.lastPathComponent)."
            }
        } catch {
            let aside = url.appendingPathExtension("unreadable-\(stamp)")
            try? FileManager.default.moveItem(at: url, to: aside)
            problem = "The record of Cockpit compositions could not be read (\(error)); it was set aside as \(aside.lastPathComponent) and a new one started."
        }
        // A launch: reports held back as not authorised are sent again (the token may have changed).
        if state.pending.contains(where: { $0.unauthorised != nil }) { settingsChanged(); }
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
            let why = "The record of Cockpit compositions could not be saved (\(error)): what AlphaReplica keeps for Cockpit is lost if it quits now."
            problem = why
            onProblem?(why)
        }
    }

    public func track(_ id: String) -> Track? { state.tracks[id] }
    public var tracks: [Track] { Array(state.tracks.values) }

    /// The operator plans composition `c` with these items. What earlier jobs of it archived is kept
    /// (a composition used again after a restart, or after a failure). One already reported stays
    /// reported (`Track.reported`): no second report.
    public func begin(_ c: CockpitBridge.Composition, items: [Item]) {
        var t = state.tracks[c.id] ?? Track(composition: c, items: items)
        t.composition = c
        // Items an earlier use knew keep their place; new ones are added.
        for i in items where !t.items.contains(where: { $0.id == i.id }) { t.items.append(i) }
        // Reported once, for good: used again, it is not reported a second time (version 1 takes one
        // report per composition), whether the planner accepted the report, has yet to, or refused it.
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
    /// The reports refused for good by the planner (kept to be seen, not sent again on their own).
    public var refused: [Pending] { state.pending.filter { $0.refused != nil } }
    /// The reports held back as not authorised, until the settings change or the next launch.
    public var unauthorised: [Pending] { state.pending.filter { $0.refused == nil && $0.unauthorised != nil } }
    /// The reports still to be sent (now or later, once the token is fixed included).
    public var toSend: [Pending] { state.pending.filter { $0.refused == nil } }
    /// The reports to send now.
    public func due(now: Date = Date()) -> [Pending] {
        state.pending.filter { $0.refused == nil && $0.unauthorised == nil && $0.nextTry <= now }
    }

    /// The operator asks for a report the planner refused (or did not authorise) to be sent again:
    /// due now, its tries counted afresh. Returns false when there is no such report.
    @discardableResult
    public func sendAgain(_ id: String, now: Date = Date()) -> Bool {
        guard let i = state.pending.firstIndex(where: { $0.id == id }) else { return false }
        state.pending[i].refused = nil
        state.pending[i].unauthorised = nil
        state.pending[i].attempts = 0
        state.pending[i].nextTry = now
        save()
        return true
    }

    /// The planner's address or token changed (or AlphaReplica started): reports held back as not
    /// authorised are due now.
    public func settingsChanged(now: Date = Date()) {
        var changed = false
        for i in state.pending.indices where state.pending[i].unauthorised != nil {
            state.pending[i].unauthorised = nil
            state.pending[i].nextTry = now
            changed = true
        }
        if changed { save() }
    }

    /// The planner accepted the report (2xx).
    public func sent(_ id: String) {
        state.pending.removeAll { $0.id == id }
        save()
    }

    /// How a send failed.
    public enum Failure: Equatable, Sendable {
        /// Tried again after a pause.
        case transient
        /// Not authorised (401, 403): waits for the settings to change, or the next launch.
        case unauthorised
        /// Refused for good (400, 404, 409, 410, 422): kept, not sent again unless asked.
        case permanent

        public init(_ error: Error) {
            guard let r = error as? CockpitBridge.Refusal else { self = .transient; return }
            self = r.isUnauthorised ? .unauthorised : r.isPermanent ? .permanent : .transient
        }
    }

    /// Sending failed: tried again after a pause that doubles, from a minute up to `maxPause`.
    /// `.permanent` (the planner refused it): not sent again on its own, kept as refused with `why`,
    /// and said (`onProblem`). `.unauthorised`: held until the settings change or the next launch,
    /// and said once.
    public static let maxPause: TimeInterval = 1800
    public func failed(_ id: String, _ why: String, as kind: Failure, now: Date = Date()) {
        guard let i = state.pending.firstIndex(where: { $0.id == id }) else { return }
        state.pending[i].attempts += 1
        state.pending[i].lastError = why
        switch kind {
        case .permanent:
            state.pending[i].refused = why
            state.pending[i].nextTry = .distantFuture
            onProblem?("Composition \(id): the report was refused by the planner: \(why). It is not sent again on its own (Send again in TAPE › From Cockpit); it stays in \(url?.lastPathComponent ?? "the record").")
        case .unauthorised:
            let first = state.pending[i].unauthorised == nil
            state.pending[i].unauthorised = why
            if first { onProblem?("Composition \(id): Cockpit did not authorise the report (\(why)): check the planner token in Settings › Tape › Cockpit bridge. It is sent again once the settings change, or at the next launch.") }
        case .transient:
            state.pending[i].nextTry = now.addingTimeInterval(min(Self.maxPause, 60 * pow(2, Double(state.pending[i].attempts - 1))))
        }
        save()
    }
    public func failed(_ id: String, _ why: String, permanent: Bool = false, now: Date = Date()) {
        failed(id, why, as: permanent ? .permanent : .transient, now: now)
    }
}
