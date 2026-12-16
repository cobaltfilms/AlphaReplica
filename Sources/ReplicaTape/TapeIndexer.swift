import Foundation
import ReplicaHash

/// What a mounted tape holds: its file list read from the LTFS index (names, sizes, dates; no file
/// is read), and, when asked, every file read for its xxh64 and xxh128.
///
/// One implementation for the two uses: a write session reads the list of a non-blank tape the
/// catalogue does not know before appending to it, and an `index` job (`docs/bridge.md` § 7b) lists
/// a tape, hashes it if asked, and records it in the catalogue.
public final class TapeIndexer {
    public enum Phase: String, Sendable { case indexing, hashing }

    public struct Progress: Sendable {
        public var phase: Phase
        /// Files listed (indexing) or hashed (hashing).
        public var filesDone: Int
        public var filesTotal: Int
        /// Bytes hashed so far and to hash (hashing only).
        public var bytesDone: UInt64
        public var bytesTotal: UInt64
        public var currentFile: String?
    }

    public struct Result: Sendable {
        public var tape: String
        public var files: Int
        public var bytes: UInt64
        /// Files read and hashed by this run.
        public var hashed: Int
        /// Files that could not be read while hashing (path, why): listed, without new hashes.
        public var unreadable: [(path: String, why: String)] = []
        public var rows: [TapeCatalog.FileRow]
        /// Without hashing: files that got a hash from the lists on the tape (ASC MHL, legacy MHL).
        public var fromLists = 0
        /// Rows that carry a hash, whatever gave it.
        public var withHash: Int { rows.filter { $0.xxh64 != nil || $0.xxh128 != nil }.count }
    }

    public let root: URL
    public let tape: String
    /// Throws when `root` is no longer the tape's mount (`TapeDriver.verifyMount`): checked before
    /// and after listing and hashing. Nothing is recorded from a mount that went away.
    let verify: (() throws -> Void)?
    private let lock = NSLock()
    private var stopped = false

    public init(root: URL, tape: String, verify: (() throws -> Void)? = nil) { self.root = root; self.tape = tape; self.verify = verify }

    /// The tape's own index, the one file AlphaReplica keeps on it and never lists.
    public static func ownIndexPath(_ tape: String) -> String { "AlphaReplica/\(TapeName.safeFileName(tape)).jsonl" }

    /// A file a write had not finished (`<name>.replica-partial`, renamed to `<name>` once whole): never listed.
    public static func isPartial(_ path: String) -> Bool { path.hasSuffix(".replica-partial") }

    public func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// The tape's files as catalogue rows, sorted by path: every file, hidden ones and those under
    /// `AlphaReplica/` included, except the tape's own index (`ownIndexPath`) and the
    /// `.replica-partial` a stopped write left (`isPartial`: not a file of the tape; the next write
    /// of its item replaces it, and a catalogue listing it would name a file that is gone). Links are neither
    /// followed nor listed. Hashes come from the tape's own index when it lists the file with the
    /// same size. Throws when any folder or file cannot be read, or the mount goes away: a list is
    /// whole or it is not given.
    public func list(progress: (Progress) -> Void = { _ in }) throws -> [TapeCatalog.FileRow] {
        try verify?()
        let base = root.standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base, isDirectory: &isDir), isDir.boolValue else {
            throw TapeError("\(tape): \(root.path) is not there (the tape is not mounted).")
        }
        let known = Self.ownIndex(root: root, tape: tape)
        let skip = Self.ownIndexPath(tape)
        var rows: [TapeCatalog.FileRow] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        final class Failure { var error: Error? }
        let failure = Failure()
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: base, isDirectory: true), includingPropertiesForKeys: keys,
                                                     options: [], errorHandler: { u, err in
                                                         failure.error = TapeError("\(u.path): \(err.localizedDescription)"); return false
                                                     }) else {
            throw TapeError("\(tape): \(root.path) cannot be read.")
        }
        var last = Date.distantPast
        while let u = e.nextObject() as? URL {
            if isCancelled { throw CancellationError() }
            let path = u.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { throw TapeError("\(tape): \(path) is outside \(base).") }
            let rel = String(path.dropFirst(base.count + 1))
            let v: URLResourceValues
            do { v = try u.resourceValues(forKeys: Set(keys)) } catch { throw TapeError("\(tape): \(rel): \(error.localizedDescription)") }
            guard v.isRegularFile == true, v.isSymbolicLink != true, rel != skip, !Self.isPartial(rel) else { continue }
            let size = UInt64(max(0, v.fileSize ?? 0))
            let k = known[TapeCatalog.key(rel)].flatMap { $0.size == size ? $0 : nil }
            rows.append(TapeCatalog.FileRow(tape: tape, path: rel, size: size, modified: v.contentModificationDate.map(Self.toSecond),
                                            xxh64: k?.xxh64, xxh128: k?.xxh128))
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(phase: .indexing, filesDone: rows.count, filesTotal: 0, bytesDone: 0, bytesTotal: 0, currentFile: rel))
            }
        }
        if let err = failure.error { throw err }
        try verify?()
        progress(Progress(phase: .indexing, filesDone: rows.count, filesTotal: rows.count, bytesDone: 0, bytesTotal: 0, currentFile: nil))
        return rows.sorted { $0.path < $1.path }
    }

    /// Reads every file of `rows` and sets its xxh64 and xxh128, in the order the files lie on the
    /// tape when LTFS says (`ltfs.startblock`, read once per file), else by path. A file that cannot
    /// be read is passed over (no new hash) and reported in `unreadable`; the others are read. On a
    /// cancel, the rows hashed so far keep their hashes and the error is thrown.
    @discardableResult
    public func hash(_ rows: inout [TapeCatalog.FileRow], unreadable: inout [(path: String, why: String)],
                     progress: (Progress) -> Void = { _ in }) throws -> Int {
        let blocks = rows.map { startBlock($0.path) }
        let order = rows.indices.sorted { a, b in
            if let sa = blocks[a], let sb = blocks[b], sa != sb { return sa < sb }
            return rows[a].path < rows[b].path
        }
        let total = rows.reduce(UInt64(0)) { $0 + $1.size }, count = rows.count
        final class Counter { var done: UInt64 = 0, files = 0, last = Date.distantPast }
        let c = Counter()
        try withoutActuallyEscaping(progress) { progress in
            for i in order {
                if isCancelled { throw CancellationError() }
                let rel = rows[i].path
                let before = c.done
                do {
                    let h = try FileHasher.hash(url: root.appendingPathComponent(rel), algorithms: [.xxh64, .xxh128],
                                                progress: { n in
                                                    c.done += UInt64(n)
                                                    if Date().timeIntervalSince(c.last) >= 0.5 {
                                                        c.last = Date()
                                                        progress(Progress(phase: .hashing, filesDone: c.files, filesTotal: count, bytesDone: c.done, bytesTotal: total, currentFile: rel))
                                                    }
                                                },
                                                shouldContinue: { [weak self] in !(self?.isCancelled ?? true) })
                    rows[i].xxh64 = h[.xxh64]
                    rows[i].xxh128 = h[.xxh128]
                    c.files += 1
                } catch {
                    if isCancelled { throw CancellationError() }
                    // The mount went away: not one more file is worth trying.
                    try verify?()
                    unreadable.append((rel, error.localizedDescription))
                    c.done = before + rows[i].size
                }
            }
        }
        progress(Progress(phase: .hashing, filesDone: c.files, filesTotal: count, bytesDone: c.done, bytesTotal: total, currentFile: nil))
        return c.files
    }

    /// An index job's work once the tape is mounted read-only: list it, hash it when asked, and record
    /// it in `catalog` as indexed by AlphaReplica (`TapeCatalog.recordIndex`). Nothing is recorded
    /// unless the list was read whole and the mount was still there after it (and after the
    /// hashing). A cancel during the hashing still records the list, with the hashes read so far;
    /// a file that cannot be read is listed without new hashes and named in `unreadable`.
    public func run(hash: Bool, catalog: TapeCatalog?, generation: Int? = nil,
                    progress: (Progress) -> Void = { _ in }) throws -> Result {
        var rows = try list(progress: progress)
        var hashed = 0
        var unreadable: [(path: String, why: String)] = []
        var stop: Error?
        var fromLists = 0
        if !hash {
            // What the tape's own hash lists say (cheap: small files), so a restore can verify.
            do {
                let n = rows.count
                let h = try TapeHashHarvest.fill(&rows, root: root, startBlock: { [self] in startBlock($0) }, isCancelled: { [self] in isCancelled },
                                                 progress: { t in progress(Progress(phase: .indexing, filesDone: n, filesTotal: n, bytesDone: 0, bytesTotal: 0, currentFile: t)) })
                fromLists = h.filled
                unreadable += h.unreadable
            } catch is CancellationError { stop = CancellationError() }
            try verify?()
        }
        if hash {
            // Hashes from the tape's own index are not proof of what is on it now: read every file.
            for i in rows.indices { rows[i].xxh64 = nil; rows[i].xxh128 = nil }
            do { hashed = try self.hash(&rows, unreadable: &unreadable, progress: progress) }
            catch is CancellationError { stop = CancellationError(); hashed = rows.filter { $0.xxh128 != nil }.count }
            try verify?()
        }
        let gen = generation ?? TapeName.generation(tape)
        try catalog?.recordIndex(tape, rows: rows, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0)
        if let stop { throw stop }
        return Result(tape: tape, files: rows.count, bytes: rows.reduce(0) { $0 + $1.size }, hashed: hashed, unreadable: unreadable, rows: rows,
                      fromLists: fromLists)
    }

    /// Reads the tape in `drive` whole and records it (an index job, docs/bridge.md § 7b; TAPE › Drive ›
    /// *Read its contents*; `replica tape index`): one read-only mount, the tape's name checked on it
    /// (`tape`, as the last look named it), the list, the hash lists on the tape (or, with `hash`,
    /// every file read), the catalogue. The drive is claimed for the whole of it and unmounted after;
    /// an unmount that fails is said in the error, never swallowed.
    public static func readTape(drive: String, tape: String, driver: TapeDriver, catalog: TapeCatalog, hash: Bool,
                                indexer: ((TapeIndexer) -> Void)? = nil, progress: @escaping (Progress) -> Void = { _ in }) throws -> Result {
        try TapeLook.prepareForJob(driver: driver, drive: drive, tape: tape)
        try driver.claim(drive: drive)
        defer { driver.release(drive: drive) }
        let root = try driver.mount(drive: drive, readOnly: true)
        let r: Result
        do {
            try driver.verifyMount(drive: drive, root: root, tape: tape, writable: false)
            let i = TapeIndexer(root: root, tape: tape, verify: { try driver.verifyMount(drive: drive, root: root, tape: tape, writable: false) })
            indexer?(i)
            r = try i.run(hash: hash, catalog: catalog, progress: progress)
        } catch {
            do { try driver.unmount(drive: drive) } catch let u { throw TapeError("\(error); and \(tape) could not be unmounted from drive \(drive) (\(u)): unmount it before taking the tape out.") }
            throw error
        }
        do { try driver.unmount(drive: drive) }
        catch { throw TapeError("\(tape) is read and catalogued, but could not be unmounted from drive \(drive) (\(error)): unmount it before taking the tape out.") }
        return r
    }

    /// The list alone (a session before appending).
    public static func list(root: URL, tape: String, verify: (() throws -> Void)? = nil) throws -> [TapeCatalog.FileRow] {
        try TapeIndexer(root: root, tape: tape, verify: verify).list()
    }

    func startBlock(_ rel: String) -> Int? {
        LTFSDriver.attribute(root.appendingPathComponent(rel), "ltfs.startblock").flatMap { Int($0) }
    }

    static func toSecond(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down)) }

    /// The tape's own JSONL index, by path; empty when the tape has none or it cannot be read.
    static func ownIndex(root: URL, tape: String) -> [String: TapeCatalog.FileRow] {
        let u = root.appendingPathComponent(ownIndexPath(tape))
        guard let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { return [:] }
        var out: [String: TapeCatalog.FileRow] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let path = o["path"] as? String, let size = (o["size"] as? NSNumber)?.uint64Value else { continue }
            func hex(_ k: String, _ n: Int) -> String? {
                (o[k] as? String).flatMap { $0.count == n && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
            }
            out[TapeCatalog.key(path)] = TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: hex("xxh64", 16), xxh128: hex("xxh128", 32))
        }
        return out
    }
}
