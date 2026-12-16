import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine

/// The final review of the tape work (2026-12-07): a tape still mounted though LTFS fails statfs
/// (F1), the copy taken before paths are merged (F2), rows an earlier AlphaReplica adds decomposed
/// after the merge (F3), the cleaner and links (F5). The reviewer's probes M1–M5, K1–K2 and T1.
final class TapeFinalReviewTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-final-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let e = FileManager.default.enumerator(atPath: root.path) {
            while let p = e.nextObject() as? String { chmod(root.appendingPathComponent(p).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    let nfd = "Sce\u{0300}ne", nfc = "Sc\u{00E8}ne"

    func row(_ tape: String, _ path: String, size: UInt64 = 10, xxh64: String? = nil, xxh128: String? = nil) -> TapeCatalog.FileRow {
        TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: xxh64, xxh128: xxh128)
    }

    func sql(_ url: URL, _ statements: String, file: StaticString = #filePath, line: UInt = #line) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK, file: file, line: line)
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, statements, nil, nil, &err)
        XCTAssertEqual(rc, SQLITE_OK, err.map { String(cString: $0) } ?? "", file: file, line: line)
        sqlite3_free(err)
        sqlite3_close(db)
    }

    func scalar(_ url: URL, _ q: String) -> String {
        var db: OpaquePointer?
        sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, q, -1, &st, nil)
        defer { sqlite3_finalize(st) }
        var out: [String] = []
        while sqlite3_step(st) == SQLITE_ROW { out.append(sqlite3_column_text(st, 0).map { String(cString: $0) } ?? "NULL") }
        return out.joined(separator: ",")
    }

    /// The bytes and dates of the catalogue's files: equal when nothing wrote to it.
    func fingerprint(_ url: URL) -> String {
        ["", "-wal"].map { suffix -> String in
            let p = url.path + suffix
            let a = try? FileManager.default.attributesOfItem(atPath: p)
            let d = (try? Data(contentsOf: URL(fileURLWithPath: p))) ?? Data()
            return "\(a?[.size] ?? "-"):\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(d.hashValue)"
        }.joined(separator: " ")
    }

    /// A catalogue as 0.2.8 leaves it: schema 0, no `formatted`, no `erased`, decomposed paths.
    func oldCatalogue(_ url: URL, extra: String = "") {
        sql(url, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL);
        CREATE TABLE files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL, xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
        CREATE INDEX files_name ON files(path COLLATE NOCASE);
        INSERT INTO tapes VALUES('T1', 8, 0, 'canister', '', 1);
        INSERT INTO files VALUES('T1', '\(nfd)/a.mov', 1000, 5, '00000000000000aa', NULL);
        INSERT INTO files VALUES('T1', '\(nfc)/a.mov', 1000, 9, NULL, 'cccccccccccccccccccccccccccccccc');
        INSERT INTO files VALUES('T1', '\(nfd)/only-nfd.mov', 2000, 5, '00000000000000bb', NULL);
        INSERT INTO files VALUES('T1', 'plain/b.mov', 3000, 5, NULL, NULL);
        INSERT INTO files VALUES('T1', '\(nfd)/differs.mov', 111, 5, '00000000000000dd', NULL);
        INSERT INTO files VALUES('T1', '\(nfc)/differs.mov', 222, 9, NULL, NULL);
        \(extra)
        """)
    }

    /// What 0.2.8 does when it opens the file and adds a row (it knows nothing of schema 3).
    func olderAppWrites(_ url: URL, tape: String, path: String) {
        sql(url, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL, xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
        INSERT INTO tapes(name, generation, capacity, origin, location, updated) VALUES('\(tape)',8,0,'replica','',2) ON CONFLICT(name) DO UPDATE SET updated=excluded.updated;
        INSERT OR REPLACE INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES('\(tape)', '\(path)', 500, 1, NULL, 'dddddddddddddddddddddddddddddddd');
        """)
    }

    // MARK: F2, F3: the merge of decomposed paths, and the copy before it (M1–M5, T1)

    /// M1. Opening an old catalogue only brings its schema up to date; the merge, run apart, takes a
    /// verified copy first, then merges; opening it again writes nothing.
    func testM1OpeningIsQuickTheMergeIsApartAndCopiesFirst() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        var cat: TapeCatalog? = try TapeCatalog(url: url)
        XCTAssertEqual(scalar(url, "SELECT count(*) FROM files"), "6", "opening changes no row")
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "\(TapeCatalog.schemaVersion)")
        XCTAssertTrue(try cat!.hasPathsToMerge())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cat!.beforeNFCURL.path), "no copy before a row is about to change")

        let m = try cat!.mergeDecomposedPaths()
        XCTAssertEqual(m.rows, 3)
        XCTAssertEqual(m.copy, cat!.beforeNFCURL)
        let rows = try cat!.files(onTape: "T1")
        XCTAssertEqual(rows.map(\.path), ["\(nfc)/a.mov", "\(nfc)/differs.mov", "\(nfc)/only-nfd.mov", "plain/b.mov"])
        let a = rows[0], differs = rows[1]
        XCTAssertEqual(a.xxh64, "00000000000000aa"); XCTAssertEqual(a.xxh128, "cccccccccccccccccccccccccccccccc")
        XCTAssertEqual(differs.size, 111, "the row with a hash wins; the other's size differs, nothing taken from it")
        XCTAssertFalse(try cat!.hasPathsToMerge())

        let copy = cat!.beforeNFCURL
        XCTAssertTrue(TapeCatalog.isValidCopy(copy, files: 6))
        XCTAssertEqual(scalar(copy, "PRAGMA integrity_check"), "ok")
        XCTAssertEqual(scalar(copy, "SELECT count(*) FROM files WHERE path LIKE '%' || char(768) || '%'"), "3", "the copy is the file as it was")
        XCTAssertEqual(temporaries(beside: copy), [])
        XCTAssertEqual(scalar(url, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"), "erased,files,imports,nfc_pending,sqlite_sequence,tape_totals,tapes")
        cat = nil

        // Opened again: nothing to merge, nothing written.
        sql(url, "PRAGMA wal_checkpoint(TRUNCATE);")
        let before = fingerprint(url), copyBefore = fingerprint(copy)
        Thread.sleep(forTimeInterval: 1.1)
        cat = try TapeCatalog(url: url)
        XCTAssertFalse(try cat!.hasPathsToMerge())
        _ = try cat!.tapes(); _ = try cat!.files(onTape: "T1")
        cat = nil
        XCTAssertEqual(fingerprint(url), before)
        XCTAssertEqual(fingerprint(copy), copyBefore)
    }

    /// M2. The copy's name is a link (to a place nothing can be written): the link is replaced by a
    /// real, verified copy; a folder there stops the merge and nothing changes.
    func testM2TheCopysNameIsALinkOrAFolder() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        let copy = URL(fileURLWithPath: url.path + ".before-nfc")
        try FileManager.default.createSymbolicLink(atPath: copy.path, withDestinationPath: "/var/empty/nowhere.sqlite")
        let cat = try TapeCatalog(url: url)
        XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 3)
        var st = stat()
        XCTAssertEqual(lstat(copy.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG, "a plain file now, not the link")
        XCTAssertTrue(TapeCatalog.isValidCopy(copy, files: 6))

        let url2 = root.appendingPathComponent("second.sqlite")
        oldCatalogue(url2)
        try FileManager.default.createDirectory(atPath: url2.path + ".before-nfc", withIntermediateDirectories: true)
        let cat2 = try TapeCatalog(url: url2)
        XCTAssertThrowsError(try cat2.mergeDecomposedPaths()) { XCTAssertTrue("\($0)".contains("not copied"), "\($0)") }
        XCTAssertEqual(scalar(url2, "SELECT count(*) FROM files WHERE path LIKE '%' || char(768) || '%'"), "3", "nothing merged without a copy")
        XCTAssertTrue(try cat2.hasPathsToMerge(), "tried again at the next opening")
        XCTAssertEqual(temporaries(beside: URL(fileURLWithPath: url2.path + ".before-nfc")), [])
    }

    /// M3. An empty or partial file at the copy's name (a copy cut short) is not a copy: replaced. A
    /// stale temporary (of a process that has ended) is removed first.
    func testM3AnEmptyOrPartialCopyIsReplaced() throws {
        for junk in [Data(), Data("SQLite format 3\u{0}".utf8) + Data(repeating: 0, count: 100)] {
            let url = root.appendingPathComponent("\(UUID().uuidString).sqlite")
            oldCatalogue(url)
            try junk.write(to: URL(fileURLWithPath: url.path + ".before-nfc"))
            let stale = URL(fileURLWithPath: url.path + ".before-nfc.\(try endedProcess())-1.partial")
            try Data("stale".utf8).write(to: stale)
            let cat = try TapeCatalog(url: url)
            XCTAssertFalse(TapeCatalog.isValidCopy(cat.beforeNFCURL))
            let m = try cat.mergeDecomposedPaths()
            XCTAssertEqual(m.rows, 3)
            XCTAssertEqual(m.copy, cat.beforeNFCURL, "the invalid file is replaced, not kept as the first copy")
            XCTAssertTrue(TapeCatalog.isValidCopy(cat.beforeNFCURL, files: 6))
            XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
            XCTAssertEqual(temporaries(beside: cat.beforeNFCURL), [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: cat.latestBeforeNFCURL.path))
        }
    }

    /// A valid first copy is kept for good: a later merge writes its own copy beside it.
    func testAValidFirstCopyIsKept() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        let cat = try TapeCatalog(url: url)
        try cat.copy(to: cat.beforeNFCURL)
        sql(cat.beforeNFCURL, "INSERT INTO tapes(name, generation, capacity, origin, location, updated) VALUES('MARK', 8, 0, 'canister', '', 1);")
        let m = try cat.mergeDecomposedPaths()
        XCTAssertEqual(m.copy, cat.latestBeforeNFCURL)
        XCTAssertEqual(scalar(cat.beforeNFCURL, "SELECT count(*) FROM tapes WHERE name='MARK'"), "1", "the first copy untouched")
        XCTAssertTrue(TapeCatalog.isValidCopy(cat.latestBeforeNFCURL, files: 6))
    }

    /// M4. A failure inside the merge (the disk full, say) leaves every row as it was and the work
    /// noted; once the cause is gone the merge completes.
    func testM4AFailureInsideTheMergeChangesNothing() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url, extra: "CREATE TRIGGER full BEFORE INSERT ON files BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END;")
        let rows = "SELECT group_concat(hex(path) || ':' || size, ';') FROM (SELECT * FROM files ORDER BY path)"
        let before = scalar(url, rows)
        let cat = try TapeCatalog(url: url)
        XCTAssertThrowsError(try cat.mergeDecomposedPaths()) { XCTAssertTrue("\($0)".contains("disk is full"), "\($0)") }
        XCTAssertEqual(scalar(url, rows), before)
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "\(TapeCatalog.schemaVersion)")
        XCTAssertTrue(try cat.hasPathsToMerge())
        sql(url, "DROP TRIGGER full;")
        XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 3)
        XCTAssertEqual(try cat.files(onTape: "T1").count, 4)
    }

    /// M5. AlphaReplica 0.2.8 writes a decomposed path after the merge: it is noted by the triggers
    /// (which 0.2.8 runs without knowing), found again cheaply and merged; 0.3 writing the same file
    /// later keeps one row.
    func testM5RowsAnOlderAppAddsLaterAreMergedToo() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        var cat: TapeCatalog? = try TapeCatalog(url: url)
        try cat!.mergeDecomposedPaths()
        cat = nil
        olderAppWrites(url, tape: "T2", path: "E\u{0301}te\u{0301}/a.mov")
        cat = try TapeCatalog(url: url)
        XCTAssertTrue(try cat!.hasPathsToMerge(), "found at the next opening")
        let m = try cat!.mergeDecomposedPaths()
        XCTAssertEqual(m.rows, 1)
        XCTAssertEqual(m.copy, cat!.latestBeforeNFCURL, "a copy before this merge too, the first one kept")
        XCTAssertNil(try cat!.tape("T2")?.formatted, "0.2.8 records no format date")
        try cat!.addFiles([row("T2", "\u{00C9}t\u{00E9}/a.mov", size: 500, xxh128: String(repeating: "d", count: 32))])
        XCTAssertEqual(try cat!.files(onTape: "T2").count, 1)
        XCTAssertEqual(try cat!.tape("T2")?.used, 500)
        XCTAssertFalse(try cat!.hasPathsToMerge())
    }

    /// A catalogue of a build before this one (schema 2, already NFC) still gets every row looked at
    /// once: 0.2.8 may have added decomposed rows to it while nothing watched.
    func testASchema2CatalogueIsLookedAtOnce() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        sql(url, "PRAGMA user_version = 2;")
        let cat = try TapeCatalog(url: url)
        XCTAssertTrue(try cat.hasPathsToMerge())
        XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 3)
    }

    /// AlphaReplica's own writes are NFC: what the triggers note of them is forgotten in the same
    /// transaction, so nothing waits to be merged (and no copy is taken).
    func testOwnWritesLeaveNothingToMerge() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        XCTAssertFalse(try cat.hasPathsToMerge(), "a new catalogue")
        try cat.addFiles([row("T1", "\(nfd)/a.mov"), row("T1", "\(nfc)/b.mov"), row("T1", "Ünïcödé/c.mov")])
        try cat.recordIndex("T2", rows: [row("T2", "\(nfd)/x.mov")], generation: 8, capacity: 0)
        try cat.addFiles([row("T3", "Été/a.mov")], mode: .keepKnown)
        XCTAssertFalse(try cat.hasPathsToMerge())
        XCTAssertEqual(scalar(cat.url, "SELECT count(*) FROM nfc_pending"), "0")
        XCTAssertEqual(try cat.mergeDecomposedPaths(), .init(rows: 0, copy: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cat.beforeNFCURL.path))
    }

    /// T1. A large old catalogue opens at once (the merge, apart, is the slow part).
    func testT1ALargeOldCatalogueOpensAtOnce() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        sql(url, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL);
        CREATE TABLE files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL, xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
        CREATE INDEX files_name ON files(path COLLATE NOCASE);
        WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<200000)
        INSERT INTO files SELECT 'T' || (x % 40), CASE WHEN x % 5 = 0 THEN 'Film/Sce' || char(768) || 'ne ' || x || '/MASTER/reel.mov' ELSE 'Film/Scene ' || x || '/MASTER/reel.mov' END, x, 5, '00000000000000aa', NULL FROM c;
        INSERT INTO files SELECT tape, replace(path, 'e' || char(768), char(232)), size, 9, NULL, 'cccccccccccccccccccccccccccccccc' FROM files WHERE path LIKE '%' || char(768) || '%' AND size % 4 = 0;
        PRAGMA wal_checkpoint(TRUNCATE);
        """)
        let t0 = Date()
        let cat = try TapeCatalog(url: url, openTimeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5, "no row is read at the opening")
        XCTAssertTrue(try cat.hasPathsToMerge())
        let m = try cat.mergeDecomposedPaths()
        XCTAssertEqual(m.rows, 40_000)
        XCTAssertEqual(scalar(url, "SELECT count(*) FROM files"), "200000", "the 10,000 files catalogued twice are one row each")
        let t1 = Date()
        _ = try TapeCatalog(url: url, openTimeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.5)
    }

    // MARK: F5: the cleaner (K1)

    func tree(_ mp: URL) -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: mp.path)) ?? []).sorted() }

    /// K1. Only AlphaReplica's own empty leftovers go; one thing of anybody else's among them and
    /// nothing at all is removed; a link is never followed, the mount point itself included.
    func testK1TheCleaner() throws {
        let fm = FileManager.default
        var mp = root.appendingPathComponent("a/LTFS_0")
        try fm.createDirectory(at: mp.appendingPathComponent("U/MASTER/deep"), withIntermediateDirectories: true)
        try Data().write(to: mp.appendingPathComponent("U/MASTER/r.mov.replica-partial"))
        try Data([1, 2]).write(to: mp.appendingPathComponent("U/.DS_Store"))
        XCTAssertNil(LTFSDriver.clearBareMountPoint(mp))
        XCTAssertEqual(tree(mp), [])

        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside.appendingPathComponent("keep"), withIntermediateDirectories: true)
        try Data([9]).write(to: outside.appendingPathComponent("keep/file.bin"))
        let foreign: [(URL) throws -> Void] = [
            { try Data().write(to: $0.appendingPathComponent("U/empty-user-file")) },
            { try Data([1]).write(to: $0.appendingPathComponent("U/x.mov.replica-partial")) },
            { try fm.createSymbolicLink(atPath: $0.appendingPathComponent("U/link").path, withDestinationPath: outside.path) },
            { try Data().write(to: $0.appendingPathComponent("U/.hidden")) },
            { XCTAssertEqual(mkfifo($0.appendingPathComponent("U/fifo").path, 0o644), 0) },
        ]
        for (i, make) in foreign.enumerated() {
            mp = root.appendingPathComponent("b\(i)/LTFS_0")
            try fm.createDirectory(at: mp.appendingPathComponent("U/MASTER"), withIntermediateDirectories: true)
            try fm.createDirectory(at: mp.appendingPathComponent("V/empty"), withIntermediateDirectories: true)
            try Data().write(to: mp.appendingPathComponent("U/MASTER/r.mov.replica-partial"))
            try make(mp)
            let before = tree(mp)
            let message = LTFSDriver.clearBareMountPoint(mp)
            XCTAssertNotNil(message, "case \(i)")
            XCTAssertTrue(message?.contains("Nothing was deleted") == true, "case \(i): \(message ?? "")")
            XCTAssertEqual(tree(mp), before, "case \(i): untouched")
            XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("keep/file.bin").path))
        }

        // The mount point is itself a link to a folder elsewhere: never followed, nothing removed there.
        let target = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: target.appendingPathComponent("empty-folder"), withIntermediateDirectories: true)
        try Data([1]).write(to: target.appendingPathComponent(".DS_Store"))
        mp = root.appendingPathComponent("c/LTFS_0")
        try fm.createDirectory(at: mp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: mp.path, withDestinationPath: target.path)
        let said = LTFSDriver.clearBareMountPoint(mp)
        XCTAssertTrue(said?.contains("symbolic link") == true, said ?? "nil")
        XCTAssertEqual(tree(target), [".DS_Store", "empty-folder"])
        XCTAssertEqual(LTFSDriver.deviceState(mp), .link)
    }

    /// A link at a drive's mount point: the mount is refused, ltfs is not started, the link's target untouched.
    func testNothingIsMountedThroughALink() throws {
        let fm = FileManager.default
        let marker = root.appendingPathComponent("ltfs-ran")
        let tool = root.appendingPathComponent("ltfs")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let drv = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        drv.processList = { "" }
        let target = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data([1]).write(to: target.appendingPathComponent(".DS_Store"))
        try fm.createDirectory(at: root.appendingPathComponent("Mounts"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: drv.mountPoint("0").path, withDestinationPath: target.path)
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 5)) { XCTAssertTrue("\($0)".contains("symbolic link"), "\($0)") }
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent(".DS_Store").path))
    }

    // MARK: F1: mounted is never decided by statfs alone (K2)

    /// A driver whose tape is mounted for writing at a real folder (what a session sees through the
    /// mount), with `umount` a script that leaves a marker and exits with `umountStatus`.
    func rig(umountStatus: Int32 = 0, ltfsListed: @escaping (URL) -> Bool) throws -> (LTFSDriver, URL, URL, Box) {
        let fm = FileManager.default
        let d = root.appendingPathComponent("drv-\(UUID().uuidString)")
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        let marker = d.appendingPathComponent("umount-ran")
        let umount = d.appendingPathComponent("umount")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit \(umountStatus)\n".write(to: umount, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: umount.path)
        let drv = LTFSDriver(ltfs: URL(fileURLWithPath: "/usr/bin/true"), mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        drv.umountTool = umount
        drv.ltfsExitTimeout = 0.3
        let mp = d.appendingPathComponent("Mounts/LTFS_0")
        try fm.createDirectory(at: mp.appendingPathComponent("Film/MASTER"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 5000).write(to: mp.appendingPathComponent("Film/MASTER/reel.mov"))
        let box = Box()
        // Once umount has run, nothing is mounted any more.
        drv.mountStateOverride = { _ in fm.fileExists(atPath: marker.path) && umountStatus == 0 ? nil : box.statfs }
        drv.deviceStateOverride = { _ in fm.fileExists(atPath: marker.path) && umountStatus == 0 ? .folder : box.device }
        drv.processList = { ltfsListed(marker) ? "  4242 /x/ltfs \(mp.path) -o devname=0 -o sync_type=time@30 -f\n" : "" }
        drv.parentOf = { _ in getpid() }
        return (drv, mp, marker, box)
    }
    final class Box { var statfs: Bool? = false; var device: LTFSDriver.DeviceState = .mounted }

    /// K2. The drive stops answering statfs while the tape is still mounted: its device says mounted,
    /// so umount runs; the claim ends only once ltfs is gone.
    func testK2UnmountWhenStatfsFailsButTheDeviceSaysMounted() throws {
        let fm = FileManager.default
        let (drv, mp, marker, box) = try rig { !FileManager.default.fileExists(atPath: $0.path) }
        _ = try drv.mount(drive: "0", readOnly: false)
        XCTAssertTrue(drv.locks.isClaimed("0"))
        box.statfs = nil                                  // LTFS fails statfs; the mount is there
        XCTAssertNotNil(drv.mountSign("0"))
        XCTAssertNil(drv.bareMountPointProblem(drive: "0"), "the tape's files are never taken for the Mac's disk")
        try drv.unmount(drive: "0")
        XCTAssertTrue(fm.fileExists(atPath: marker.path), "umount ran")
        XCTAssertFalse(drv.locks.isClaimed("0"))
        _ = mp
    }

    /// K2. statfs fails, the folder's device looks like its parent's, but an ltfs still runs for the
    /// mount point: the drive is kept, and nothing in the folder is cleaned or reported as on the
    /// Mac's disk — not even an item's empty tree.
    func testK2AnLTFSStillRunningKeepsTheDrive() throws {
        let fm = FileManager.default
        let (drv, mp, marker, box) = try rig { _ in true }
        _ = try drv.mount(drive: "0", readOnly: false)
        box.statfs = nil; box.device = .folder
        XCTAssertThrowsError(try drv.unmount(drive: "0")) { XCTAssertTrue("\($0)".contains("still runs"), "\($0)") }
        XCTAssertFalse(fm.fileExists(atPath: marker.path), "nothing to umount: only ltfs to wait for")
        XCTAssertTrue(drv.locks.isClaimed("0"), "the drive is kept")
        XCTAssertNil(drv.bareMountPointProblem(drive: "0"))
        try fm.removeItem(at: mp.appendingPathComponent("Film/MASTER/reel.mov"))
        try Data().write(to: mp.appendingPathComponent("Film/MASTER/reel.mov.replica-partial"))
        XCTAssertNil(drv.bareMountPointProblem(drive: "0"))
        XCTAssertEqual(tree(mp), ["Film", "Film/MASTER", "Film/MASTER/reel.mov.replica-partial"], "nothing removed")
    }

    /// K2. umount fails while the device says mounted: the error is said and the drive kept.
    func testK2AFailedUmountKeepsTheDrive() throws {
        let (drv, mp, marker, box) = try rig(umountStatus: 1) { _ in false }
        _ = try drv.mount(drive: "0", readOnly: false)
        box.statfs = nil
        XCTAssertThrowsError(try drv.unmount(drive: "0")) { XCTAssertTrue("\($0)".contains("could not be unmounted"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(drv.locks.isClaimed("0"))
        XCTAssertNil(drv.bareMountPointProblem(drive: "0"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("Film/MASTER/reel.mov").path))
    }

    /// A mount statfs does not see but the device does is never mounted over (nor cleaned first).
    func testNothingIsMountedOverAMountLTFSDoesNotAnswerFor() throws {
        let (drv, mp, _, box) = try rig { _ in false }
        box.statfs = nil
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 5)) { XCTAssertTrue("\($0)".contains("still holds a mount"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("Film/MASTER/reel.mov").path))
        XCTAssertFalse(drv.locks.isClaimed("0"))
    }

    /// What `lstat` alone tells of a mount point.
    func testDeviceStates() throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("plain")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(LTFSDriver.deviceState(folder), .folder)
        XCTAssertEqual(LTFSDriver.deviceState(root.appendingPathComponent("absent")), .absent)
        try Data().write(to: root.appendingPathComponent("file"))
        XCTAssertEqual(LTFSDriver.deviceState(root.appendingPathComponent("file")), .notAFolder)
        // /dev is a volume of its own, mounted on the startup disk's folder.
        XCTAssertEqual(LTFSDriver.deviceState(URL(fileURLWithPath: "/dev")), .mounted)
    }
}
