import Foundation
import SQLite3
import ReplicaHash

/// Tape names are the physical labels. Two corrections only, both opt-in:
/// Canister's catalog date suffix " (260913)" is dropped, and with `padDigits`
/// the trailing number is zero-padded (e.g. "ARCLTO7_29" → "ARCLTO7_029").
public enum TapeName {
    public static func normalize(_ raw: String, padDigits: Int? = nil) -> String {
        var n = raw.replacingOccurrences(of: #"\s*\(\d{6}\)\s*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if let pad = padDigits, let r = n.range(of: #"([_\s-])(\d{1,\#(max(1, pad - 1))})(?=\s*(\([^)]*\))?\s*$)"#, options: .regularExpression) {
            let match = String(n[r])
            let sep = match.prefix(1), digits = match.dropFirst()
            n.replaceSubrange(r, with: sep + String(repeating: "0", count: max(0, pad - digits.count)) + digits)
        }
        return n
    }

    /// A tape name is outside input (an LTFS volume attribute, a Canister catalogue, Cockpit):
    /// usable as one file name only if it has no "/", "\\", ":" or control character and is not
    /// empty, "." / ".." or hidden.
    public static func isSafe(_ name: String) -> Bool {
        let t = name.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t == name && !name.hasPrefix(".")
            && !name.contains { $0 == "/" || $0 == "\\" || $0 == ":" }
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }
    }

    /// The name as one safe file name (labels, JSONL exports): offending characters become "-",
    /// leading dots go, and an empty result is "Untitled".
    public static func safeFileName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        var out = String(String.UnicodeScalarView(name.unicodeScalars.map { bad.contains($0) ? "-" : $0 }))
            .trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        return out.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled" : out
    }

    /// LTO generation read from the name ("LTO8", "LTO 7"), if it says.
    public static func generation(_ name: String) -> Int? {
        guard let r = name.range(of: #"(?i)lto\s*0?(\d{1,2})"#, options: .regularExpression) else { return nil }
        return Int(name[r].filter(\.isNumber).drop(while: { $0 == "0" }))
    }
}

public enum LTOGeneration {
    /// Native capacities (video does not compress).
    public static let capacity: [Int: UInt64] = [5: 1_500_000_000_000, 6: 2_500_000_000_000, 7: 6_000_000_000_000,
                                                 8: 12_000_000_000_000, 9: 18_000_000_000_000, 10: 30_000_000_000_000]
    /// LTFS keeps an index on the tape; Canister reserves 5 %, so do we.
    public static let indexReserve = 0.05
    public static func usable(_ gen: Int) -> UInt64 { UInt64(Double(capacity[gen] ?? 0) * (1 - indexReserve)) }
}

/// The tape catalogue: every tape, every file on it, with its hash. Searchable
/// while the tapes sit in the vault. SQLite in Application Support.
public final class TapeCatalog {
    public struct Tape: Equatable, Sendable, Codable {
        public var name: String
        public var generation: Int?
        public var capacity: UInt64
        public var used: UInt64
        public var fileCount: Int
        /// "replica" when AlphaReplica wrote it, "canister" when imported.
        public var origin: String
        public var location: String
        /// When the tape was formatted, imported, or last written to (a session's start and end).
        public var updated: Date
        /// When AlphaReplica last formatted or erased the tape; nil when it does not know (formatted by
        /// another tool, or before 0.3). Everything the tape held before is gone.
        public var formatted: Date?
    }

    /// How `addFiles` treats a path the catalogue already lists.
    public enum AddMode: Sendable {
        /// The new row replaces the old one (AlphaReplica wrote and verified the file).
        case replace
        /// A Canister import, or a tape's file list read from its LTFS index: a known size, date or
        /// hash is never replaced by nothing, and a file AlphaReplica wrote (it has an xxh128) is left as it is.
        case keepKnown
    }

    public struct FileRow: Equatable, Sendable, Codable {
        public var tape: String
        public var path: String
        public var size: UInt64
        public var modified: Date?
        public var xxh64: String?
        public var xxh128: String?
        public init(tape: String, path: String, size: UInt64, modified: Date?, xxh64: String?, xxh128: String?) {
            self.tape = tape; self.path = path; self.size = size; self.modified = modified; self.xxh64 = xxh64; self.xxh128 = xxh128
        }
    }

    private var db: OpaquePointer?
    private let lock = NSLock()
    public let url: URL
    /// Tests only: `addFiles` throws this instead of writing (a catalogue another program keeps locked).
    var addFilesFailure: Error?

    /// How long a write waits for another writer (the app and `replica` share the file) before it fails.
    public static let busyTimeout: TimeInterval = 30

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica/tapes.sqlite")
    }

    /// Opens (or creates) the catalogue. The app and `replica` may write to it at the same time:
    /// a writer waits up to `busyTimeout` for the other. A file from an earlier version gets the
    /// columns it lacks. Rows a session could not add earlier (`keepForLater`) are added now when
    /// they can be.
    public init(url: URL = TapeCatalog.defaultURL, busyTimeout: TimeInterval = TapeCatalog.busyTimeout) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw CatalogError("cannot open \(url.path)")
        }
        sqlite3_busy_timeout(db, Int32(clamping: Int(busyTimeout * 1000)))
        try exec("PRAGMA journal_mode=WAL;")
        try transaction {
            try execLocked("""
            CREATE TABLE IF NOT EXISTS tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0,
                origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL, formatted REAL);
            CREATE TABLE IF NOT EXISTS files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL,
                xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
            CREATE INDEX IF NOT EXISTS files_name ON files(path COLLATE NOCASE);
            """)
            // Before 0.3 the tapes table had no format date.
            var columns: Set<String> = []
            let st = try prepare("PRAGMA table_info(tapes)", [])
            defer { sqlite3_finalize(st) }
            while sqlite3_step(st) == SQLITE_ROW { if let n = Self.text(st, 1) { columns.insert(n) } }
            if !columns.contains("formatted") { try execLocked("ALTER TABLE tapes ADD COLUMN formatted REAL") }
        }
        _ = try? addPending()
    }

    deinit { sqlite3_close(db) }

    // MARK: write

    /// Adds the tape, or updates what is known of it. `origin` "replica" (AlphaReplica writes to it)
    /// wins over "canister": a tape first imported from Canister becomes AlphaReplica's at its first
    /// write, and an import run again never turns it back.
    public func upsertTape(_ name: String, generation: Int?, capacity: UInt64, origin: String, location: String? = nil) throws {
        try run("""
            INSERT INTO tapes(name, generation, capacity, origin, location, updated) VALUES(?,?,?,?,?,?)
            ON CONFLICT(name) DO UPDATE SET generation=COALESCE(excluded.generation, generation),
              capacity=MAX(excluded.capacity, capacity), updated=excluded.updated,
              origin=CASE WHEN excluded.origin = 'replica' OR origin = 'replica' THEN 'replica' ELSE excluded.origin END,
              location=CASE WHEN excluded.location <> '' THEN excluded.location ELSE location END
            """, [.text(name), generation.map { .int(Int64($0)) } ?? .null, .int(Int64(clamping: capacity)), .text(origin), .text(location ?? ""),
                  .real(Date().timeIntervalSince1970)])
    }

    /// AlphaReplica formatted (or erased) a tape as `name` at `date`: whatever the catalogue listed
    /// under that name, and under `erased` (the volume the format destroyed), is gone.
    public func recordFormat(_ name: String, generation: Int?, capacity: UInt64, erased: String? = nil, at date: Date = Date()) throws {
        try transaction {
            for gone in Set([name] + (erased.map { [$0] } ?? [])) {
                try runLocked("DELETE FROM files WHERE tape=?", [.text(gone)])
                if gone != name { try runLocked("DELETE FROM tapes WHERE name=?", [.text(gone)]) }
            }
            try runLocked("""
                INSERT INTO tapes(name, generation, capacity, origin, location, updated, formatted) VALUES(?,?,?,'replica','',?,?)
                ON CONFLICT(name) DO UPDATE SET generation=COALESCE(excluded.generation, generation),
                  capacity=MAX(excluded.capacity, capacity), origin='replica', updated=excluded.updated, formatted=excluded.formatted
                """, [.text(name), generation.map { .int(Int64($0)) } ?? .null, .int(Int64(clamping: capacity)),
                      .real(date.timeIntervalSince1970), .real(date.timeIntervalSince1970)])
        }
    }

    /// AlphaReplica read the whole tape (an index job): its rows become `rows`. A file no longer on
    /// the tape leaves the catalogue; a file whose size is unchanged keeps the hashes the catalogue
    /// had when `rows` brings none. The tape becomes AlphaReplica's (`origin` "replica"), its format
    /// date is kept, `updated` is now.
    public func recordIndex(_ name: String, rows: [FileRow], generation: Int?, capacity: UInt64, at date: Date = Date()) throws {
        let before = Dictionary(try files(onTape: name).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let merged = rows.map { r -> FileRow in
            var r = r
            r.tape = name
            if let old = before[r.path], old.size == r.size {
                r.xxh64 = r.xxh64 ?? old.xxh64
                r.xxh128 = r.xxh128 ?? old.xxh128
                r.modified = r.modified ?? old.modified
            }
            return r
        }
        try transaction {
            try runLocked("""
                INSERT INTO tapes(name, generation, capacity, origin, location, updated) VALUES(?,?,?,'replica','',?)
                ON CONFLICT(name) DO UPDATE SET generation=COALESCE(excluded.generation, generation),
                  capacity=MAX(excluded.capacity, capacity), origin='replica', updated=excluded.updated
                """, [.text(name), generation.map { .int(Int64($0)) } ?? .null, .int(Int64(clamping: capacity)), .real(date.timeIntervalSince1970)])
            try runLocked("DELETE FROM files WHERE tape=?", [.text(name)])
            let st = try prepare("INSERT INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)", [])
            defer { sqlite3_finalize(st) }
            for r in merged {
                sqlite3_reset(st)
                bind(st, [.text(r.tape), .text(r.path), .int(Int64(clamping: r.size)), r.modified.map { .real($0.timeIntervalSince1970) } ?? .null,
                          r.xxh64.map { .text($0) } ?? .null, r.xxh128.map { .text($0) } ?? .null])
                guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
            }
        }
    }

    /// The tape changed now (a write session ended).
    public func touch(_ name: String, at date: Date = Date()) throws {
        try run("UPDATE tapes SET updated=? WHERE name=?", [.real(date.timeIntervalSince1970), .text(name)])
    }

    public func setLocation(_ tape: String, _ location: String) throws {
        try run("UPDATE tapes SET location=? WHERE name=?", [.text(location), .text(tape)])
    }

    /// Add file rows for a tape, in one transaction (see `AddMode` for rows already there).
    public func addFiles(_ rows: [FileRow], mode: AddMode = .replace) throws {
        if let e = addFilesFailure { throw e }
        let sql: String
        switch mode {
        case .replace: sql = "INSERT OR REPLACE INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)"
        case .keepKnown: sql = """
            INSERT INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)
            ON CONFLICT(tape, path) DO UPDATE SET size=CASE WHEN excluded.size > 0 THEN excluded.size ELSE size END,
              mtime=COALESCE(excluded.mtime, mtime), xxh64=COALESCE(excluded.xxh64, xxh64), xxh128=COALESCE(excluded.xxh128, xxh128)
            WHERE files.xxh128 IS NULL
            """
        }
        try transaction {
            let st = try prepare(sql, [])
            defer { sqlite3_finalize(st) }
            for r in rows {
                sqlite3_reset(st)
                bind(st, [.text(r.tape), .text(r.path), .int(Int64(clamping: r.size)), r.modified.map { .real($0.timeIntervalSince1970) } ?? .null,
                          r.xxh64.map { .text($0) } ?? .null, r.xxh128.map { .text($0) } ?? .null])
                guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
            }
        }
    }

    public func removeTape(_ name: String) throws {
        try transaction {
            try runLocked("DELETE FROM files WHERE tape=?", [.text(name)])
            try runLocked("DELETE FROM tapes WHERE name=?", [.text(name)])
        }
    }

    // MARK: rows kept for later

    /// Where rows wait that a session sealed on tape but could not add (the catalogue was locked,
    /// the disk full…): beside the catalogue, one JSON file per batch.
    public var pendingFolder: URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-pending", isDirectory: true)
    }

    /// Keeps rows that could not be added now; `addPending` adds them later.
    public func keepForLater(_ rows: [FileRow]) throws {
        try FileManager.default.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(rows).write(to: pendingFolder.appendingPathComponent("\(UUID().uuidString).json"), options: .atomic)
    }

    /// Adds the rows kept for later, oldest first, and forgets each batch once it is in. Returns the rows added.
    @discardableResult
    public func addPending() throws -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: pendingFolder.path) else { return 0 }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let files = names.filter { $0.hasSuffix(".json") }.map { pendingFolder.appendingPathComponent($0) }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                    < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        var added = 0
        for f in files {
            guard let rows = try? d.decode([FileRow].self, from: Data(contentsOf: f)) else { continue }   // left for a person to look at
            try addFiles(rows)
            try? fm.removeItem(at: f)
            added += rows.count
        }
        return added
    }

    // MARK: read

    public func tapes() throws -> [Tape] {
        var out: [Tape] = []
        try query("""
            SELECT t.name, t.generation, t.capacity, t.origin, t.location, t.updated, COALESCE(SUM(f.size),0), COUNT(f.path), t.formatted
            FROM tapes t LEFT JOIN files f ON f.tape = t.name GROUP BY t.name ORDER BY t.name
            """, []) { st in
            out.append(Tape(name: Self.text(st, 0) ?? "", generation: sqlite3_column_type(st, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(st, 1)),
                            capacity: UInt64(sqlite3_column_int64(st, 2)), used: UInt64(sqlite3_column_int64(st, 6)),
                            fileCount: Int(sqlite3_column_int64(st, 7)), origin: Self.text(st, 3) ?? "", location: Self.text(st, 4) ?? "",
                            updated: Date(timeIntervalSince1970: sqlite3_column_double(st, 5)),
                            formatted: sqlite3_column_type(st, 8) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 8))))
        }
        return out
    }

    public func tape(_ name: String) throws -> Tape? { try tapes().first { $0.name == name } }

    public func files(onTape tape: String, under prefix: String = "") throws -> [FileRow] {
        var out: [FileRow] = []
        let sql = prefix.isEmpty ? "SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? ORDER BY path"
                                 : "SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? AND (path=? OR path LIKE ? ESCAPE '\\') ORDER BY path"
        let p = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let like = Self.escapeLike(p) + "/%"
        try query(sql, prefix.isEmpty ? [.text(tape)] : [.text(tape), .text(p), .text(like)]) { out.append(Self.row($0)) }
        return out
    }

    /// Files whose path contains `text` (case-insensitive), across all tapes.
    public func search(_ text: String, limit: Int = 500) throws -> [FileRow] {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var out: [FileRow] = []
        try query("SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE path LIKE ? ESCAPE '\\' COLLATE NOCASE ORDER BY tape, path LIMIT ?",
                  [.text("%" + Self.escapeLike(q) + "%"), .int(Int64(limit))]) { out.append(Self.row($0)) }
        return out
    }

    /// Top-level folders of a tape with their size — what a tape "holds" at a glance.
    public func topFolders(onTape tape: String) throws -> [(name: String, bytes: UInt64, files: Int)] {
        var acc: [String: (UInt64, Int)] = [:]
        for f in try files(onTape: tape) {
            let top = f.path.split(separator: "/").first.map(String.init) ?? f.path
            let v = acc[top] ?? (0, 0)
            acc[top] = (v.0 + f.size, v.1 + 1)
        }
        return acc.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.name < $1.name }
    }

    // MARK: SQLite plumbing

    enum Value { case text(String), int(Int64), real(Double), null }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    static func text(_ st: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(cString: $0) }
    }

    static func row(_ st: OpaquePointer) -> FileRow {
        FileRow(tape: text(st, 0) ?? "", path: text(st, 1) ?? "", size: UInt64(sqlite3_column_int64(st, 2)),
                modified: sqlite3_column_type(st, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 3)),
                xxh64: text(st, 4), xxh128: text(st, 5))
    }

    private func exec(_ sql: String) throws { lock.lock(); defer { lock.unlock() }; try execLocked(sql) }

    private func execLocked(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "unknown"; sqlite3_free(err); throw CatalogError(m)
        }
    }

    private func bind(_ st: OpaquePointer, _ values: [Value]) {
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let t): sqlite3_bind_text(st, idx, t, -1, Self.transient)
            case .int(let n): sqlite3_bind_int64(st, idx, n)
            case .real(let r): sqlite3_bind_double(st, idx, r)
            case .null: sqlite3_bind_null(st, idx)
            }
        }
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
        bind(s, values)
        return s
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        lock.lock(); defer { lock.unlock() }
        try runLocked(sql, values)
    }

    private func runLocked(_ sql: String, _ values: [Value]) throws {
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
    }

    /// A write transaction taken at once (`BEGIN IMMEDIATE`): another writer — the CLI beside the app —
    /// waits on the busy timeout here, instead of failing half-way when a read turns into a write.
    private func transaction(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN IMMEDIATE")
        do { try body(); try execLocked("COMMIT") }
        catch { try? execLocked("ROLLBACK"); throw error }
    }

    private func query(_ sql: String, _ values: [Value], row: (OpaquePointer) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { row(st) } else if rc == SQLITE_DONE { break } else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
        }
    }
}

public struct CatalogError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}
