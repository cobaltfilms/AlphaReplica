import Foundation
import SQLite3
import ReplicaHash

/// The job journal: what each job is, and which files are already copied with
/// which source hashes. It is what lets a job resume after a cable pull, a
/// crash or a quit without re-reading what is already safe.
public final class Journal {
    /// `failed`: the job ran to its end but a destination is not sealed (files failed there). Run again
    /// under the same id, it copies what failed and reads back only what no earlier run verified.
    public enum JobState: String { case running, interrupted, finished, failed }

    /// A copy read back and found right by a run of a job: its size and date then, and the hash it
    /// matched. A later run of the same job does not read it again while all three still hold.
    public struct Verified: Equatable {
        public var size: UInt64
        public var mtime: Double
        public var hash: String
        public init(size: UInt64, mtime: Double, hash: String) { self.size = size; self.mtime = mtime; self.hash = hash }
    }

    public struct FileRecord {
        public var path: String
        public var size: UInt64
        public var mtime: Double
        public var hashes: [HashAlgorithm: String]
        public init(path: String, size: UInt64, mtime: Double, hashes: [HashAlgorithm: String]) {
            self.path = path; self.size = size; self.mtime = mtime; self.hashes = hashes
        }
    }

    private var db: OpaquePointer?
    private let lock = NSLock()
    public let url: URL

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AlphaReplica/journal.sqlite")
    }

    public init(url: URL = Journal.defaultURL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw CopyError.journal("cannot open \(url.path)")
        }
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
        try exec("""
        CREATE TABLE IF NOT EXISTS jobs(id TEXT PRIMARY KEY, spec BLOB NOT NULL, state TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS files(job TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL NOT NULL,
                                         hashes TEXT NOT NULL, PRIMARY KEY(job, path));
        CREATE TABLE IF NOT EXISTS written(job TEXT NOT NULL, path TEXT NOT NULL, dest INTEGER NOT NULL, PRIMARY KEY(job, path, dest));
        CREATE TABLE IF NOT EXISTS write_tracking(job TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS verified(job TEXT NOT NULL, path TEXT NOT NULL, dest INTEGER NOT NULL, size INTEGER NOT NULL,
                                            mtime REAL NOT NULL, hash TEXT NOT NULL, PRIMARY KEY(job, path, dest));
        CREATE TABLE IF NOT EXISTS stages(id TEXT PRIMARY KEY, kind TEXT NOT NULL, spec BLOB NOT NULL, state TEXT NOT NULL,
                                          created REAL NOT NULL, updated REAL NOT NULL);
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: jobs

    public func saveJob(_ spec: CopyJobSpec, state: JobState) throws {
        let data = try JSONEncoder().encode(spec)
        let now = Date().timeIntervalSince1970
        try run("INSERT INTO jobs(id, spec, state, created, updated) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET spec=excluded.spec, state=excluded.state, updated=excluded.updated",
                [.text(spec.id.uuidString), .blob(data), .text(state.rawValue), .real(now), .real(now)])
    }

    public func setState(_ id: UUID, _ state: JobState) throws {
        try run("UPDATE jobs SET state=?, updated=? WHERE id=?", [.text(state.rawValue), .real(Date().timeIntervalSince1970), .text(id.uuidString)])
    }

    public func job(_ id: UUID) throws -> (spec: CopyJobSpec, state: JobState)? {
        var out: (CopyJobSpec, JobState)?
        try query("SELECT spec, state FROM jobs WHERE id=?", [.text(id.uuidString)]) { st in
            let n = Int(sqlite3_column_bytes(st, 0))
            let data = n > 0 ? Data(bytes: sqlite3_column_blob(st, 0), count: n) : Data()
            if let spec = try? JSONDecoder().decode(CopyJobSpec.self, from: data),
               let state = JobState(rawValue: String(cString: sqlite3_column_text(st, 1))) {
                out = (spec, state)
            }
        }
        return out
    }

    public func jobs(state: JobState? = nil) throws -> [(spec: CopyJobSpec, state: JobState, updated: Date)] {
        var out: [(CopyJobSpec, JobState, Date)] = []
        let sql = state == nil ? "SELECT spec, state, updated FROM jobs ORDER BY updated DESC"
                               : "SELECT spec, state, updated FROM jobs WHERE state=? ORDER BY updated DESC"
        try query(sql, state.map { [.text($0.rawValue)] } ?? []) { st in
            let n = Int(sqlite3_column_bytes(st, 0))
            let data = n > 0 ? Data(bytes: sqlite3_column_blob(st, 0), count: n) : Data()
            if let spec = try? JSONDecoder().decode(CopyJobSpec.self, from: data),
               let s = JobState(rawValue: String(cString: sqlite3_column_text(st, 1))) {
                out.append((spec, s, Date(timeIntervalSince1970: sqlite3_column_double(st, 2))))
            }
        }
        return out
    }

    // MARK: stages

    /// A stage that runs after (or beside) a copy job, such as an upload to a cloud: its own id, a
    /// `kind` ("cloud"), and its spec as the module that runs it encodes it. Its files use the same
    /// `files` and `written` tables as jobs, under the stage's id (destination index 0).
    public func saveStage(id: UUID, kind: String, spec: Data, state: JobState) throws {
        let now = Date().timeIntervalSince1970
        try run("INSERT INTO stages(id, kind, spec, state, created, updated) VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET spec=excluded.spec, state=excluded.state, updated=excluded.updated",
                [.text(id.uuidString), .text(kind), .blob(spec), .text(state.rawValue), .real(now), .real(now)])
    }

    public func setStageState(_ id: UUID, _ state: JobState) throws {
        try run("UPDATE stages SET state=?, updated=? WHERE id=?", [.text(state.rawValue), .real(Date().timeIntervalSince1970), .text(id.uuidString)])
    }

    public func stages(kind: String, state: JobState? = nil) throws -> [(id: UUID, spec: Data, state: JobState, updated: Date)] {
        var out: [(UUID, Data, JobState, Date)] = []
        let sql = state == nil ? "SELECT id, spec, state, updated FROM stages WHERE kind=? ORDER BY updated DESC"
                               : "SELECT id, spec, state, updated FROM stages WHERE kind=? AND state=? ORDER BY updated DESC"
        try query(sql, [.text(kind)] + (state.map { [.text($0.rawValue)] } ?? [])) { st in
            let n = Int(sqlite3_column_bytes(st, 1))
            let data = n > 0 ? Data(bytes: sqlite3_column_blob(st, 1), count: n) : Data()
            if let id = UUID(uuidString: String(cString: sqlite3_column_text(st, 0))),
               let s = JobState(rawValue: String(cString: sqlite3_column_text(st, 2))) {
                out.append((id, data, s, Date(timeIntervalSince1970: sqlite3_column_double(st, 3))))
            }
        }
        return out
    }

    // MARK: files

    public func recordCopied(job: UUID, _ r: FileRecord) throws {
        let hashes = r.hashes.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: ";")
        try run("INSERT OR REPLACE INTO files(job, path, size, mtime, hashes) VALUES(?,?,?,?,?)",
                [.text(job.uuidString), .text(r.path), .int(Int64(r.size)), .real(r.mtime), .text(hashes)])
    }

    public func copiedFiles(job: UUID) throws -> [String: FileRecord] {
        var out: [String: FileRecord] = [:]
        try query("SELECT path, size, mtime, hashes FROM files WHERE job=?", [.text(job.uuidString)]) { st in
            let path = String(cString: sqlite3_column_text(st, 0))
            var hashes: [HashAlgorithm: String] = [:]
            for pair in String(cString: sqlite3_column_text(st, 3)).split(separator: ";") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2, let a = HashAlgorithm(rawValue: String(kv[0])) { hashes[a] = String(kv[1]) }
            }
            out[path] = FileRecord(path: path, size: UInt64(sqlite3_column_int64(st, 1)), mtime: sqlite3_column_double(st, 2), hashes: hashes)
        }
        return out
    }

    /// The destinations (by index) this job itself wrote `path` to. Only those copies may be
    /// rewritten by a later run of the same job; anything else on a destination is left alone.
    public func recordWritten(job: UUID, path: String, destinations: [Int]) throws {
        for d in destinations {
            try run("INSERT OR IGNORE INTO written(job, path, dest) VALUES(?,?,?)", [.text(job.uuidString), .text(path), .int(Int64(d))])
        }
    }

    /// Whether this job's runs recorded where they wrote (`written`). A job started by an earlier
    /// version only recorded what it copied.
    public func tracksWrites(job: UUID) throws -> Bool {
        var found = false
        try query("SELECT 1 FROM write_tracking WHERE job=?", [.text(job.uuidString)]) { _ in found = true }
        return found
    }

    public func markTracksWrites(job: UUID) throws {
        try run("INSERT OR IGNORE INTO write_tracking(job) VALUES(?)", [.text(job.uuidString)])
    }

    /// destination index → paths this job wrote there (in any earlier run).
    public func writtenFiles(job: UUID) throws -> [Int: Set<String>] {
        var out: [Int: Set<String>] = [:]
        try query("SELECT path, dest FROM written WHERE job=?", [.text(job.uuidString)]) { st in
            out[Int(sqlite3_column_int64(st, 1)), default: []].insert(String(cString: sqlite3_column_text(st, 0)))
        }
        return out
    }

    public func forgetFile(job: UUID, path: String) throws {
        try run("DELETE FROM files WHERE job=? AND path=?", [.text(job.uuidString), .text(path)])
    }

    // MARK: read back

    /// `path` on destination `destination` was read back from the medium and matched `v.hash`.
    public func recordVerified(job: UUID, path: String, destination: Int, _ v: Verified) throws {
        try run("INSERT OR REPLACE INTO verified(job, path, dest, size, mtime, hash) VALUES(?,?,?,?,?,?)",
                [.text(job.uuidString), .text(path), .int(Int64(destination)), .int(Int64(v.size)), .real(v.mtime), .text(v.hash)])
    }

    /// destination index → path → what an earlier run of this job read back there.
    public func verifiedFiles(job: UUID) throws -> [Int: [String: Verified]] {
        var out: [Int: [String: Verified]] = [:]
        try query("SELECT path, dest, size, mtime, hash FROM verified WHERE job=?", [.text(job.uuidString)]) { st in
            out[Int(sqlite3_column_int64(st, 1)), default: [:]][String(cString: sqlite3_column_text(st, 0))] =
                Verified(size: UInt64(sqlite3_column_int64(st, 2)), mtime: sqlite3_column_double(st, 3), hash: String(cString: sqlite3_column_text(st, 4)))
        }
        return out
    }

    /// The copy of `path` on these destinations is about to be written again: what was read back there
    /// no longer counts (a copy written again has the size and date of the one before).
    public func forgetVerified(job: UUID, path: String, destinations: [Int]) throws {
        for d in destinations {
            try run("DELETE FROM verified WHERE job=? AND path=? AND dest=?", [.text(job.uuidString), .text(path), .int(Int64(d))])
        }
    }

    /// A destination was sealed: its MHL carries the proof from now on.
    public func forgetVerified(job: UUID, destination: Int) throws {
        try run("DELETE FROM verified WHERE job=? AND dest=?", [.text(job.uuidString), .int(Int64(destination))])
    }

    /// The job a new copy from `source` to exactly `destinations` can go on from: the last job between
    /// them, when it did not end sealed (stopped, failed, or cut short by a crash or a power cut: still
    /// `running` in the journal) and `source` still holds what it copied (`sourceIsAsRecorded`). Run
    /// again under its id, a copy goes on from it instead of starting over. nil when the last job
    /// between them finished: a copy done again since is not gone back on.
    public func unfinishedJob(source: URL, destinations: [URL], sample: Int = 64) throws -> (spec: CopyJobSpec, state: JobState, updated: Date)? {
        let want = destinations.map(\.standardizedFileURL.path)
        let last = try jobs().first { j in
            j.spec.mergedSources.isEmpty && j.spec.include == nil
                && j.spec.source.standardizedFileURL.path == source.standardizedFileURL.path
                && j.spec.destinations.map(\.standardizedFileURL.path) == want
        }
        guard let last, last.state != .finished, try sourceIsAsRecorded(job: last.spec.id, source: source, sample: sample) else { return nil }
        return last
    }

    /// Whether `source` still holds the files `job` recorded as copied, each with the size and date it
    /// had then: up to `sample` of them, spread over the whole list. Another card mounted under the same
    /// name, or a source changed since, is not the copy that job began. False when it recorded nothing
    /// (nothing to go on from).
    public func sourceIsAsRecorded(job: UUID, source: URL, sample: Int = 64) throws -> Bool {
        var count = 0
        try query("SELECT count(*) FROM files WHERE job=?", [.text(job.uuidString)]) { count = Int(sqlite3_column_int64($0, 0)) }
        guard count > 0 else { return false }
        let step = max(1, count / max(sample, 1))
        var same = true
        try query("""
            SELECT path, size, mtime FROM (SELECT path, size, mtime, row_number() OVER (ORDER BY path) AS n FROM files WHERE job=?)
            WHERE (n - 1) % ? = 0
            """, [.text(job.uuidString), .int(Int64(step))]) { st in
            guard same else { return }
            let url = source.appendingPathComponent(String(cString: sqlite3_column_text(st, 0)))
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard v?.isRegularFile == true, let size = v?.fileSize, Int64(size) == sqlite3_column_int64(st, 1),
                  abs((v?.contentModificationDate?.timeIntervalSince1970 ?? 0) - sqlite3_column_double(st, 2)) < 0.001 else { same = false; return }
        }
        return same
    }

    // MARK: SQLite plumbing

    private enum Value { case text(String), blob(Data), int(Int64), real(Double) }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw CopyError.journal(m)
        }
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else {
            throw CopyError.journal(String(cString: sqlite3_errmsg(db)))
        }
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let t): sqlite3_bind_text(s, idx, t, -1, Self.transient)
            case .blob(let d): _ = d.withUnsafeBytes { sqlite3_bind_blob(s, idx, $0.baseAddress, Int32(d.count), Self.transient) }
            case .int(let n): sqlite3_bind_int64(s, idx, n)
            case .real(let r): sqlite3_bind_double(s, idx, r)
            }
        }
        return s
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_DONE else { throw CopyError.journal(String(cString: sqlite3_errmsg(db))) }
    }

    private func query(_ sql: String, _ values: [Value], row: (OpaquePointer) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { row(st) } else if rc == SQLITE_DONE { break }
            else { throw CopyError.journal(String(cString: sqlite3_errmsg(db))) }
        }
    }
}
