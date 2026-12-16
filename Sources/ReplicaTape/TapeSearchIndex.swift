import Foundation
import SQLite3

/// Find & restore's search for catalogues of tens of millions of files (Paul, 2026-12-16: a
/// catalogue imported from Cockpit, 19 million files, took 17 s a search, every path read from disk).
///
/// A file of its own beside the catalogue, derived from it and nothing else: it can be deleted at
/// any time and is built again. Per tape, two tables:
/// - `f<id>`: the tape's paths in path order, with size and date, under an FTS5 trigram index — a
///   name of three characters or more is found in milliseconds on a tape of a million files;
/// - `d<id>`: every folder of the tape with the size and number of files it holds.
///
/// `volumes` says which tables are a tape's and at which catalogue revision
/// (`TapeCatalog.totalsSQL`): a tape whose revision has changed since is not searched here
/// (`search` gives nil for it) until `build` has read it again. One writer (the app's indexing);
/// searches read meanwhile (WAL).
public final class TapeSearchIndex: @unchecked Sendable {
    /// The file's layout (`PRAGMA user_version`): a file of another one is deleted and built again.
    public static let formatVersion: Int32 = 1

    public static func url(beside catalogue: URL) -> URL {
        catalogue.deletingLastPathComponent().appendingPathComponent(catalogue.deletingPathExtension().lastPathComponent + "-search.sqlite")
    }

    public let url: URL
    private var db: OpaquePointer?
    private let lock = NSLock()

    public struct Stopped: Error {}

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try open()
        if try formatLocked() != Self.formatVersion {
            sqlite3_close(db); db = nil
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            try open()
            try exec("""
                PRAGMA auto_vacuum = INCREMENTAL;
                PRAGMA journal_mode = WAL;
                CREATE TABLE IF NOT EXISTS volumes(tape TEXT PRIMARY KEY, id INTEGER NOT NULL UNIQUE, revision INTEGER NOT NULL,
                    files INTEGER NOT NULL, bytes INTEGER NOT NULL);
                PRAGMA user_version = \(Self.formatVersion);
                """)
        }
    }

    deinit { sqlite3_close(db) }

    private func open() throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let why = db.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
            sqlite3_close(db); db = nil
            throw CatalogError("cannot open the search index \(url.path): \(why)")
        }
        sqlite3_busy_timeout(db, 30_000)
    }

    /// The layout of the file: 0 for a new one, -1 for one that is not a usable SQLite file.
    private func formatLocked() throws -> Int32 {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &st, nil) == SQLITE_OK else { sqlite3_finalize(st); return -1 }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW else { return -1 }
        let v = sqlite3_column_int(st, 0)
        // The volumes table must be there too (a file cut short while it was being made).
        return v == Self.formatVersion && tableExists("volumes") ? v : (v == 0 ? 0 : -1)
    }

    private func tableExists(_ name: String) -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE name = ?", -1, &st, nil) == SQLITE_OK else { sqlite3_finalize(st); return false }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, name, -1, Self.transient)
        return sqlite3_step(st) == SQLITE_ROW
    }

    // MARK: what is indexed

    /// Each tape indexed, at the revision it was read at.
    public func indexed() throws -> [String: TapeCatalog.Revision] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: TapeCatalog.Revision] = [:]
        try each("SELECT tape, revision, files, bytes FROM volumes", []) { st in
            out[Self.text(st, 0)] = .init(revision: sqlite3_column_int64(st, 1), files: Int(sqlite3_column_int64(st, 2)),
                                          bytes: UInt64(max(0, sqlite3_column_int64(st, 3))))
        }
        return out
    }

    /// What `build` has to read again (new or changed tapes, in name order) and what to `drop`
    /// (tapes gone from the catalogue), given the catalogue's revisions.
    public func work(against catalogue: [String: TapeCatalog.Revision]) throws -> (build: [String], drop: [String]) {
        let have = try indexed()
        let build = catalogue.filter { have[$0.key] != $0.value }.map(\.key).sorted()
        let drop = have.keys.filter { catalogue[$0] == nil }.sorted()
        return (build, drop)
    }

    // MARK: building

    /// Reads `tape` from `catalog` (a connection of its own: the read takes a while) and replaces
    /// what the index had of it, in one transaction: a search meanwhile sees the old tables. A tape
    /// the catalogue no longer has is dropped. `shouldStop` is asked every few thousand files; when
    /// it says yes, nothing changes and `Stopped` is thrown. `progress`: files read so far.
    public func build(_ tape: String, from catalog: TapeCatalog, shouldStop: () -> Bool = { false },
                      progress: (Int) -> Void = { _ in }) throws {
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN IMMEDIATE")
        do {
            let old = try idLocked(tape)
            let id = try int64Locked("SELECT COALESCE(MAX(id), 0) + 1 FROM volumes")
            try execLocked("""
                CREATE VIRTUAL TABLE f\(id) USING fts5(path, size UNINDEXED, mtime UNINDEXED, tokenize = 'trigram', detail = 'none');
                CREATE TABLE d\(id)(path TEXT PRIMARY KEY, bytes INTEGER NOT NULL, files INTEGER NOT NULL) WITHOUT ROWID;
                """)
            let ins = try prepare("INSERT INTO f\(id)(rowid, path, size, mtime) VALUES(?,?,?,?)")
            defer { sqlite3_finalize(ins) }
            var folders: [String: (bytes: UInt64, files: Int)] = [:]
            var n: Int64 = 0
            let rev = try catalog.readTape(tape) { path, size, mtime in
                n += 1
                if n % 5_000 == 0 {
                    if shouldStop() { throw Stopped() }
                    progress(Int(n))
                }
                sqlite3_reset(ins)
                sqlite3_bind_int64(ins, 1, n)
                sqlite3_bind_text(ins, 2, path, -1, Self.transient)
                sqlite3_bind_int64(ins, 3, Int64(clamping: size))
                if let mtime { sqlite3_bind_double(ins, 4, mtime) } else { sqlite3_bind_null(ins, 4) }
                guard sqlite3_step(ins) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
                // Each folder on the path holds the file (paths as `TapeTree` reads them).
                let parts = path.split(separator: "/", omittingEmptySubsequences: true)
                var folder = ""
                for name in parts.dropLast() {
                    folder = folder.isEmpty ? String(name) : folder + "/" + name
                    let v = folders[folder] ?? (0, 0)
                    folders[folder] = (v.bytes + size, v.files + 1)
                }
            }
            if let old {
                try execLocked("DROP TABLE f\(old); DROP TABLE d\(old);")
                try runLocked("DELETE FROM volumes WHERE tape = ?", [.text(tape)])
            }
            if let rev {
                let dir = try prepare("INSERT INTO d\(id)(path, bytes, files) VALUES(?,?,?)")
                defer { sqlite3_finalize(dir) }
                for (path, v) in folders {
                    sqlite3_reset(dir)
                    sqlite3_bind_text(dir, 1, path, -1, Self.transient)
                    sqlite3_bind_int64(dir, 2, Int64(clamping: v.bytes))
                    sqlite3_bind_int64(dir, 3, Int64(v.files))
                    guard sqlite3_step(dir) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
                }
                try runLocked("INSERT INTO volumes(tape, id, revision, files, bytes) VALUES(?,?,?,?,?)",
                              [.text(tape), .int(id), .int(rev.revision), .int(Int64(rev.files)), .int(Int64(clamping: rev.bytes))])
            } else {
                try execLocked("DROP TABLE f\(id); DROP TABLE d\(id);")
            }
            try execLocked("COMMIT")
        } catch {
            try? execLocked("ROLLBACK")
            throw error
        }
        try? execLocked("PRAGMA incremental_vacuum")
    }

    /// The tape leaves the index.
    public func drop(_ tape: String) throws {
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN IMMEDIATE")
        do {
            if let id = try idLocked(tape) {
                try execLocked("DROP TABLE f\(id); DROP TABLE d\(id);")
                try runLocked("DELETE FROM volumes WHERE tape = ?", [.text(tape)])
            }
            try execLocked("COMMIT")
        } catch {
            try? execLocked("ROLLBACK")
            throw error
        }
        try? execLocked("PRAGMA incremental_vacuum")
    }

    // MARK: searching

    public struct Found: Sendable {
        /// The tape's files whose path holds the text (case of ASCII letters not told apart, as the
        /// catalogue's own search), in path order. Without hashes: the restore reads them from the
        /// catalogue.
        public var rows: [TapeCatalog.FileRow]
        /// More files match than `limit`.
        public var cut: Bool
    }

    /// Files of `tape` whose path holds `text`; nil when the index does not have the tape at
    /// `revision` (the caller searches the catalogue instead).
    public func search(_ text: String, tape: String, revision: TapeCatalog.Revision, limit: Int) throws -> Found? {
        let q = TapeCatalog.key(text.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty else { return Found(rows: [], cut: false) }
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN")
        defer { try? execLocked("COMMIT") }
        guard let id = try idLocked(tape, at: revision) else { return nil }
        // LIKE is what the trigram index serves; it has no escape there, so "_" and "%" in the text
        // match any character (a "%" stands for one) and the paths are checked again below.
        let pattern = "%" + q.replacingOccurrences(of: "%", with: "_") + "%"
        let needle = Self.asciiFolded(q)
        var rows: [TapeCatalog.FileRow] = []
        var read = 0
        try each("SELECT path, size, mtime FROM f\(id) WHERE path LIKE ? ORDER BY rowid LIMIT ?", [.text(pattern), .int(Int64(limit) + 1)]) { st in
            read += 1
            let path = Self.text(st, 0)
            guard rows.count < limit, Self.asciiFolded(path).range(of: needle, options: .literal) != nil else { return }
            rows.append(.init(tape: tape, path: path, size: UInt64(max(0, sqlite3_column_int64(st, 1))),
                              modified: sqlite3_column_type(st, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 2)),
                              xxh64: nil, xxh128: nil))
        }
        return Found(rows: rows, cut: read > limit)
    }

    /// The size and number of files of a folder of `tape` ("": the whole tape); nil when the index
    /// does not have the tape at `revision`, (0, 0) for a folder it does not hold.
    public func totals(tape: String, path: String, revision: TapeCatalog.Revision) throws -> (bytes: UInt64, files: Int)? {
        let p = TapeCatalog.key(path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/"))
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN")
        defer { try? execLocked("COMMIT") }
        guard let id = try idLocked(tape, at: revision) else { return nil }
        if p.isEmpty { return (revision.bytes, revision.files) }
        var out: (UInt64, Int) = (0, 0)
        try each("SELECT bytes, files FROM d\(id) WHERE path = ?", [.text(p)]) { st in
            out = (UInt64(max(0, sqlite3_column_int64(st, 0))), Int(sqlite3_column_int64(st, 1)))
        }
        return out
    }

    /// ASCII letters in lower case, nothing else changed: how SQLite's LIKE compares.
    static func asciiFolded(_ s: String) -> String {
        guard s.utf8.contains(where: { (65...90).contains($0) }) else { return s }
        return String(decoding: s.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    /// Stops the search under way (the operator typed on): it fails with "interrupted". Any thread.
    public func interrupt() { sqlite3_interrupt(db) }

    // MARK: SQLite plumbing

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private enum Value { case text(String), int(Int64) }

    private static func text(_ st: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }

    private func idLocked(_ tape: String, at revision: TapeCatalog.Revision? = nil) throws -> Int64? {
        var out: (id: Int64, rev: TapeCatalog.Revision)?
        try each("SELECT id, revision, files, bytes FROM volumes WHERE tape = ?", [.text(tape)]) { st in
            out = (sqlite3_column_int64(st, 0), .init(revision: sqlite3_column_int64(st, 1), files: Int(sqlite3_column_int64(st, 2)),
                                                       bytes: UInt64(max(0, sqlite3_column_int64(st, 3)))))
        }
        guard let out else { return nil }
        if let revision, revision != out.rev { return nil }
        return out.id
    }

    private func exec(_ sql: String) throws { lock.lock(); defer { lock.unlock() }; try execLocked(sql) }

    private func execLocked(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw CatalogError(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            sqlite3_finalize(st)
            throw CatalogError(String(cString: sqlite3_errmsg(db)))
        }
        return st
    }

    private func bind(_ st: OpaquePointer, _ values: [Value]) {
        for (i, v) in values.enumerated() {
            switch v {
            case .text(let s): sqlite3_bind_text(st, Int32(i + 1), s, -1, Self.transient)
            case .int(let n): sqlite3_bind_int64(st, Int32(i + 1), n)
            }
        }
    }

    private func int64Locked(_ sql: String) throws -> Int64 {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_int64(st, 0) : 0
    }

    private func runLocked(_ sql: String, _ values: [Value]) throws {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        bind(st, values)
        guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
    }

    private func each(_ sql: String, _ values: [Value], _ row: (OpaquePointer) throws -> Void) throws {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        bind(st, values)
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { try row(st) } else if rc == SQLITE_DONE { break } else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
        }
    }
}

/// A search over tapes: through the index for each tape it has at the catalogue's revision, else
/// in the catalogue (slow on a big tape, but never wrong). Used by Find & restore and `replica`.
public enum CatalogueSearch {
    public struct Result: Sendable {
        public var rows: [TapeCatalog.FileRow] = []
        /// Tapes with more matching files than `limit`: only their first are in `rows`.
        public var cut: [String] = []
        /// Tapes searched in the catalogue, the index not having them yet.
        public var slow: [String] = []
        /// The search was stopped (`isCancelled`) before every tape was searched.
        public var cancelled = false
        public init() {}
    }

    /// `tapes`: in the order wanted; `limit`: matching files read per tape at most.
    public static func run(_ text: String, tapes: [String], revisions: [String: TapeCatalog.Revision], catalog: TapeCatalog,
                           index: TapeSearchIndex?, limit: Int, isCancelled: () -> Bool = { false }) -> Result {
        var out = Result()
        for t in tapes {
            if isCancelled() { out.cancelled = true; break }
            if let index, let rev = revisions[t], let found = try? index.search(text, tape: t, revision: rev, limit: limit) {
                out.rows += found.rows
                if found.cut { out.cut.append(t) }
                continue
            }
            out.slow.append(t)
            let rows = (try? catalog.search(text, tape: t, limit: limit)) ?? []
            if rows.count >= limit { out.cut.append(t) }
            out.rows += rows
        }
        if isCancelled() { out.cancelled = true }
        return out
    }
}
