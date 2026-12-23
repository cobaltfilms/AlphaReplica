import Foundation
import ReplicaHash
import ReplicaEngine

/// A sync kept under a name: two folders and how to bring them together. What the app's SYNC shows and
/// `replica sync run` does.
public struct SyncTask: Codable, Sendable, Equatable, Identifiable {
    public enum Direction: String, Codable, Sendable, CaseIterable {
        case twoWay = "two-way", aToB = "a-to-b", bToA = "b-to-a", mirrorA = "mirror-a", mirrorB = "mirror-b"
        public var mirror: SyncSide? { self == .mirrorA ? .a : self == .mirrorB ? .b : nil }
        public var only: SyncSide? { self == .aToB ? .a : self == .bToA ? .b : nil }
        /// The side nothing is written on.
        public var readOnly: SyncSide? { mirror ?? only }
    }
    public enum Structure: String, Codable, Sendable, CaseIterable { case keep, asA = "as-a", asB = "as-b" }

    public var id = UUID().uuidString.lowercased()
    public var name = ""
    public var a = "", b = ""
    public var direction = Direction.twoWay
    public var structure = Structure.keep
    public var sameNames = false
    public var copySimilar = false
    public var changedOnce = SyncOptions.Once.replace
    public var changedBoth = SyncOptions.Both.ask
    public var removed = SyncOptions.Removed.ask
    /// Files at one path with one size are read whole every time.
    public var readWhole = false
    public var filter = SyncFilter()
    public var manner = SyncRun.Manner()
    public var schedule = SyncSchedule()
    /// Runs by itself only if it would not remove more files than this. 0: no limit.
    public var removeLimit = 50
    /// Both sides read whole and compared, every so many days. 0: never.
    public var checkEvery = 0
    public var notify = true
    /// Programs started before (it stops the sync by failing) and after.
    public var before = "", after = ""
    public var created = Date()
    public init(name: String = "", a: String = "", b: String = "") { self.name = name; self.a = a; self.b = b }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = SyncTask()
        func get<T: Decodable>(_ k: CodingKeys, _ v: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? v }
        id = try get(.id, z.id); name = try get(.name, z.name); a = try get(.a, z.a); b = try get(.b, z.b)
        direction = try get(.direction, z.direction); structure = try get(.structure, z.structure)
        sameNames = try get(.sameNames, z.sameNames); copySimilar = try get(.copySimilar, z.copySimilar)
        changedOnce = try get(.changedOnce, z.changedOnce); changedBoth = try get(.changedBoth, z.changedBoth); removed = try get(.removed, z.removed)
        readWhole = try get(.readWhole, z.readWhole); filter = try get(.filter, z.filter); manner = try get(.manner, z.manner)
        schedule = try get(.schedule, z.schedule); removeLimit = try get(.removeLimit, z.removeLimit); checkEvery = try get(.checkEvery, z.checkEvery)
        notify = try get(.notify, z.notify); before = try get(.before, z.before); after = try get(.after, z.after); created = try get(.created, z.created)
    }

    /// Reads a task as a script or a person wrote it: what is not said keeps its default, and a key that
    /// means nothing is refused rather than ignored.
    public init(json: Data) throws {
        do { self = try SyncStore.read(SyncTask.self, json) }
        catch let DecodingError.dataCorrupted(c) { throw SyncError("the task cannot be read: \(c.debugDescription)") }
        catch let DecodingError.typeMismatch(_, c) { throw SyncError("the task cannot be read: \(c.codingPath.map(\.stringValue).joined(separator: ".")): \(c.debugDescription)") }
        catch let DecodingError.keyNotFound(k, c) { throw SyncError("the task cannot be read: \((c.codingPath.map(\.stringValue) + [k.stringValue]).joined(separator: ".")) is missing") }
        let given = try JSONSerialization.jsonObject(with: json), kept = try JSONSerialization.jsonObject(with: Data(SyncStore.text(self).utf8))
        func lost(_ g: Any, _ k: Any?, _ path: String) -> [String] {
            if g is NSNull { return [] }
            if let g = g as? [String: Any] {
                guard let k = k as? [String: Any] else { return [path] }
                return g.sorted { $0.key < $1.key }.flatMap { lost($0.value, k[$0.key], path.isEmpty ? $0.key : path + "." + $0.key) }
            }
            if let g = g as? [Any], let k = k as? [Any] { return g.enumerated().flatMap { lost($0.element, $0.offset < k.count ? k[$0.offset] : nil, "\(path)[\($0.offset)]") } }
            return k == nil ? [path] : []
        }
        let unknown = lost(given, kept, "")
        guard unknown.isEmpty else { throw SyncError("unknown key \(unknown.joined(separator: ", "))") }
    }

    public var options: SyncOptions {
        var o = SyncOptions()
        o.mirror = direction.mirror; o.only = direction.only
        if o.mirror == nil { o.foldersFrom = structure == .asA ? .a : structure == .asB ? .b : nil; o.sameNames = o.foldersFrom != nil && sameNames }
        o.copySimilar = copySimilar; o.checkSame = readWhole
        o.changedOnce = changedOnce; o.changedBoth = changedBoth; o.removed = removed
        return o
    }
    public func path(_ s: SyncSide) -> String { ((s == .a ? a : b) as NSString).expandingTildeInPath }
    public func url(_ s: SyncSide) -> URL { URL(fileURLWithPath: path(s), isDirectory: true) }
    public var bothThere: Bool { (try? SyncRun(a: url(.a), b: url(.b))) != nil }

    public var problems: [String] {
        var out: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { out.append("a name is needed") }
        for s in [SyncSide.a, .b] where !path(s).hasPrefix("/") { out.append("folder \(s.rawValue.uppercased()) must be an absolute path") }
        if let p = options.problem { out.append(p) }
        out += filter.problems.map { "filter: " + $0 } + schedule.problems.map { "schedule: " + $0 }
        if !(1...32).contains(manner.parallel) { out.append("parallel is 1 to 32") }
        if min(manner.versions, manner.days, removeLimit, checkEvery) < 0 { out.append("limits cannot be negative") }
        for s in [before, after] where !s.isEmpty && !(s as NSString).expandingTildeInPath.hasPrefix("/") { out.append("\(s) must be an absolute path") }
        return out
    }
}

/// One time a saved sync ran.
public struct SyncRecord: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case sync, check }
    public var id = UUID()
    public var kind = Kind.sync
    public var start: Date, end: Date
    public var copied = 0, replaced = 0, removed = 0, moved = 0, bytes: UInt64 = 0
    public var failed = 0, toDecide = 0
    /// What went wrong, or what a check found; the first lines of it.
    public var details: [String] = []
    public var stopped = false
    public init(kind: Kind = .sync, start: Date, end: Date) { self.kind = kind; self.start = start; self.end = end }
    public var ok: Bool { failed == 0 && !stopped && details.isEmpty }

    public var summary: String {
        if kind == .check { return details.isEmpty ? (stopped ? "Stopped" : "All the same, \(copied) files read") : "\(failed) not the same" }
        var p: [String] = []
        for (n, w) in [(copied, "copied"), (replaced, "replaced"), (moved, "moved"), (removed, "removed"), (failed, "failed"), (toDecide, "to decide")] where n > 0 { p.append("\(n) \(w)") }
        if p.isEmpty, let d = details.first { return d }
        return (p.isEmpty ? "Nothing to do" : p.joined(separator: ", ")) + (stopped ? ", stopped" : "")
    }
}

/// The saved syncs, one folder each in `Application Support/AlphaReplica/syncs`: `task.json`, the state
/// of the last sync, the last runs. The app and the command line both read and write it.
public final class SyncStore: @unchecked Sendable {
    public let root: URL
    private let fm = FileManager.default
    public init(root: URL) { self.root = root }
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica/syncs", isDirectory: true)
    }
    private static func valid(_ id: String) -> Bool { !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601; return e
    }
    static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    public static func text<T: Encodable>(_ v: T) throws -> String { String(decoding: try encoder().encode(v), as: UTF8.self) }
    public static func read<T: Decodable>(_ t: T.Type, _ d: Data) throws -> T { try decoder().decode(t, from: d) }

    public func tasks() -> [SyncTask] {
        ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter(Self.valid).compactMap { id in
            guard let d = try? Data(contentsOf: folder(id).appendingPathComponent("task.json")), var t = try? Self.read(SyncTask.self, d) else { return nil }
            t.id = id
            return t
        }.sorted { ($0.created, $0.id) < ($1.created, $1.id) }
    }
    /// By id, or by name (case aside) when only one has it.
    public func task(_ key: String) throws -> SyncTask {
        let all = tasks()
        if let t = all.first(where: { $0.id == key }) { return t }
        let named = all.filter { $0.name.compare(key, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        guard named.count <= 1 else { throw SyncError("several syncs are called “\(key)”: use the id (replica sync list)") }
        guard let t = named.first else { throw SyncError("no saved sync “\(key)” (replica sync list)") }
        return t
    }
    public func save(_ t: SyncTask) throws {
        guard Self.valid(t.id) else { throw SyncError("“\(t.id)” cannot be an id: letters, digits and dashes") }
        try fm.createDirectory(at: folder(t.id), withIntermediateDirectories: true)
        try Data(Self.text(t).utf8).write(to: folder(t.id).appendingPathComponent("task.json"), options: .atomic)
    }
    /// Forgets the sync, its state and its runs. The two folders and their archives are not touched.
    public func remove(_ id: String) throws {
        guard Self.valid(id), fm.fileExists(atPath: folder(id).path) else { throw SyncError("no saved sync “\(id)”") }
        try fm.removeItem(at: folder(id))
    }

    // MARK: State

    /// One state per pair of places: another disk under the same name starts with none.
    private func stateFile(_ id: String, _ run: SyncRun) -> URL {
        let key = zip(run.volumes, [run.a.path, run.b.path]).map { $0 + "\0" + $1 }.joined(separator: "\0")
        return folder(id).appendingPathComponent("state-\(HashAlgorithm.xxh64.digest(of: Data(key.utf8))).plist")
    }
    /// Nil before the first sync. One that cannot be read is an error: without it a removed file would come back.
    public func state(_ id: String, _ run: SyncRun) throws -> SyncBaseline? {
        let f = stateFile(id, run)
        guard fm.fileExists(atPath: f.path) else { return nil }
        return try SyncBaseline(data: Data(contentsOf: f))
    }
    public func save(_ s: SyncBaseline, _ id: String, _ run: SyncRun) throws {
        // Not for a sync deleted meanwhile.
        guard fm.fileExists(atPath: folder(id).appendingPathComponent("task.json").path) else { return }
        try s.data().write(to: stateFile(id, run), options: .atomic)
    }

    /// What a side held when it was last listed: only for a network volume.
    private func memoryFile(_ id: String, _ run: SyncRun, _ s: SyncSide) -> URL {
        let key = run.volumes[s == .a ? 0 : 1] + "\0" + run.url(s).path
        return folder(id).appendingPathComponent("tree-\(s.rawValue)-\(HashAlgorithm.xxh64.digest(of: Data(key.utf8))).bin")
    }
    func memory(_ id: String, _ run: SyncRun, relist: Bool, all: Bool = false) -> [SyncSide: SyncMemory] {
        var out: [SyncSide: SyncMemory] = [:]
        for s in [SyncSide.a, .b] where all || !SyncTree.isLocal(run.url(s)) {
            out[s] = (try? Data(contentsOf: memoryFile(id, run, s))).flatMap { SyncMemory(data: $0, relist: relist) } ?? SyncMemory(relist: relist)
        }
        return out
    }
    /// Not kept: the next comparison only takes longer.
    func save(_ m: [SyncSide: SyncMemory], _ id: String, _ run: SyncRun) {
        guard fm.fileExists(atPath: folder(id).appendingPathComponent("task.json").path) else { return }
        for (s, x) in m { try? x.data().write(to: memoryFile(id, run, s), options: .atomic) }
    }

    // MARK: Runs

    public func runs(_ id: String) -> [SyncRecord] {
        guard let d = try? Data(contentsOf: folder(id).appendingPathComponent("runs.json")) else { return [] }
        return (try? Self.read([SyncRecord].self, d)) ?? []
    }
    /// Newest first, the last 200.
    public func add(_ r: SyncRecord, _ id: String) {
        guard fm.fileExists(atPath: folder(id).path) else { return }
        try? Data(Self.text(Array(([r] + runs(id)).prefix(200))).utf8).write(to: folder(id).appendingPathComponent("runs.json"), options: .atomic)
    }

    public final class Lock { private let fd: Int32; fileprivate init(_ fd: Int32) { self.fd = fd }; deinit { close(fd) } }
    /// One run at a time for a sync, whoever starts it; released when the process ends, however it does.
    public func lock(_ id: String) throws -> Lock {
        let fd = open(folder(id).appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw SyncError("no saved sync “\(id)”") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw SyncError("this sync is already running") }
        return Lock(fd)
    }
}

/// A saved sync at work: compares, carries out, checks, and keeps its state and its runs.
public final class SyncJob: @unchecked Sendable {
    public let task: SyncTask
    public let store: SyncStore
    public let run: SyncRun
    private let lock: SyncStore.Lock

    public init(_ task: SyncTask, _ store: SyncStore) throws {
        if let p = task.problems.first { throw SyncError("\(task.name): \(p)") }
        lock = try store.lock(task.id)
        run = try SyncRun(a: task.url(.a), b: task.url(.b))
        self.task = task; self.store = store
    }
    public func cancel() { run.cancel() }

    /// Tests: disks of this Mac are remembered too.
    var remembersAll = false

    /// - Parameter relist: lists every folder, also those of a network volume that did not change.
    public func compare(relist: Bool = false) throws -> SyncPlan {
        var state = try store.state(task.id, run)
        let memory = store.memory(task.id, run, relist: relist || task.readWhole, all: remembersAll)
        // Stopped or failed too: the folders listed so far need not be again.
        defer { store.save(memory, task.id, run) }
        let plan = try run.plan(task.options, task.filter, baseline: state, memory: memory)
        var new = state ?? SyncBaseline()
        run.learn(plan, into: &new)
        if new != state { state = new; try store.save(new, task.id, run) }
        return plan
    }
    public func document(_ plan: SyncPlan) -> SyncDocument {
        var d = SyncDocument(plan, a: run.a, b: run.b)
        d.task = task.id
        return d
    }

    /// Files that differ and stay so: not asked again until one changes.
    public func leave(_ pairs: [(a: String, b: String)]) throws {
        guard !pairs.isEmpty else { return }
        var state = try store.state(task.id, run) ?? SyncBaseline(volumes: run.volumes)
        run.leave(pairs, in: &state)
        try store.save(state, task.id, run)
    }

    public func apply(_ plan: SyncPlan, toDecide: Int = 0, retryPause: Double = 2,
                      progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> SyncRun.Outcome {
        let start = Date()
        do {
            try script(task.before, "before", [:])
            let o = try run.apply(plan, task.manner, retryPause: retryPause, progress: progress)
            var state = try store.state(task.id, run) ?? SyncBaseline(volumes: run.volumes)
            run.learn(plan, o, into: &state)
            try store.save(state, task.id, run)
            var r = SyncRecord(start: start, end: Date())
            r.copied = o.copied; r.replaced = o.replaced; r.removed = o.removed; r.moved = o.moved; r.bytes = o.bytes
            r.failed = o.failures.count; r.toDecide = toDecide; r.stopped = o.stopped
            r.details = o.failures.prefix(20).map { "\($0.side.rawValue.uppercased()): \($0.path): \($0.detail)" }
            do {
                try script(task.after, "after", ["REPLICA_SYNC_COPIED": "\(o.copied)", "REPLICA_SYNC_REPLACED": "\(o.replaced)", "REPLICA_SYNC_REMOVED": "\(o.removed)",
                                                 "REPLICA_SYNC_MOVED": "\(o.moved)", "REPLICA_SYNC_FAILED": "\(o.failures.count)", "REPLICA_SYNC_TO_DECIDE": "\(toDecide)"])
            } catch { r.details.append("\(error)") }
            store.add(r, task.id)
            return o
        } catch { note(error, start); throw error }
    }

    /// Without anyone there: what needs a decision is left out, and too many removals stop it.
    public func unattended(planned: (SyncPlan) -> Void = { _ in }, progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> (plan: SyncPlan, outcome: SyncRun.Outcome) {
        let start = Date(), plan: SyncPlan
        do {
            plan = try compare()
            if task.removeLimit > 0, plan.removes.count > task.removeLimit {
                throw SyncError("It would remove \(plan.removes.count) files, more than the \(task.removeLimit) allowed without asking. Nothing was done.")
            }
        } catch { note(error, start); throw error }
        planned(plan)
        return (plan, try apply(plan, toDecide: plan.toDecide, progress: progress))
    }

    public func check(progress: @escaping @Sendable (_ bytes: UInt64, _ files: Int) -> Void = { _, _ in }) throws -> SyncRun.Check {
        let start = Date()
        do {
            let c = run.check(try compare(relist: true), progress: progress)
            var r = SyncRecord(kind: .check, start: start, end: Date())
            r.copied = c.files; r.bytes = c.bytes; r.failed = c.different.count + c.unreadable.count; r.stopped = c.stopped; r.toDecide = c.notOnBoth
            r.details = (c.different.map { "Not the same: \($0)" } + c.unreadable.map { "Could not be read: \($0)" }).prefix(20).map { $0 }
            store.add(r, task.id)
            return c
        } catch { note(error, start, .check); throw error }
    }

    private func note(_ error: Error, _ start: Date, _ kind: SyncRecord.Kind = .sync) {
        var r = SyncRecord(kind: kind, start: start, end: Date())
        if run.isCancelled { r.stopped = true } else { r.failed = 1; r.details = ["\(error)"] }
        store.add(r, task.id)
    }

    private func script(_ path: String, _ when: String, _ more: [String: String]) throws {
        guard !path.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        p.environment = ProcessInfo.processInfo.environment.merging(more) { $1 }
            .merging(["REPLICA_SYNC": task.name, "REPLICA_SYNC_ID": task.id, "REPLICA_SYNC_A": run.a.path, "REPLICA_SYNC_B": run.b.path]) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.standardError            // stdout is the caller's
        do { try p.run() } catch { throw SyncError("the program to run \(when) could not start: \(error.localizedDescription)") }
        while p.isRunning { if run.isCancelled { p.terminate() }; Thread.sleep(forTimeInterval: 0.05) }
        guard p.terminationStatus == 0 else { throw SyncError("the program to run \(when) ended with \(p.terminationStatus)" + (when == "before" ? ": nothing was done" : "")) }
    }
}

extension SyncRun {
    func leave(_ pairs: [(a: String, b: String)], in state: inout SyncBaseline) {
        for p in pairs {
            guard let x = try? look(.a, p.a), let y = try? look(.b, p.b) else { continue }
            state.learn(.init(x), .init(y), differs: true)
        }
    }
}
