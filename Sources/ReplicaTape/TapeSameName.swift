import Foundation

/// Folders dropped (or added by Browse) into the TAPE list, and what happens when one has the name
/// of an item already listed or in a job — or would land on its tape place (Paul, 2026-12-08: ask
/// « annuler, renommer ou merger »). The app's TapeModel drives it; the logic is here to be tested.
///
/// Folders are looked at in the order dropped. One without a clash is added; the first with a clash
/// stops the queue and asks (`asking`); the answer adds, renames or merges it, or leaves it out, and
/// the queue goes on to the next folder — one question per clash, in order.
public enum TapeSameName {
    public typealias Unit = TapeSession.Unit

    public enum Choice: String, Sendable, CaseIterable { case cancel, rename, merge }

    /// A folder that cannot go into the list as it is.
    public struct Clash: Equatable, Sendable, Identifiable {
        public var id: String { folder.path }
        /// The folder dropped.
        public let folder: URL
        /// Its name (and tape path) as dropped.
        public let name: String
        /// The item it clashes with.
        public let existing: Unit
        /// `TapeItems`' words.
        public let why: String
        /// The existing item's name comes from a Cockpit composition: it is kept, only the dropped
        /// folder may be renamed.
        public let existingIsFromComposition: Bool
        /// The existing item is in a job running or waiting: it cannot change any more.
        public let existingIsInJob: Bool
        /// The name proposed for Rename (free, valid).
        public let suggestion: String
        /// Same name, the existing item a folder dropped by hand still in the list, not in a job.
        public let canMerge: Bool
        public var choices: [Choice] { canMerge ? [.cancel, .rename, .merge] : [.cancel, .rename] }
    }

    public enum Answer: Equatable, Sendable {
        case cancel
        case rename(String)
        /// The comparison of `existing.sources + [folder]` (`TapeMerge.compare`).
        case merge(TapeMerge.Report)
    }

    /// What each folder came to.
    public enum Step: Equatable, Sendable {
        case added(Unit)
        case renamed(Unit, from: String)
        case merged(Unit, folder: URL)
        case cancelled(URL)
        case refused(URL, String)
        /// Already listed (the same folder dropped again): nothing to do.
        case alreadyListed(URL)
    }

    /// What a new folder is checked against.
    public struct Context {
        /// Items of jobs running or waiting (a list replaced since may no longer hold them).
        public var inJobs: [Unit]
        /// Whether a listed item comes from a Cockpit composition.
        public var isFromComposition: (Unit) -> Bool
        /// Settings › Archive only from (empty: every folder).
        public var allowedRoots: [String]
        public init(inJobs: [Unit] = [], isFromComposition: @escaping (Unit) -> Bool = { _ in false }, allowedRoots: [String] = []) {
            self.inJobs = inJobs; self.isFromComposition = isFromComposition; self.allowedRoots = allowedRoots
        }
        func same(_ a: Unit, _ b: Unit) -> Bool { a.source.standardizedFileURL == b.source.standardizedFileURL && a.pathOnTape == b.pathOnTape }
        /// The list and the items of active jobs not in it (as `TapeModel.itemsInUse`).
        func inUse(_ items: [Unit]) -> [Unit] { items + inJobs.filter { j in !items.contains { same($0, j) } } }
        func isInJob(_ u: Unit) -> Bool { inJobs.contains { same($0, u) } }
    }

    /// The folders dropped and the question asked, between two answers.
    public struct Queue: Sendable {
        public private(set) var waiting: [URL] = []
        public private(set) var asking: Clash?
        public init() {}

        /// Folders dropped: after any still waiting, looked at in order until one asks.
        public mutating func add(_ folders: [URL], to items: inout [Unit], _ ctx: Context) -> [Step] {
            waiting += folders.map(\.standardizedFileURL)
            return run(&items, ctx)
        }

        /// The operator's answer to `asking`. Throws (the question stays) when a rename is not a free,
        /// valid name, or the merge is refused; otherwise goes on with the folders waiting.
        public mutating func answer(_ a: Answer, items: inout [Unit], _ ctx: Context) throws -> [Step] {
            guard let c = asking else { return [] }
            var steps: [Step] = []
            switch a {
            case .cancel:
                steps.append(.cancelled(c.folder))
            case .rename(let raw):
                let name = raw.trimmingCharacters(in: .whitespaces)
                if let why = renameProblem(name, folder: c.folder, items: items, ctx) { throw TapePath.Refusal(why) }
                let u = Unit(name: name, source: c.folder, pathOnTape: name, bytes: 0)
                items.append(u)
                steps.append(.renamed(u, from: c.name))
            case .merge(let report):
                // Asked again now: the list or the jobs may have changed since the question was put
                // (the listed item went into a job, was removed…). A question that no longer allows a
                // merge is updated, Cancel and Rename left.
                let now = refresh(items: items, ctx) ?? c
                guard now.canMerge else { throw TapePath.Refusal("“\(TapePath.printable(now.existing.name))” cannot take another folder: \(now.existingIsFromComposition ? "its name comes from Cockpit" : now.existingIsInJob ? "it is in a job already" : "it is not a folder of this list"). Cancel, or rename the new folder.") }
                guard ctx.same(now.existing, c.existing), let i = items.firstIndex(where: { ctx.same($0, now.existing) }) else {
                    throw TapePath.Refusal("“\(TapePath.printable(c.existing.name))” is no longer in the list as it was; compare again, or Cancel or Rename.")
                }
                let u = try TapeMerge.merged(items[i], adding: c.folder, report: report)
                items[i] = u
                steps.append(.merged(u, folder: c.folder))
            }
            asking = nil
            return steps + run(&items, ctx)
        }

        /// The question asked again against the list and the jobs as they are now (an item went into
        /// a job since: Merge is no longer offered). Returns it; nil when no question is open, or the
        /// folder no longer clashes the same way (the question then stays as it was).
        @discardableResult
        public mutating func refresh(items: [Unit], _ ctx: Context) -> Clash? {
            guard let c = asking, case .ask(let now) = TapeSameName.look(at: c.folder, items: items, ctx) else { return nil }
            asking = now
            return now
        }

        /// Leaves the question and every folder still waiting (the list was replaced, the app closed the sheet).
        public mutating func clear() -> [URL] {
            defer { waiting = []; asking = nil }
            return (asking.map { [$0.folder] } ?? []) + waiting
        }

        mutating func run(_ items: inout [Unit], _ ctx: Context) -> [Step] {
            var steps: [Step] = []
            while asking == nil, !waiting.isEmpty {
                let f = waiting.removeFirst()
                switch look(at: f, items: items, ctx) {
                case .left(let s): steps.append(s)
                case .add(let u): items.append(u); steps.append(.added(u))
                case .ask(let c): asking = c
                }
            }
            return steps
        }
    }

    enum Look { case add(Unit), ask(Clash), left(Step) }

    static func look(at folder: URL, items: [Unit], _ ctx: Context) -> Look {
        let f = folder.standardizedFileURL
        if items.contains(where: { $0.sources.contains { $0.standardizedFileURL == f } }) { return .left(.alreadyListed(f)) }
        let name = f.lastPathComponent
        do { try TapePath.validate(name) } catch { return .left(.refused(f, "\(f.path): \(error)")) }
        guard TapePath.isAllowed(source: f, roots: ctx.allowedRoots) else {
            return .left(.refused(f, "\(f.path) is outside the folders this Mac archives from (TAPE › Settings › Archive only from)."))
        }
        let unit = Unit(name: name, source: f, pathOnTape: name, bytes: 0)
        guard let (other, why) = TapeItems.firstConflict(unit, with: ctx.inUse(items)) else { return .add(unit) }
        let fromComposition = items.contains { ctx.same($0, other) } && ctx.isFromComposition(other)
        let inJob = ctx.isInJob(other)
        let listed = items.contains { ctx.same($0, other) }
        let sameName = TapeItems.key(other.name) == TapeItems.key(name)
        let samePlace = TapeItems.components(other.pathOnTape) == TapeItems.components(name)
        return .ask(Clash(folder: f, name: name, existing: other, why: why,
                          existingIsFromComposition: fromComposition, existingIsInJob: inJob,
                          suggestion: suggestion(for: f, items: items, ctx),
                          canMerge: sameName && samePlace && listed && !inJob && !fromComposition))
    }

    /// Why `name` cannot be the new name of `folder` on the tape, nil when it can: one plain folder
    /// name (TapePath's rules, no “/”, not hidden), free in the list and in active jobs (name and place).
    public static func renameProblem(_ name: String, folder: URL, items: [Unit], _ ctx: Context) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return "Type a name." }
        guard !n.contains("/") else { return "One folder name, without “/”." }
        guard !n.hasPrefix(".") else { return "A name starting with “.” would be a hidden folder on the tape." }
        do { try TapePath.validate(n) } catch { return "\(error)" }
        let u = Unit(name: n, source: folder, pathOnTape: n, bytes: 0)
        return TapeItems.conflict(u, with: ctx.inUse(items))
    }

    /// The name proposed for Rename: the folder's parent and its name (…/FILM_B/RUSHES → FILM_B_RUSHES),
    /// with _2, _3… until free and valid.
    public static func suggestion(for folder: URL, items: [Unit], _ ctx: Context) -> String {
        let name = folder.lastPathComponent
        let parent = folder.deletingLastPathComponent().lastPathComponent
        let base = parent.isEmpty || parent == "/" || parent == "Volumes" ? name : "\(parent)_\(name)"
        var tries = [base] + (2...99).map { "\(base)_\($0)" }
        if base != name { tries += (2...99).map { "\(name)_\($0)" } }
        return tries.first { renameProblem($0, folder: folder, items: items, ctx) == nil } ?? "\(name)_\(UUID().uuidString.prefix(4))"
    }

    /// A Cockpit composition's item that clashes with another of the composition is the planner's to
    /// fix: the words for it (nil when `unit` clashes with nothing).
    public static func compositionProblem(_ unit: Unit, planned: [Unit], inJobs: [Unit]) -> String? {
        if let (other, why) = TapeItems.firstConflict(unit, with: planned) {
            if TapeItems.key(other.name) == TapeItems.key(unit.name) {
                return "the composition names two items “\(TapePath.printable(unit.name))” (\(other.source.path) and \(unit.source.path)). Names come from Cockpit: the planner must give them different names; nothing is renamed or merged here."
            }
            return "\(why) The composition comes from Cockpit: the planner must change it."
        }
        return TapeItems.conflict(unit, with: inJobs)
    }
}
