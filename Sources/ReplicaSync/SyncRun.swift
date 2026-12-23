import Foundation
import ReplicaEngine
import ReplicaHash

public struct SyncError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Two folders compared, and a plan carried out. Comparing reads and never writes.
public final class SyncRun: @unchecked Sendable {
    public let a: URL
    public let b: URL
    private let devices: [SyncSide: dev_t]
    private let lock = NSLock()
    private var stopped = false

    public init(a: URL, b: URL) throws {
        self.a = a.resolvingSymlinksInPath().standardizedFileURL
        self.b = b.resolvingSymlinksInPath().standardizedFileURL
        var devices: [SyncSide: dev_t] = [:]
        var ids: [ino_t] = []
        for (side, url) in [(SyncSide.a, self.a), (.b, self.b)] {
            var st = stat()
            guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw SyncError("\(url.path) is not there, or is not a folder.") }
            // A leftover folder where a volume is usually mounted: everything would look missing.
            var root = stat()
            if url.path.hasPrefix("/Volumes/"), stat("/Volumes", &root) == 0, root.st_dev == st.st_dev {
                throw SyncError("\(url.path): no volume is mounted there.")
            }
            devices[side] = st.st_dev
            ids.append(st.st_ino)
        }
        self.devices = devices
        if devices[.a] == devices[.b], ids[0] == ids[1] { throw SyncError("The two folders are the same one.") }
        let pa = PathCollisions.key(self.a.path, caseInsensitive: true) + "/", pb = PathCollisions.key(self.b.path, caseInsensitive: true) + "/"
        if pa.hasPrefix(pb) || pb.hasPrefix(pa) { throw SyncError("One folder is inside the other.") }
    }

    public func url(_ side: SyncSide) -> URL { side == .a ? a : b }
    /// Whether `url` is on one of the two sides (a report must not be written there).
    public func contains(_ url: URL) -> Bool {
        let p = PathCollisions.key(url.resolvingSymlinksInPath().standardizedFileURL.path, caseInsensitive: true) + "/"
        return [a, b].contains { p.hasPrefix(PathCollisions.key($0.path, caseInsensitive: true) + "/") }
    }

    /// Where a comparison is: first both sides are listed, then files that may be the same are read.
    public struct Looking: Sendable, Equatable {
        public struct Side: Sendable, Equatable { public var files = 0, folder = "", done = false }
        public var a = Side(), b = Side()
        /// Files read, and to read, once both sides are listed.
        public var read = 0, toRead = 0
        public init() {}
    }
    private var looking = Looking()
    private var tell: (@Sendable (Looking) -> Void)?
    /// Called from several threads, for every folder listed and every file read.
    public func onLooking(_ f: (@Sendable (Looking) -> Void)?) { lock.withLock { tell = f } }
    private func look(_ change: (inout Looking) -> Void) {
        let (f, l) = lock.withLock { () -> ((@Sendable (Looking) -> Void)?, Looking) in change(&looking); return (tell, looking) }
        f?(l)
    }

    public func cancel() { lock.withLock { stopped = true } }
    public var isCancelled: Bool { lock.withLock { stopped } }

    /// The volumes the two folders are on, to know them again: a UUID, or the share's address.
    public private(set) lazy var volumes: [String] = {
        [a, b].map { u in
            if let id = (try? u.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString { return id }
            var fs = statfs()
            guard statfs(u.path, &fs) == 0 else { return "" }
            return withUnsafePointer(to: &fs.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
        }
    }()

    /// - Parameter fullRead: whole files are read to tell whether they are the same, not pieces.
    public func plan(_ options: SyncOptions = SyncOptions(), ignore: [String] = [], fullRead: Bool = false) throws -> SyncPlan {
        try plan(options, SyncFilter(leaveOut: ignore), baseline: nil, fullRead: fullRead)
    }

    /// - Parameters:
    ///   - baseline: the state of the last sync; it must be of these two volumes (`volumes`).
    ///   - memory: what each network volume held when it was last listed; learns from this one, even stopped half way.
    public func plan(_ options: SyncOptions, _ filter: SyncFilter, baseline: SyncBaseline?, memory: [SyncSide: SyncMemory] = [:], fullRead: Bool = false) throws -> SyncPlan {
        if let p = options.problem { throw SyncError(p) }
        if let p = filter.problems.first { throw SyncError("filter: \(p)") }
        // Both sides at once: they are two volumes.
        look { $0 = Looking() }
        var trees: [Result<SyncTree, Error>?] = [nil, nil]
        let box = NSLock()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let side: WritableKeyPath<Looking, Looking.Side> & Sendable = i == 0 ? \.a : \.b
            let r = Result {
                try SyncTree.scan(i == 0 ? a : b, filter, memory: memory[i == 0 ? .a : .b], cancelled: { self.isCancelled }, listed: { n, folder in
                    self.look { $0[keyPath: side].files = max(n, $0[keyPath: side].files); $0[keyPath: side].folder = folder }
                })
            }
            look { $0[keyPath: side].done = true }
            box.withLock { trees[i] = r }
        }
        let ta = try trees[0]!.get(), tb = try trees[1]!.get()
        if isCancelled { throw CopyError.cancelled }
        // An empty side is a disk that lost its files or is not the right one, not a wish to remove everything.
        for (t, side) in [(ta, SyncSide.a), (tb, .b)] where t.files.isEmpty {
            if options.mirror == side { throw SyncError("\(url(side).path) is empty: a mirror of it would remove everything on the other side. Nothing was done.") }
            if let n = baseline?.count, n > 0 { throw SyncError("\(url(side).path) is empty, and held \(n) files at the last sync. Nothing was done.") }
        }
        let full = fullRead || options.checkSame
        let read: @Sendable (SyncSide, SyncFile, Bool) -> String? = { [self] side, f, full in
            isCancelled ? nil : try? SyncDigest.of(url(side).appendingPathComponent(f.disk), size: f.size, full: full)
        }
        let plan = SyncPlan.make(a: ta, b: tb, options: options, baseline: baseline, whole: { read($0, $1, true) }, digest: { read($0, $1, full) }, reading: { n, all in self.look { $0.read = n; $0.toRead = all } })
        if isCancelled { throw CopyError.cancelled }
        return plan
    }

    public struct Failure: Sendable { public let side: SyncSide; public let path: String; public let detail: String
        public init(side: SyncSide, path: String, detail: String) { self.side = side; self.path = path; self.detail = detail }
    }
    public struct Outcome: Sendable {
        public var moved = 0
        public var replaced = 0
        public var removed = 0
        public var folders = 0
        /// Archived files whose time was up, deleted for good.
        public var purged = 0
        public var copied = 0
        public var bytes: UInt64 = 0
        public var failures: [Failure] = []
        public var stopped = false
        /// What was really done, to learn from.
        var moves: [SyncPlan.Move] = [], pairs: [(a: String, b: String)] = [], gone: [(side: SyncSide, path: String)] = []
    }

    /// How the work is done, whatever the plan.
    public struct Manner: Codable, Sendable, Equatable {
        public var parallel = 4
        /// Tags, comments and permissions go with the files.
        public var metadata = true
        /// Lets other programs use the disks first.
        public var gentle = false
        /// Versions of one file kept in the archive, and for how many days. 0: no limit.
        public var versions = 5
        public var days = 90
        public init() {}
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self), z = Manner()
            parallel = try c.decodeIfPresent(Int.self, forKey: .parallel) ?? z.parallel
            metadata = try c.decodeIfPresent(Bool.self, forKey: .metadata) ?? z.metadata
            gentle = try c.decodeIfPresent(Bool.self, forKey: .gentle) ?? z.gentle
            versions = try c.decodeIfPresent(Int.self, forKey: .versions) ?? z.versions
            days = try c.decodeIfPresent(Int.self, forKey: .days) ?? z.days
        }
    }

    private func ready(_ side: SyncSide) throws {
        var st = stat()
        guard stat(url(side).path, &st) == 0, st.st_dev == devices[side] else { throw SyncError("\(url(side).path) is no longer mounted") }
    }

    private func found(_ side: SyncSide, _ path: String) -> SyncFile? {
        var st = stat()
        guard lstat(url(side).appendingPathComponent(path).path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return SyncFile(path: path, size: UInt64(st.st_size),
                        modified: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9))
    }
    func look(_ side: SyncSide, _ path: String) throws -> SyncFile {
        guard let f = found(side, path) else { throw SyncError("\(path) is not there") }
        return f
    }
    /// Only what the comparison saw may be put aside.
    private func check(_ side: SyncSide, _ f: SyncFile) throws {
        guard let now = found(side, f.disk) else { throw SyncError("it is no longer there") }
        let sameDate = f.modified.map { abs($0.timeIntervalSince(now.modified!)) < 0.01 } ?? true
        guard now.size == f.size, sameDate else { throw SyncError("it changed since the comparison") }
    }

    /// Takes away the folders above `path` that are empty; one with only Finder's own `.DS_Store` counts as empty.
    private func prune(_ side: SyncSide, from folder: String) {
        var up = folder
        while !up.isEmpty {
            let p = url(side).appendingPathComponent(up).path
            if (try? FileManager.default.contentsOfDirectory(atPath: p)) == [".DS_Store"] { unlink(p + "/.DS_Store") }
            guard rmdir(p) == 0 else { return }
            up = SyncPath.parent(up)
        }
    }

    public func apply(_ plan: SyncPlan, parallel: Int = 4, retryPause: Double = 2,
                      progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> Outcome {
        var m = Manner(); m.parallel = parallel
        return try apply(plan, m, retryPause: retryPause, progress: progress)
    }

    /// Moves, then copies and replaces several files at a time, then removes. What is replaced or removed
    /// goes to the archive of its side. A file that fails is reported and the others go on.
    public func apply(_ plan: SyncPlan, _ manner: Manner, retryPause: Double = 2,
                      progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> Outcome {
        for side in [SyncSide.a, .b] {
            let need = plan.bytes(from: side.other)
            if need > 0, let free = VolumeSpace.query(url(side))?.free, free < need {
                throw SyncError("\(url(side).path) needs \(ByteCount.format(need)) and has \(ByteCount.format(free)) free. Nothing was done.")
            }
        }
        var out = Outcome()
        let fm = FileManager.default, stamp = SyncArchive.stamp()
        let archives = [SyncSide.a: SyncArchive(side: .a, root: a), .b: SyncArchive(side: .b, root: b)]
        for m in plan.moves {
            if isCancelled { out.stopped = true; return out }
            let root = url(m.side), from = root.appendingPathComponent(m.file.disk), to = root.appendingPathComponent(m.to)
            do {
                try ready(m.side)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try VerifiedFileCopy.renameExclusive(from, to)
                out.moved += 1; out.moves.append(m)
                prune(m.side, from: SyncPath.parent(m.file.disk))
            } catch { out.failures.append(Failure(side: m.side, path: m.file.path, detail: "not moved: \(error)")) }
        }
        struct Job { var from: SyncSide, file: SyncFile, to: String, old: SyncFile? }
        let jobs = plan.replaces.map { Job(from: $0.from, file: $0.file, to: $0.target.disk, old: $0.target) }
            + plan.copies.map { Job(from: $0.from, file: $0.file, to: $0.to, old: nil) }
        let next = Counter(), box = NSLock()
        var bytes: Int64 = 0, files = 0, failures: [Failure] = [], copied: UInt64 = 0, replaced = 0, pairs: [(a: String, b: String)] = []
        DispatchQueue.concurrentPerform(iterations: min(max(1, manner.parallel), max(1, jobs.count))) { _ in
            let usual = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
            if manner.gentle { setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_UTILITY) }
            defer { if manner.gentle { setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, usual) } }
            while !isCancelled, let k = next.take(below: jobs.count) {
                let c = jobs[k], side = c.from.other
                // The old one goes to the archive once the new one is there, whole and read back.
                var aside: URL?
                let place: (URL, URL) throws -> Void = { partial, final in
                    if aside == nil, let old = c.old { try self.check(side, old); aside = try archives[side]!.put(old.disk, .replaced, stamp: stamp) }
                    do { try VerifiedFileCopy.renameExclusive(partial, final) }
                    catch {
                        if let back = aside, (try? VerifiedFileCopy.renameExclusive(back, final)) != nil { aside = nil }
                        throw error
                    }
                }
                do {
                    try VerifiedFileCopy.copy(from: url(c.from).appendingPathComponent(c.file.disk), to: url(side).appendingPathComponent(c.to),
                                              size: c.file.size, modified: c.file.modified, pause: retryPause,
                                              metadata: manner.metadata, place: c.old == nil ? nil : place,
                                              ready: { try ready(side); if aside == nil, let old = c.old { try self.check(side, old) } },
                                              progress: { n in box.withLock { bytes += Int64(n); progress(bytes, files) } },
                                              cancelled: { self.isCancelled })
                    box.withLock {
                        files += 1; copied += c.file.size
                        if c.old != nil { replaced += 1 }
                        pairs.append(c.from == .a ? (c.file.disk, c.to) : (c.to, c.file.disk))
                        progress(bytes, files)
                    }
                } catch {
                    if isCancelled { return }
                    box.withLock { failures.append(Failure(side: c.from, path: c.file.path, detail: "not copied: \(error)")) }
                }
            }
        }
        out.copied = files - replaced; out.replaced = replaced; out.bytes = copied; out.pairs = pairs
        out.failures += failures.sorted { $0.path < $1.path }
        for r in plan.removes where !isCancelled {
            do {
                try ready(r.side); try check(r.side, r.file)
                _ = try archives[r.side]!.put(r.file.disk, .removed, stamp: stamp)
                out.removed += 1; out.gone.append((r.side, r.file.path))
                prune(r.side, from: SyncPath.parent(r.file.disk))
            } catch { out.failures.append(Failure(side: r.side, path: r.file.path, detail: "not removed: \(error)")) }
        }
        for f in plan.newFolders where !isCancelled {
            do { try ready(f.side); try fm.createDirectory(at: url(f.side).appendingPathComponent(f.path), withIntermediateDirectories: true); out.folders += 1 }
            catch { out.failures.append(Failure(side: f.side, path: f.path, detail: "folder not made: \(error)")) }
        }
        for f in plan.oldFolders where !isCancelled { prune(f.side, from: f.path) }
        if !isCancelled { for x in archives.values { out.purged += x.purge(versions: manner.versions, days: manner.days) } }
        out.stopped = isCancelled
        return out
    }

    /// What a comparison established: these are the same. Not what still has to be moved for that.
    public func learn(_ plan: SyncPlan, into base: inout SyncBaseline) {
        base.volumes = volumes
        let moving = Set(plan.moves.map { $0.side.rawValue + SyncPath.key($0.to) })
        for p in plan.matched where !moving.contains("a" + SyncPath.key(p.a.path)) && !moving.contains("b" + SyncPath.key(p.b.path)) {
            let known = base.entry(.a, p.a.path)
            if let known, SyncPath.key(known.b.path) == SyncPath.key(p.b.path), known.a.isStill(p.a), known.b.isStill(p.b) { continue }
            base.learn(.init(p.a), .init(p.b))
        }
    }
    /// What was done, as the volumes say it is now.
    public func learn(_ plan: SyncPlan, _ o: Outcome, into base: inout SyncBaseline) {
        for m in o.moves { base.moved(m.side, from: m.file.path, to: m.to) }
        for g in o.gone { base.forget(g.side, g.path) }
        var pairs = o.pairs
        let moved = Set(o.moves.map { $0.side.rawValue + SyncPath.key($0.to) })
        pairs += plan.matched.filter { moved.contains("a" + SyncPath.key($0.a.path)) || moved.contains("b" + SyncPath.key($0.b.path)) }.map { ($0.a.disk, $0.b.disk) }
        for p in pairs {
            guard let x = found(.a, p.a), let y = found(.b, p.b), x.size == y.size else { continue }
            base.learn(.init(x), .init(y))
        }
    }

    // MARK: Archive

    public func archive(_ side: SyncSide) -> SyncArchive { SyncArchive(side: side, root: url(side)) }

    public enum Restore: Sendable, Equatable { case whereItWas, otherSide, folder(URL) }
    /// Takes a file out of the archive. What is at its place now goes to the archive first.
    /// Where it was: it is moved. Elsewhere: it is copied, and stays in the archive.
    public func restore(_ e: SyncArchive.Entry, to where_: Restore) throws -> URL {
        let store = archive(e.side), source = store.url(e), fm = FileManager.default
        guard SyncDocument.isInside(e.id), fm.fileExists(atPath: source.path) else { throw SyncError("\(e.path) is no longer in the archive") }
        func aside(_ side: SyncSide) throws -> URL? { found(side, e.path) == nil ? nil : try archive(side).put(e.path, .replaced, stamp: SyncArchive.stamp()) }
        func placing(_ from: URL, _ final: URL, _ side: SyncSide) throws {
            let old = try aside(side)
            do { try VerifiedFileCopy.renameExclusive(from, final) }
            catch { if let old { try? VerifiedFileCopy.renameExclusive(old, final) }; throw error }
        }
        switch where_ {
        case .whereItWas:
            try ready(e.side)
            let to = url(e.side).appendingPathComponent(e.path)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try placing(source, to, e.side)
            store.prune(e.id)
            return to
        case .otherSide:
            let side = e.side.other, to = url(side).appendingPathComponent(e.path)
            try VerifiedFileCopy.copy(from: source, to: to, size: e.size, modified: e.modified, metadata: true,
                                      place: { try placing($0, $1, side) }, ready: { try ready(side) })
            return to
        case .folder(let u):
            let to = u.appendingPathComponent(SyncPath.name(e.path))
            try VerifiedFileCopy.copy(from: source, to: to, size: e.size, modified: e.modified, metadata: true)
            return to
        }
    }

    // MARK: Check

    public struct Check: Codable, Sendable, Equatable {
        public var files = 0, bytes: UInt64 = 0
        /// Paths on A whose contents are not the same on B.
        public var different: [String] = []
        public var unreadable: [String] = []
        /// Files the last comparison did not find on both sides.
        public var notOnBoth = 0
        public var stopped = false
        public var isClean: Bool { different.isEmpty && unreadable.isEmpty && !stopped }
    }
    /// Reads every pair whole on both sides. Changes nothing.
    public func check(_ plan: SyncPlan, parallel: Int = 2, progress: @escaping @Sendable (_ bytes: UInt64, _ files: Int) -> Void = { _, _ in }) -> Check {
        let next = Counter(), box = NSLock(), list = plan.matched
        var out = Check()
        out.notOnBoth = plan.copies.count + plan.replaces.count + plan.removes.count + plan.toDecide
        func hash(_ u: URL) -> String? { try? FileHasher.hash(url: u, algorithms: [.xxh128], shouldContinue: { !self.isCancelled })[.xxh128] }
        DispatchQueue.concurrentPerform(iterations: min(max(1, parallel), max(1, list.count))) { _ in
            while !isCancelled, let k = next.take(below: list.count) {
                let p = list[k]
                // One side per volume, so both can be read at once.
                var x: String?, y: String?
                DispatchQueue.concurrentPerform(iterations: 2) { i in
                    let h = i == 0 ? hash(a.appendingPathComponent(p.a.disk)) : hash(b.appendingPathComponent(p.b.disk))
                    box.withLock { if i == 0 { x = h } else { y = h } }
                }
                if isCancelled { return }
                box.withLock {
                    out.files += 1; out.bytes += p.a.size
                    if x == nil || y == nil { out.unreadable.append(p.a.path) } else if x != y { out.different.append(p.a.path) }
                    progress(out.bytes, out.files)
                }
            }
        }
        out.different.sort(); out.unreadable.sort(); out.stopped = isCancelled
        return out
    }
}
