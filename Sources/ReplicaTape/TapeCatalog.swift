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
        public init(name: String, generation: Int?, capacity: UInt64, used: UInt64, fileCount: Int, origin: String,
                    location: String, updated: Date, formatted: Date?) {
            self.name = name; self.generation = generation; self.capacity = capacity; self.used = used; self.fileCount = fileCount
            self.origin = origin; self.location = location; self.updated = updated; self.formatted = formatted
        }
    }

    /// How `addFiles` treats a path the catalogue already lists.
    public enum AddMode: String, Sendable, Codable {
        /// The new row replaces the old one (AlphaReplica wrote and verified the file).
        case replace
        /// A Canister import, or a tape's file list read from its LTFS index: a known size, date or
        /// hash is never replaced by nothing, and a file AlphaReplica wrote (it has an xxh128) is left as it is.
        case keepKnown
    }

    public struct FileRow: Equatable, Hashable, Sendable, Codable {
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

    /// The catalogue's schema (`PRAGMA user_version`): 2 since paths are kept in NFC, 3 since rows
    /// another writer adds are watched (`nfc_pending`), 4 since each tape's size and file count are
    /// kept up to date by triggers (`tape_totals`). A file of an earlier version gets what it
    /// lacks when it is opened; its rows are then looked at once by `mergeDecomposedPaths`. A file a
    /// development build created at schema 3 with an `nfc_pending` whose ids could be reused gets the
    /// table again, its notes kept under the same ids.
    static let schemaVersion: Int32 = 4

    /// The first copy of the catalogue taken before decomposed paths were merged (kept for good).
    public var beforeNFCURL: URL { URL(fileURLWithPath: url.path + ".before-nfc") }
    /// The copy taken before a later merge (rows an earlier AlphaReplica added decomposed after the
    /// first one), replaced at each such merge.
    public var latestBeforeNFCURL: URL { URL(fileURLWithPath: url.path + ".before-nfc-latest") }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica/tapes.sqlite")
    }

    /// Opens (or creates) the catalogue. The app and `replica` may write to it at the same time:
    /// a writer waits up to `busyTimeout` for the other. Opening a catalogue that is up to date only
    /// reads it, so it never waits for another writer; a new file, or one from an earlier version
    /// (it gets the tables, columns and triggers it lacks), waits up to `openTimeout`. Only a
    /// catalogue before schema 4 reads its rows when opened, once: the size and file count of each
    /// tape are counted (about 20 s for 20 million files). Paths stored decomposed are merged by `mergeDecomposedPaths`, and rows a
    /// session could not add earlier (`keepForLater`) by `addPending`: sessions, exports and the app
    /// call them — not here.
    public init(url: URL = TapeCatalog.defaultURL, busyTimeout: TimeInterval = TapeCatalog.busyTimeout,
                openTimeout: TimeInterval? = nil) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CatalogError("cannot open \(url.path)")
        }
        sqlite3_busy_timeout(db, Int32(clamping: Int((openTimeout ?? busyTimeout) * 1000)))
        do {
            // A row an INSERT OR REPLACE replaces fires the delete trigger only so (`tape_totals`).
            // The system SQLite has it on by default; said here so it never depends on that.
            try exec("PRAGMA recursive_triggers = ON;")
            var mode = ""
            try query("PRAGMA journal_mode", []) { mode = Self.text($0, 0) ?? "" }
            if mode.lowercased() != "wal" { try exec("PRAGMA journal_mode=WAL;") }
            if try schemaIsOld() {
                try transaction(keepNotes: true) {
                    let version = try userVersionLocked()
                    // An `nfc_pending` without AUTOINCREMENT (a development build's schema 3): its notes
                    // are set aside, the table and its triggers made again, the notes put back.
                    let rebuild = try nfcPendingReusesIdsLocked()
                    if rebuild {
                        try execLocked("""
                        CREATE TEMP TABLE nfc_pending_kept AS SELECT rowid AS id, tape, path FROM nfc_pending;
                        DROP TRIGGER IF EXISTS files_nfc_insert;
                        DROP TRIGGER IF EXISTS files_nfc_update;
                        DROP TABLE nfc_pending;
                        """)
                    }
                    try execLocked("""
                    CREATE TABLE IF NOT EXISTS tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0,
                        origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL, formatted REAL);
                    CREATE TABLE IF NOT EXISTS files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL,
                        xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
                    CREATE INDEX IF NOT EXISTS files_name ON files(path COLLATE NOCASE);
                    CREATE TABLE IF NOT EXISTS erased(name TEXT PRIMARY KEY, erased REAL NOT NULL, renamed TEXT);
                    CREATE TABLE IF NOT EXISTS imports(name TEXT PRIMARY KEY, source TEXT NOT NULL, fingerprint TEXT NOT NULL, imported REAL NOT NULL);
                    \(Self.watchSQL)
                    \(Self.totalsSQL)
                    """)
                    if rebuild {
                        try execLocked("""
                        INSERT INTO nfc_pending(id, tape, path) SELECT id, tape, path FROM nfc_pending_kept ORDER BY id;
                        DROP TABLE temp.nfc_pending_kept;
                        """)
                    }
                    // Before 0.3 the tapes table had no format date.
                    if !(try columnsLocked("tapes")).contains("formatted") { try execLocked("ALTER TABLE tapes ADD COLUMN formatted REAL") }
                    // Before schema 3 nothing watched the rows: each one is looked at once (the mark
                    // '' / '', a tape name never used).
                    if version < 3, try existsLocked("SELECT 1 FROM files LIMIT 1") {
                        try execLocked("INSERT INTO nfc_pending(tape, path) VALUES('', '')")
                    }
                    // Before schema 4 nothing kept the totals: counted once, here.
                    if version < 4 { try recountTotalsLocked() }
                    try execLocked("PRAGMA user_version = \(Self.schemaVersion)")
                }
            }
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
        sqlite3_busy_timeout(db, Int32(clamping: Int(busyTimeout * 1000)))
    }

    /// AlphaReplica 0.2.8 and earlier (the CLI or the app of a Mac not yet updated) still write paths
    /// as the tool gave them, often decomposed. Plain SQL triggers, which those versions run
    /// without knowing it, note every row added or renamed with a path that is not plain ASCII
    /// (ASCII is always NFC) in `nfc_pending`; `mergeDecomposedPaths` looks at those rows only.
    /// AlphaReplica's own writes are all NFC: what its triggers note within its own transactions is
    /// forgotten before they commit (`forgetOwnNotesLocked`). A note's id is never given again, even
    /// once the table is empty (AUTOINCREMENT): a merge that read the notes up to an id deletes those
    /// and never one noted after it read them.
    static let watchSQL = """
        CREATE TABLE IF NOT EXISTS nfc_pending(id INTEGER PRIMARY KEY AUTOINCREMENT, tape TEXT NOT NULL, path TEXT NOT NULL);
        CREATE TRIGGER IF NOT EXISTS files_nfc_insert AFTER INSERT ON files WHEN NEW.path GLOB '*[^ -~]*'
            BEGIN INSERT INTO nfc_pending(tape, path) VALUES(NEW.tape, NEW.path); END;
        CREATE TRIGGER IF NOT EXISTS files_nfc_update AFTER UPDATE OF path ON files WHEN NEW.path GLOB '*[^ -~]*'
            BEGIN INSERT INTO nfc_pending(tape, path) VALUES(NEW.tape, NEW.path); END;
        """

    /// Each tape's size and file count, kept by plain SQL triggers — run by every writer, an earlier
    /// AlphaReplica too — so listing the tapes never reads their files (it read all of them, 20 s for
    /// a catalogue of 20 million files, at every launch). `revision` grows at each change of a file's
    /// tape, path or size: what was derived from a tape's files (the search index) is fresh while
    /// it stays the same. A row stays when its tape has no file any more.
    static let totalsSQL = """
        CREATE TABLE IF NOT EXISTS tape_totals(tape TEXT PRIMARY KEY, bytes INTEGER NOT NULL DEFAULT 0,
            files INTEGER NOT NULL DEFAULT 0, revision INTEGER NOT NULL DEFAULT 0);
        CREATE TRIGGER IF NOT EXISTS files_totals_insert AFTER INSERT ON files BEGIN
            INSERT INTO tape_totals(tape, bytes, files, revision) VALUES(NEW.tape, NEW.size, 1, 1)
            ON CONFLICT(tape) DO UPDATE SET bytes = bytes + excluded.bytes, files = files + 1, revision = revision + 1;
        END;
        CREATE TRIGGER IF NOT EXISTS files_totals_delete AFTER DELETE ON files BEGIN
            UPDATE tape_totals SET bytes = bytes - OLD.size, files = files - 1, revision = revision + 1 WHERE tape = OLD.tape;
        END;
        CREATE TRIGGER IF NOT EXISTS files_totals_update AFTER UPDATE OF tape, path, size ON files BEGIN
            UPDATE tape_totals SET bytes = bytes - OLD.size, files = files - 1, revision = revision + 1 WHERE tape = OLD.tape;
            INSERT INTO tape_totals(tape, bytes, files, revision) VALUES(NEW.tape, NEW.size, 1, 1)
            ON CONFLICT(tape) DO UPDATE SET bytes = bytes + excluded.bytes, files = files + 1, revision = revision + 1;
        END;
        """

    /// Counts every tape's size and files again (an upgrade to schema 4, or `recountTotals`); a
    /// revision always grows, so nothing derived from the tapes is taken for fresh.
    private func recountTotalsLocked() throws {
        try execLocked("""
            UPDATE tape_totals SET bytes = 0, files = 0, revision = revision + 1;
            INSERT INTO tape_totals(tape, bytes, files, revision)
                SELECT tape, COALESCE(SUM(size), 0), COUNT(*), 1 FROM files WHERE true GROUP BY tape
            ON CONFLICT(tape) DO UPDATE SET bytes = excluded.bytes, files = excluded.files, revision = revision + 1;
            """)
    }

    /// Counts the totals again from the files (a repair: the triggers keep them right).
    public func recountTotals() throws {
        try transaction { try recountTotalsLocked() }
    }

    /// Whether the file lacks a table, index, trigger or column this version uses, or is of an
    /// earlier schema (read only).
    private func schemaIsOld() throws -> Bool {
        var names: Set<String> = []
        try query("SELECT name FROM sqlite_master WHERE type IN ('table','index','trigger')", []) { if let n = Self.text($0, 0) { names.insert(n) } }
        guard names.isSuperset(of: ["tapes", "files", "files_name", "erased", "imports", "nfc_pending", "files_nfc_insert", "files_nfc_update",
                                    "tape_totals", "files_totals_insert", "files_totals_delete", "files_totals_update"]) else { return true }
        lock.lock(); defer { lock.unlock() }
        guard try userVersionLocked() >= Self.schemaVersion, try !nfcPendingReusesIdsLocked() else { return true }
        return !(try columnsLocked("tapes")).contains("formatted")
    }

    /// Whether `nfc_pending` exists without AUTOINCREMENT (a development build's schema 3): ids of
    /// notes deleted could be given again.
    private func nfcPendingReusesIdsLocked() throws -> Bool {
        let st = try prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'nfc_pending'", [])
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW else { return false }
        return !(Self.text(st, 0) ?? "").uppercased().contains("AUTOINCREMENT")
    }

    private func userVersionLocked() throws -> Int32 {
        let st = try prepare("PRAGMA user_version", [])
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_int(st, 0) : 0
    }

    private func existsLocked(_ sql: String, _ values: [Value] = []) throws -> Bool {
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW
    }

    private func int64Locked(_ sql: String, _ values: [Value] = []) throws -> Int64 {
        let st = try prepare(sql, values)
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_int64(st, 0) : 0
    }

    /// The last note of `nfc_pending` now (0 when there is none): taken at the start of one of this
    /// catalogue's write transactions, everything noted after it is this transaction's own.
    private func lastNoteLocked() throws -> Int64 { try int64Locked("SELECT COALESCE(MAX(rowid), 0) FROM nfc_pending") }

    /// Forgets what the triggers noted of this transaction's own rows (all NFC), before it commits.
    private func forgetOwnNotesLocked(after mark: Int64) throws {
        try runLocked("DELETE FROM nfc_pending WHERE rowid > ?", [.int(mark)])
    }

    // MARK: paths stored decomposed

    /// Whether rows may be stored decomposed — an earlier catalogue not looked at yet, or rows an
    /// earlier AlphaReplica added since the last merge —, so `mergeDecomposedPaths` has work.
    /// One row read (`LIMIT 1`): cheap enough at every opening.
    public func hasPathsToMerge() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return try existsLocked("SELECT 1 FROM nfc_pending LIMIT 1")
    }

    public struct NFCMerge: Equatable, Sendable {
        /// Rows whose path became NFC (merged with the row of the same file when there was one).
        public var rows: Int
        /// The verified copy of the catalogue taken first (nil when no row changed).
        public var copy: URL?
    }

    /// Every path the catalogue holds decomposed becomes NFC; where it holds one file under both
    /// forms, the two become one row (`merged`). Looks at the rows noted in `nfc_pending` only, or
    /// at every row not plain ASCII once after an upgrade. When a row is about to change, a copy of
    /// the file is taken first and verified (`copyBeforeMerge`); without it nothing changes. Rows
    /// are merged a thousand per transaction, with a pause after each as long as it took (10 to 100
    /// ms): a writer that waits (the app, the CLI) gets in between two of them. AlphaReplica 0.2.8
    /// waits for nobody: a write of it that comes during a transaction is refused, so on a large old
    /// catalogue it is refused often for as long as the merge runs (a merge of 600,000 rows without
    /// the pause refused most of its writes for 25 s); the pause lets in those that come between two
    /// transactions, and makes the merge up to twice as long. Slow on a large catalogue the first
    /// time: the app runs it away from the main thread, on its own connection.
    /// `willMerge` is told how many rows are about to be looked at, before the copy is taken.
    @discardableResult
    public func mergeDecomposedPaths(willMerge: (Int) -> Void = { _ in }) throws -> NFCMerge {
        var upTo: Int64 = 0, everything = false
        do {
            lock.lock(); defer { lock.unlock() }
            upTo = try int64Locked("SELECT COALESCE(MAX(rowid), 0) FROM nfc_pending")
            everything = try existsLocked("SELECT 1 FROM nfc_pending WHERE tape = '' AND path = '' AND rowid <= ?", [.int(upTo)])
        }
        guard upTo > 0 else { return NFCMerge(rows: 0, copy: nil) }
        var candidates: [(tape: String, path: String)] = []
        var seen: Set<String> = []
        let sql = everything ? "SELECT tape, path FROM files WHERE path GLOB '*[^ -~]*'"
                             : "SELECT f.tape, f.path FROM nfc_pending p JOIN files f ON f.tape = p.tape AND f.path = p.path WHERE p.rowid <= ?"
        try query(sql, everything ? [] : [.int(upTo)]) { st in
            let tape = Self.text(st, 0) ?? "", path = Self.text(st, 1) ?? ""
            if !Self.isNFC(path), seen.insert(tape + "\u{0}" + path).inserted { candidates.append((tape, path)) }
        }
        var copy: URL?
        var changed = 0
        var pause: TimeInterval = 0.01
        if !candidates.isEmpty {
            willMerge(candidates.count)
            copy = try copyBeforeMerge()
            var i = 0
            while i < candidates.count {
                if i > 0 { Thread.sleep(forTimeInterval: pause) }
                let chunk = candidates[i..<min(i + 1000, candidates.count)]
                let start = Date()
                try transaction {
                    for c in chunk where try mergeOneLocked(tape: c.tape, path: c.path) { changed += 1 }
                }
                pause = min(0.1, max(0.01, Date().timeIntervalSince(start)))
                i += chunk.count
            }
        }
        // The notes this merge read: ids are never given again (AUTOINCREMENT), so a note added
        // meanwhile, even after another merge emptied the table, is above `upTo` and waits for the
        // next merge.
        try run("DELETE FROM nfc_pending WHERE rowid <= ?", [.int(upTo)])
        return NFCMerge(rows: changed, copy: copy)
    }

    /// One row stored decomposed takes its NFC path, merged with the row already there under it.
    /// The row is read again here: another writer may have changed or removed it since it was noted.
    private func mergeOneLocked(tape: String, path: String) throws -> Bool {
        func read(_ p: String) throws -> FileRow? {
            let st = try prepare("SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? AND path=?", [.text(tape), .text(p)])
            defer { sqlite3_finalize(st) }
            return sqlite3_step(st) == SQLITE_ROW ? Self.row(st) : nil
        }
        guard var mine = try read(path), !Self.isNFC(mine.path) else { return false }
        mine.path = Self.key(path)
        let row = try read(mine.path).map { Self.merged($0, mine) } ?? mine
        try runLocked("DELETE FROM files WHERE tape=? AND path=?", [.text(tape), .text(path)])
        try runLocked("INSERT OR REPLACE INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)",
                      [.text(row.tape), .text(row.path), .int(Int64(clamping: row.size)), row.modified.map { .real($0.timeIntervalSince1970) } ?? .null,
                       row.xxh64.map { .text($0) } ?? .null, row.xxh128.map { .text($0) } ?? .null])
        return true
    }

    /// Before rows are merged, a copy of the catalogue: the first one at `beforeNFCURL`, kept for
    /// good once it is a valid catalogue; any later one at `latestBeforeNFCURL`. A file already at
    /// `beforeNFCURL` that is not a valid catalogue (an empty or partial file a copy that was cut
    /// short left, a link) is replaced. Two merges at once (the app and the CLI) take their copies
    /// one after the other (`<catalogue>.before-nfc.lock`): the second sees the first copy and
    /// writes the later one, never over the first.
    func copyBeforeMerge() throws -> URL {
        let fd = open(url.path + ".before-nfc.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CatalogError("The catalogue was not copied (its lock beside it cannot be opened: \(String(cString: strerror(errno)))); its paths are not merged, nothing changed.") }
        defer { close(fd) }   // closing releases the lock
        while flock(fd, LOCK_EX) != 0 { guard errno == EINTR else { throw CatalogError("The catalogue was not copied (its lock: \(String(cString: strerror(errno)))); its paths are not merged, nothing changed.") } }
        let target = Self.isValidCopy(beforeNFCURL) ? latestBeforeNFCURL : beforeNFCURL
        try copy(to: target)
        return target
    }

    /// `VACUUM INTO` a temporary name beside `target`, of this process and this copy alone
    /// (`<target>.<pid>-<n>.partial`: two copies at once never write the same file), checked —
    /// it opens, `quick_check` says ok, it holds as many files as the catalogue —, flushed to the
    /// disk, then renamed to `target` in one step: `target` is never a partial copy. Temporaries a
    /// process that has ended left beside `target` are removed first; another live process's never.
    func copy(to target: URL) throws {
        Self.removeStaleTemporaries(of: target)
        let temp = URL(fileURLWithPath: target.path + ".\(getpid())-\(Self.copyCounter.next()).partial")
        func removeTemp() throws {
            for p in [temp.path, temp.path + "-journal", temp.path + "-wal", temp.path + "-shm"] {
                var st = stat()
                guard lstat(p, &st) == 0 else { continue }
                if st.st_mode & S_IFMT == S_IFDIR { throw CatalogError("\(p) is a folder: the catalogue cannot be copied there.") }
                guard unlink(p) == 0 else { throw CatalogError("\(p) cannot be removed: \(String(cString: strerror(errno)))") }
            }
        }
        func files() throws -> Int64 { lock.lock(); defer { lock.unlock() }; return try int64Locked("SELECT count(*) FROM files") }
        var why = "it could not be checked"
        for _ in 0..<2 {
            try removeTemp()
            let before = try files()
            try exec("VACUUM INTO '\(temp.path.replacingOccurrences(of: "'", with: "''"))'")
            let after = try files()
            guard before == after else { why = "another program wrote to the catalogue meanwhile"; continue }   // tried once more
            guard Self.isValidCopy(temp, files: before) else { why = "the copy is not a sound catalogue"; break }
            let fd = open(temp.path, O_RDONLY)
            if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) }
            guard rename(temp.path, target.path) == 0 else {
                why = "it could not be renamed to \(target.lastPathComponent): \(String(cString: strerror(errno)))"; break
            }
            let dir = open(target.deletingLastPathComponent().path, O_RDONLY)
            if dir >= 0 { _ = fsync(dir); close(dir) }
            return
        }
        try? removeTemp()
        throw CatalogError("The catalogue was not copied to \(target.path) (\(why)); its paths are not merged, nothing changed.")
    }

    private static let copyCounter = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    }

    /// Removes `<target>.<pid>-<n>.partial` (and its `-journal`, `-wal`, `-shm`) left by a process
    /// that has ended; a live process's temporaries, and every other file, are left alone.
    static func removeStaleTemporaries(of target: URL) {
        let dir = target.deletingLastPathComponent(), prefix = target.lastPathComponent + "."
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count)
            guard let dash = rest.firstIndex(of: "-"), let pid = pid_t(rest[..<dash]), pid > 0, pid != getpid() else { continue }
            let after = rest[rest.index(after: dash)...], digits = after.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, [".partial", ".partial-journal", ".partial-wal", ".partial-shm"].contains(String(after.dropFirst(digits.count))) else { continue }
            guard kill(pid, 0) != 0, errno == ESRCH else { continue }   // alive, or not ours to ask: kept
            let p = dir.appendingPathComponent(name).path
            var st = stat()
            if lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFREG || st.st_mode & S_IFMT == S_IFLNK { unlink(p) }
        }
    }

    /// A copy of the catalogue that can be relied on: a plain file (not a link), an SQLite database
    /// that opens, passes `quick_check`, has the files table — with `files` rows when given.
    static func isValidCopy(_ url: URL, files: Int64? = nil) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else { return false }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // Not SQLITE_OPEN_NOFOLLOW: it refuses a link anywhere in the path (/var is one); the lstat
        // above refuses the file itself being a link.
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        func scalar(_ sql: String) -> String? {
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(s) }
            return sqlite3_step(s) == SQLITE_ROW ? text(s!, 0) : nil
        }
        guard scalar("PRAGMA quick_check") == "ok", let n = scalar("SELECT count(*) FROM files").flatMap({ Int64($0) }) else { return false }
        return files.map { $0 == n } ?? true
    }

    /// One file catalogued twice (two Unicode forms of its path): the row with the most hashes (an
    /// xxh128 over an xxh64 alone, a hash over none) wins, then the latest modification date, then
    /// `a`; what it lacks comes from the other — its size when it has none, the other's hashes only
    /// when both say the same size (else they may describe another version of the file).
    static func merged(_ a: FileRow, _ b: FileRow) -> FileRow {
        func score(_ r: FileRow) -> Int { (r.xxh128 != nil ? 2 : 0) + (r.xxh64 != nil ? 1 : 0) }
        let aWins = score(a) != score(b) ? score(a) > score(b)
                  : (a.modified ?? .distantPast) >= (b.modified ?? .distantPast)
        var m = aWins ? a : b
        let other = aWins ? b : a
        if m.size == 0 { m.size = other.size }
        if m.size == other.size {
            m.xxh128 = m.xxh128 ?? other.xxh128
            m.xxh64 = m.xxh64 ?? other.xxh64
        }
        m.modified = m.modified ?? other.modified
        return m
    }

    private func columnsLocked(_ table: String) throws -> Set<String> {
        var columns: Set<String> = []
        let st = try prepare("PRAGMA table_info(\(table))", [])
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW { if let n = Self.text(st, 1) { columns.insert(n) } }
        return columns
    }

    /// Paths are kept in Unicode's composed form (NFC, as LTFS stores names): one file named in
    /// either form is one row.
    public static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping }

    /// Whether `path` is stored as its NFC form, byte for byte (Swift's `==` takes both forms as equal).
    static func isNFC(_ path: String) -> Bool { key(path).utf8.elementsEqual(path.utf8) }

    /// Format dates are kept to the second, as exported: the value read back is the value written.
    static func second(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down)) }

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
    /// under that name, and under `erased` (the volume the format destroyed), is gone, rows kept for
    /// later included. An erased name that is not `name` leaves a record (`erasedTapes`), so a
    /// Canister catalogue of it is not imported again and the export can say it is gone.
    public func recordFormat(_ name: String, generation: Int?, capacity: UInt64, erased: String? = nil, at date: Date = Date()) throws {
        let when = Self.second(date)
        try transaction {
            for gone in Set([name] + (erased.map { [$0] } ?? [])) {
                try runLocked("DELETE FROM files WHERE tape=?", [.text(gone)])
                if gone != name {
                    try runLocked("DELETE FROM tapes WHERE name=?", [.text(gone)])
                    try runLocked("INSERT OR REPLACE INTO erased(name, erased, renamed) VALUES(?,?,?)", [.text(gone), .real(when.timeIntervalSince1970), .text(name)])
                }
            }
            try runLocked("DELETE FROM erased WHERE name=?", [.text(name)])
            for gone in Set([name] + (erased.map { [$0] } ?? [])) { try runLocked("DELETE FROM imports WHERE name=?", [.text(gone)]) }
            try runLocked("""
                INSERT INTO tapes(name, generation, capacity, origin, location, updated, formatted) VALUES(?,?,?,'replica','',?,?)
                ON CONFLICT(name) DO UPDATE SET generation=COALESCE(excluded.generation, generation),
                  capacity=MAX(excluded.capacity, capacity), origin='replica', updated=excluded.updated, formatted=excluded.formatted
                """, [.text(name), generation.map { .int(Int64($0)) } ?? .null, .int(Int64(clamping: capacity)),
                      .real(date.timeIntervalSince1970), .real(when.timeIntervalSince1970)])
        }
        dropPending(tapes: Set([name] + (erased.map { [$0] } ?? [])), before: when)
    }

    /// `recordFormat`, for a tape the drive has just formatted: the catalogue must not go on listing
    /// the old files. Tried three times; then the record waits beside the catalogue
    /// (`keepForLater`) and is applied first at the next `addPending`, with a warning returned.
    /// Throws only when neither worked — the tape is formatted, and the message says the catalogue
    /// still lists what it held.
    public func recordFormatSafely(_ name: String, generation: Int?, capacity: UInt64, erased: String?, at date: Date) throws -> [String] {
        var last: Error?
        for attempt in 0..<3 {
            do { try recordFormat(name, generation: generation, capacity: capacity, erased: erased, at: date); return [] }
            catch { last = error; if attempt < 2 { Thread.sleep(forTimeInterval: 0.5) } }
        }
        do {
            try keep(PendingBatch(tape: name, created: Self.second(date), mode: .replace, rows: nil,
                                  format: .init(generation: generation, capacity: capacity, erased: erased)))
            return ["\(name) is formatted, but the catalogue could not record it now (\(last!)); it is recorded at the next session or export."]
        } catch {
            throw TapeError("\(name) is formatted, but the catalogue could not record it (\(last!); \(error)): it still lists what \(erased ?? name) held before. Format it again, or remove \(erased ?? name) from the catalogue.")
        }
    }

    public struct ErasedTape: Equatable, Sendable, Codable {
        public var name: String
        public var erased: Date
        /// The name it was formatted under (nil when unknown).
        public var renamed: String?
    }

    /// Tapes AlphaReplica erased under another name: they no longer exist.
    public func erasedTapes() throws -> [ErasedTape] {
        var out: [ErasedTape] = []
        try query("SELECT name, erased, renamed FROM erased ORDER BY name", []) { st in
            out.append(ErasedTape(name: Self.text(st, 0) ?? "", erased: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), renamed: Self.text(st, 2)))
        }
        return out
    }

    /// AlphaReplica read the whole tape (an index job): its rows become `rows`. A file no longer on
    /// the tape leaves the catalogue; a file whose size is unchanged keeps the hashes the catalogue
    /// had when `rows` brings none. The tape becomes AlphaReplica's (`origin` "replica"), its format
    /// date is kept, `updated` is now.
    public func recordIndex(_ name: String, rows: [FileRow], generation: Int?, capacity: UInt64, at date: Date = Date()) throws {
        // A format of this tape waiting beside the catalogue is older than this index: recorded
        // first, or it would delete what the index found when applied later.
        try applyPendingFormats(pendingBatches().filter { $0.batch.format != nil && $0.batch.tape == name })
        let before = Dictionary(try files(onTape: name).map { (Self.key($0.path), $0) }, uniquingKeysWith: { a, _ in a })
        var seen: Set<String> = []
        let merged = rows.compactMap { r -> FileRow? in
            var r = r
            r.tape = name
            r.path = Self.key(r.path)
            guard seen.insert(r.path).inserted else { return nil }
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

    // MARK: a planner's catalogue (docs/bridge.md § 1b)

    /// What an imported volume did to the catalogue.
    public enum ImportOutcome: String, Sendable { case replaced, completed }

    /// The fingerprint each volume had when it was last imported from `source` ("cockpit").
    public func importedFingerprints(source: String) throws -> [String: String] {
        var out: [String: String] = [:]
        try query("SELECT name, fingerprint FROM imports WHERE source=?", [.text(source)]) { st in
            if let n = Self.text(st, 0) { out[n] = Self.text(st, 1) ?? "" }
        }
        return out
    }

    /// A tape of a planner's catalogue, read whole (`rows`). A tape AlphaReplica wrote or indexed
    /// (origin "replica") is **completed, never changed**: a path it lacks is added, a size or hash
    /// it lacks filled in, a row with its own xxh128 left as it is (`keepKnown`). Any other tape
    /// (new, `origin` already, or a Canister import) gets exactly `rows`, keeping the hashes the
    /// catalogue had for a file of unchanged size when `rows` gives none; it becomes `origin`.
    /// The fingerprint is recorded in the same transaction.
    @discardableResult
    public func recordImportedVolume(_ name: String, rows: [FileRow], generation: Int?, origin: String, source: String,
                                     fingerprint: String, at date: Date = Date()) throws -> ImportOutcome {
        try applyPendingFormats(pendingBatches().filter { $0.batch.format != nil && $0.batch.tape == name })
        let existing = try tape(name)
        let ours = existing?.origin == "replica"
        let before = ours ? [:] : Dictionary(try files(onTape: name).map { (Self.key($0.path), $0) }, uniquingKeysWith: { a, _ in a })
        var seen: Set<String> = []
        let merged = rows.compactMap { r -> FileRow? in
            var r = r
            r.tape = name
            r.path = Self.key(r.path)
            guard seen.insert(r.path).inserted else { return nil }
            if let old = before[r.path], old.size == r.size || r.size == 0 {
                r.size = r.size == 0 ? old.size : r.size
                r.xxh64 = r.xxh64 ?? old.xxh64
                r.xxh128 = r.xxh128 ?? old.xxh128
                r.modified = r.modified ?? old.modified
            }
            return r
        }
        let capacity = generation.flatMap { LTOGeneration.capacity[$0] } ?? 0
        try transaction {
            if ours {
                let st = try prepare("""
                    INSERT INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)
                    ON CONFLICT(tape, path) DO UPDATE SET size=CASE WHEN size > 0 THEN size ELSE excluded.size END,
                      mtime=COALESCE(mtime, excluded.mtime), xxh64=COALESCE(xxh64, excluded.xxh64), xxh128=COALESCE(xxh128, excluded.xxh128)
                    WHERE files.xxh128 IS NULL
                    """, [])
                defer { sqlite3_finalize(st) }
                for r in merged {
                    sqlite3_reset(st)
                    bind(st, [.text(r.tape), .text(r.path), .int(Int64(clamping: r.size)), r.modified.map { .real($0.timeIntervalSince1970) } ?? .null,
                              r.xxh64.map { .text($0) } ?? .null, r.xxh128.map { .text($0) } ?? .null])
                    guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
                }
            } else {
                try runLocked("""
                    INSERT INTO tapes(name, generation, capacity, origin, location, updated) VALUES(?,?,?,?,'',?)
                    ON CONFLICT(name) DO UPDATE SET generation=COALESCE(excluded.generation, generation),
                      capacity=MAX(excluded.capacity, capacity), origin=excluded.origin, updated=excluded.updated
                    """, [.text(name), generation.map { .int(Int64($0)) } ?? .null, .int(Int64(clamping: capacity)), .text(origin),
                          .real(date.timeIntervalSince1970)])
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
            try runLocked("INSERT OR REPLACE INTO imports(name, source, fingerprint, imported) VALUES(?,?,?,?)",
                          [.text(name), .text(source), .text(fingerprint), .real(date.timeIntervalSince1970)])
        }
        return ours ? .completed : .replaced
    }

    /// The tapes of `origin` a planner's list no longer names (`keeping`) leave the catalogue, and the
    /// fingerprints of `source` for names it no longer lists are forgotten. Nothing else is removed.
    /// Returns the tapes removed.
    @discardableResult
    public func removeImportedVolumes(origin: String, source: String, keeping: Set<String>) throws -> [String] {
        let gone = try tapes().filter { $0.origin == origin && !keeping.contains($0.name) }.map(\.name)
        let stale = try importedFingerprints(source: source).keys.filter { !keeping.contains($0) }
        guard !gone.isEmpty || !stale.isEmpty else { return [] }
        try transaction {
            for n in gone {
                try runLocked("DELETE FROM files WHERE tape=?", [.text(n)])
                try runLocked("DELETE FROM tapes WHERE name=?", [.text(n)])
            }
            for n in Set(gone).union(stale) { try runLocked("DELETE FROM imports WHERE name=? AND source=?", [.text(n), .text(source)]) }
        }
        dropPending(tapes: Set(gone), before: nil)
        return gone
    }

    /// The tape changed now (a write session ended).
    public func touch(_ name: String, at date: Date = Date()) throws {
        try run("UPDATE tapes SET updated=? WHERE name=?", [.real(date.timeIntervalSince1970), .text(name)])
    }

    public func setLocation(_ tape: String, _ location: String) throws {
        try run("UPDATE tapes SET location=? WHERE name=?", [.text(location), .text(tape)])
    }

    /// Add file rows for a tape, in one transaction (see `AddMode` for rows already there).
    ///
    /// A format of one of their tapes still waiting beside the catalogue (`recordFormatSafely`) is
    /// recorded first: applied later, it would delete these rows. When it still cannot be, the
    /// rows of that tape wait beside it too, kept after it, so `addPending` adds them after the
    /// format, in the order they happened.
    public func addFiles(_ rows: [FileRow], mode: AddMode = .replace) throws {
        if let e = addFilesFailure { throw e }
        var rows = rows
        let tapes = Set(rows.map(\.tape))
        let formats = pendingBatches().filter { $0.batch.format != nil && tapes.contains($0.batch.tape) }
        if !formats.isEmpty {
            do { try applyPendingFormats(formats) } catch {
                let waiting = Set(formats.map(\.batch.tape))
                // Dated after every format waiting, so they are added after it.
                let after = formats.map(\.batch.created).max().map { max($0.addingTimeInterval(1), Date()) } ?? Date()
                try keepForLater(rows.filter { waiting.contains($0.tape) }, mode: mode, at: after)
                rows.removeAll { waiting.contains($0.tape) }
                if rows.isEmpty { return }
            }
        }
        try insertFiles(rows, mode: mode)
    }

    /// Records formats kept for later, oldest first, and forgets each once recorded.
    private func applyPendingFormats(_ batches: [(url: URL, batch: PendingBatch)]) throws {
        for (u, b) in batches.sorted(by: { $0.batch.created < $1.batch.created }) {
            guard let f = b.format, FileManager.default.fileExists(atPath: u.path) else { continue }
            try applyFormat(b.tape, f, created: b.created)
            try? FileManager.default.removeItem(at: u)
        }
    }

    /// A format kept for later, unless the catalogue knows of a later one (recorded meanwhile): an
    /// older format applied after a newer one would delete the newer tape's rows.
    private func applyFormat(_ tape: String, _ f: PendingBatch.Format, created: Date) throws {
        if let known = try self.tape(tape)?.formatted, known >= created { return }
        try recordFormat(tape, generation: f.generation, capacity: f.capacity, erased: f.erased, at: created)
    }

    private func insertFiles(_ rows: [FileRow], mode: AddMode) throws {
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
                bind(st, [.text(r.tape), .text(Self.key(r.path)), .int(Int64(clamping: r.size)), r.modified.map { .real($0.timeIntervalSince1970) } ?? .null,
                          r.xxh64.map { .text($0) } ?? .null, r.xxh128.map { .text($0) } ?? .null])
                guard sqlite3_step(st) == SQLITE_DONE else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
            }
        }
    }

    /// The tape leaves the catalogue, with the rows kept for it for later.
    public func removeTape(_ name: String) throws {
        try transaction {
            try runLocked("DELETE FROM files WHERE tape=?", [.text(name)])
            try runLocked("DELETE FROM tapes WHERE name=?", [.text(name)])
            try runLocked("DELETE FROM imports WHERE name=?", [.text(name)])
        }
        dropPending(tapes: [name], before: nil)
    }

    // MARK: rows kept for later

    /// Where rows wait that a session sealed on tape but could not add (the catalogue was locked,
    /// the disk full…): beside the catalogue, one JSON file per batch, with its tape, when it was
    /// kept and how to add it.
    public var pendingFolder: URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-pending", isDirectory: true)
    }

    /// One batch kept for later: rows for one tape, or a format to record.
    struct PendingBatch: Codable {
        struct Format: Codable { var generation: Int?; var capacity: UInt64; var erased: String? }
        var tape: String
        var created: Date
        var mode: AddMode
        var rows: [FileRow]?
        var format: Format?
    }

    /// Keeps rows that could not be added now (one batch per tape); `addPending` adds them later,
    /// the same way (`mode`).
    public func keepForLater(_ rows: [FileRow], mode: AddMode = .replace, at date: Date = Date()) throws {
        for (tape, batch) in Dictionary(grouping: rows, by: \.tape) {
            try keep(PendingBatch(tape: tape, created: date, mode: mode, rows: batch, format: nil))
        }
    }

    private func keep(_ batch: PendingBatch) throws {
        try FileManager.default.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        try e.encode(batch).write(to: pendingFolder.appendingPathComponent("\(UUID().uuidString).json"), options: .atomic)
    }

    /// The batches waiting, oldest first (a format before rows kept at the same time). A file of
    /// 0.3's first days (rows only) is one `replace` batch dated by the file.
    private func pendingBatches() -> [(url: URL, batch: PendingBatch)] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: pendingFolder.path) else { return [] }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        let old = JSONDecoder(); old.dateDecodingStrategy = .iso8601
        var out: [(URL, PendingBatch)] = []
        for n in names where n.hasSuffix(".json") {
            let u = pendingFolder.appendingPathComponent(n)
            guard let data = try? Data(contentsOf: u) else { continue }
            if let b = try? d.decode(PendingBatch.self, from: data) { out.append((u, b)); continue }
            if let rows = try? old.decode([FileRow].self, from: data), let tape = rows.first?.tape {
                let date = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                out.append((u, PendingBatch(tape: tape, created: date, mode: .replace, rows: rows, format: nil)))
            }
            // Anything else is left for a person to look at.
        }
        return out.sorted { a, b in
            a.1.created != b.1.created ? a.1.created < b.1.created : (a.1.format != nil && b.1.format == nil)
        }
    }

    /// Forgets the batches of `tapes` (kept before `before`, or all): the tape was formatted or removed.
    private func dropPending(tapes: Set<String>, before: Date?) {
        for (u, b) in pendingBatches() where tapes.contains(b.tape) && b.format == nil && (before.map { b.created < $0 } ?? true) {
            try? FileManager.default.removeItem(at: u)
        }
    }

    /// Adds what was kept for later, oldest first, and forgets each batch once it is in. A batch of
    /// rows kept before its tape's last format is dropped (those files are gone); a tape the
    /// catalogue does not list is added with them. Returns the rows added.
    @discardableResult
    public func addPending() throws -> Int {
        var added = 0
        for (u, b) in pendingBatches() {
            if let f = b.format {
                guard FileManager.default.fileExists(atPath: u.path) else { continue }   // recorded by an addFiles meanwhile
                try applyFormat(b.tape, f, created: b.created)
                try? FileManager.default.removeItem(at: u)
                continue
            }
            guard FileManager.default.fileExists(atPath: u.path) else { continue }   // dropped by a format just applied
            let tape = try self.tape(b.tape)
            if let formatted = tape?.formatted, b.created < formatted { try? FileManager.default.removeItem(at: u); continue }
            let rows = b.rows ?? []
            if tape == nil, !rows.isEmpty {
                let gen = TapeName.generation(b.tape)
                try upsertTape(b.tape, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: "replica")
            }
            try insertFiles(rows, mode: b.mode)
            try? FileManager.default.removeItem(at: u)
            added += rows.count
        }
        return added
    }

    // MARK: read

    public func tapes() throws -> [Tape] {
        var out: [Tape] = []
        try query("""
            SELECT t.name, t.generation, t.capacity, t.origin, t.location, t.updated, COALESCE(s.bytes,0), COALESCE(s.files,0), t.formatted
            FROM tapes t LEFT JOIN tape_totals s ON s.tape = t.name ORDER BY t.name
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

    /// What changes when a tape's files do: its count, size and `revision` (see `totalsSQL`).
    public struct Revision: Equatable, Hashable, Sendable {
        public var revision: Int64
        public var files: Int
        public var bytes: UInt64
        public init(revision: Int64, files: Int, bytes: UInt64) { self.revision = revision; self.files = files; self.bytes = bytes }
    }

    /// Each tape's revision (cheap: one row per tape).
    public func revisions() throws -> [String: Revision] {
        var out: [String: Revision] = [:]
        try query("SELECT t.name, COALESCE(s.revision,0), COALESCE(s.files,0), COALESCE(s.bytes,0) FROM tapes t LEFT JOIN tape_totals s ON s.tape = t.name", []) { st in
            out[Self.text(st, 0) ?? ""] = Revision(revision: sqlite3_column_int64(st, 1), files: Int(sqlite3_column_int64(st, 2)),
                                                    bytes: UInt64(max(0, sqlite3_column_int64(st, 3))))
        }
        return out
    }

    /// A tape's files in path order — path, size, date — as they were at one moment, with the
    /// tape's revision at that moment (one read transaction: a writer meanwhile changes neither).
    /// Nil when the catalogue has no such tape.
    public func readTape(_ tape: String, _ body: (_ path: String, _ size: UInt64, _ mtime: Double?) throws -> Void) throws -> Revision? {
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN")
        do {
            var rev: Revision?
            let r = try prepare("SELECT COALESCE(s.revision,0), COALESCE(s.files,0), COALESCE(s.bytes,0) FROM tapes t LEFT JOIN tape_totals s ON s.tape = t.name WHERE t.name=?", [.text(tape)])
            if sqlite3_step(r) == SQLITE_ROW {
                rev = Revision(revision: sqlite3_column_int64(r, 0), files: Int(sqlite3_column_int64(r, 1)), bytes: UInt64(max(0, sqlite3_column_int64(r, 2))))
            }
            sqlite3_finalize(r)
            if rev != nil {
                let st = try prepare("SELECT path, size, mtime FROM files WHERE tape=? ORDER BY path", [.text(tape)])
                defer { sqlite3_finalize(st) }
                while true {
                    let rc = sqlite3_step(st)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw CatalogError(String(cString: sqlite3_errmsg(db))) }
                    try body(Self.text(st, 0) ?? "", UInt64(max(0, sqlite3_column_int64(st, 1))),
                             sqlite3_column_type(st, 2) == SQLITE_NULL ? nil : sqlite3_column_double(st, 2))
                }
            }
            try execLocked("COMMIT")
            return rev
        } catch { try? execLocked("ROLLBACK"); throw error }
    }

    /// Stops what this catalogue's connection is doing now (a search the operator typed past):
    /// it fails with "interrupted". Any thread.
    public func interrupt() { sqlite3_interrupt(db) }

    public func files(onTape tape: String, under prefix: String = "") throws -> [FileRow] {
        var out: [FileRow] = []
        let sql = prefix.isEmpty ? "SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? ORDER BY path"
                                 : "SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? AND (path=? OR path LIKE ? ESCAPE '\\') ORDER BY path"
        let p = Self.key(prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        let like = Self.escapeLike(p) + "/%"
        try query(sql, prefix.isEmpty ? [.text(tape)] : [.text(tape), .text(p), .text(like)]) { out.append(Self.row($0)) }
        return out
    }

    /// Files whose path contains `text` (case-insensitive), across all tapes.
    /// `tape`: only on that tape.
    public func search(_ text: String, tape: String? = nil, limit: Int = 500) throws -> [FileRow] {
        let q = Self.key(text.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty else { return [] }
        var out: [FileRow] = []
        let like = Value.text("%" + Self.escapeLike(q) + "%")
        if let tape {
            try query("SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE tape=? AND path LIKE ? ESCAPE '\\' COLLATE NOCASE ORDER BY path LIMIT ?",
                      [.text(tape), like, .int(Int64(limit))]) { out.append(Self.row($0)) }
        } else {
            try query("SELECT tape, path, size, mtime, xxh64, xxh128 FROM files WHERE path LIKE ? ESCAPE '\\' COLLATE NOCASE ORDER BY tape, path LIMIT ?",
                      [like, .int(Int64(limit))]) { out.append(Self.row($0)) }
        }
        return out
    }

    /// The size and number of files of a folder of a tape ("": the whole tape), or of one file.
    public func totals(onTape tape: String, under prefix: String) throws -> (bytes: UInt64, files: Int) {
        let p = Self.key(prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var out: (UInt64, Int) = (0, 0)
        // A range on (tape, path) — '0' follows '/' — reads only the folder's rows, and compares as
        // the tree and the copy engine do (case counts), unlike LIKE.
        let sql = p.isEmpty ? "SELECT COALESCE(SUM(size),0), COUNT(*) FROM files WHERE tape=?"
                            : "SELECT COALESCE(SUM(size),0), COUNT(*) FROM files WHERE tape=? AND (path=? OR (path>=? AND path<?))"
        try query(sql, p.isEmpty ? [.text(tape)] : [.text(tape), .text(p), .text(p + "/"), .text(p + "0")]) { st in
            out = (UInt64(sqlite3_column_int64(st, 0)), Int(sqlite3_column_int64(st, 1)))
        }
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
    /// Every path it writes is NFC: what the triggers note of its rows is forgotten before it
    /// commits (`watchSQL`), unless `keepNotes` (the upgrade, which notes the whole file on purpose).
    private func transaction(keepNotes: Bool = false, _ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try execLocked("BEGIN IMMEDIATE")
        do {
            let mark = keepNotes ? nil : try lastNoteLocked()
            try body()
            if let mark { try forgetOwnNotesLocked(after: mark) }
            try execLocked("COMMIT")
        }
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
