import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine

/// The second review of SPEC § 3.8 steps 1–3 (2026-12-07): a mount check that fails once, bytes on
/// the Mac's disk, the catalogue's Unicode migration, the drive list, the scheduler, rows and formats
/// kept for later, and the smaller points. Several tests are the reviewer's scenarios.
final class TapeReview2Tests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-review2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let e = FileManager.default.enumerator(atPath: root.path) {
            while let p = e.nextObject() as? String { chmod(root.appendingPathComponent(p).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    var library: URL { root.appendingPathComponent("library") }
    var smallBuffers: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }

    func row(_ tape: String, _ path: String, size: UInt64 = 10, modified: Date? = nil, xxh64: String? = nil, xxh128: String? = nil) -> TapeCatalog.FileRow {
        TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: modified, xxh64: xxh64, xxh128: xxh128)
    }

    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite")) }

    func source(_ name: String, files: Int, size: Int = 40_000) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(size + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 5)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func session(_ d: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: d, catalog: cat); s.holdFullSpeed = false; s.mountRetryPause = 0.01; return s
    }

    /// A simulated drive whose mount check fails `failures` times in a row from the first chunk of the
    /// first file written (as a statfs on LTFS may fail once: it is a live drive operation), then
    /// answers as the library does.
    final class FlakyMount: TapeDriver {
        let inner: FolderTapeDriver
        let failures: Int
        private let state = Locked((armed: true, left: 0, failed: 0))
        var failedChecks: Int { state.value.failed }
        init(_ inner: FolderTapeDriver, failures: Int) { self.inner = inner; self.failures = failures }
        var name: String { inner.name }
        func drives() throws -> [TapeDrive] { try inner.drives() }
        func tapeInfo(in drive: String) throws -> TapeInfo? { try inner.tapeInfo(in: drive) }
        func format(drive: String, _ format: TapeFormat) throws { try inner.format(drive: drive, format) }
        func mount(drive: String, readOnly: Bool) throws -> URL { try inner.mount(drive: drive, readOnly: readOnly) }
        func unmount(drive: String) throws { try inner.unmount(drive: drive) }
        func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {
            var fail = false
            state.mutate { if $0.left > 0 { $0.left -= 1; $0.failed += 1; fail = true } }
            if fail { throw TapeError.mountGone(drive, tape, "LTFS is not mounted there any more") }
            try inner.verifyMount(drive: drive, root: root, tape: tape, writable: writable)
        }
        func preflight() -> [PreflightCheck] { [] }
        func claim(drive: String) throws { try inner.claim(drive: drive) }
        func release(drive: String) { inner.release(drive: drive) }
        func copyHooks(for drives: [String]) -> CopyTestHooks? {
            var h = CopyTestHooks()
            h.beforeChunk = { [state, failures] _, _ in state.mutate { if $0.armed { $0.armed = false; $0.left = failures } } }
            return h
        }
    }

    func twoItems() throws -> [TapeSession.Unit] {
        [TapeSession.Unit(name: "A", source: try source("A", files: 2), pathOnTape: "A", bytes: 80_001),
         TapeSession.Unit(name: "B", source: try source("B", files: 2), pathOnTape: "B", bytes: 80_001)]
    }

    // MARK: N1. a mount check that fails stops the session

    /// The reviewer's scenario: the check while A is written fails, the next per-item check says
    /// fine. The session stops with the mount's own reason: B is not written (no folder, no
    /// `.replica-partial` on tape), A does not fail with a message about the source, no tape index.
    func testAMountCheckThatFailsStopsTheSession() throws {
        let cat = try catalogue()
        let inner = FolderTapeDriver(library: library)
        inner.load(nil)
        let d = FlakyMount(inner, failures: 3)   // every try of one check
        let r = try session(d, cat).write(units: try twoItems(), to: "ARCLTO8_401", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertNotNil(r.stopped)
        XCTAssertTrue(r.stopped?.contains("no longer mounted") == true, r.stopped ?? "")
        XCTAssertTrue(r.sealedUnits.isEmpty)
        XCTAssertEqual(Set(r.failedUnits.map(\.unit)), ["A", "B"])
        for f in r.failedUnits {
            XCTAssertTrue(f.why.contains("no longer mounted"), "\(f.unit): \(f.why)")
            XCTAssertFalse(f.why.contains("from the source"), "\(f.unit): \(f.why)")
        }
        let tape = library.appendingPathComponent("ARCLTO8_401")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.appendingPathComponent("B").path), "B was not written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.appendingPathComponent("AlphaReplica").path), "no index written")
        XCTAssertEqual(try cat.tape("ARCLTO8_401")?.fileCount, 0)
    }

    /// One failed check is tried again at once: a check that fails once and then answers does not stop
    /// a session (statfs on LTFS is a drive operation that may fail once).
    func testOneFailedCheckIsTriedAgain() throws {
        let cat = try catalogue()
        let inner = FolderTapeDriver(library: library)
        inner.load(nil)
        let d = FlakyMount(inner, failures: 1)
        let r = try session(d, cat).write(units: try twoItems(), to: "ARCLTO8_402", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertEqual(d.failedChecks, 1)
        XCTAssertNil(r.stopped)
        XCTAssertEqual(r.sealedUnits.sorted(), ["A", "B"])
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
    }

    // MARK: bytes on the Mac's disk after a vanished mount

    func ltfsDriver(_ d: URL, marker: URL) throws -> LTFSDriver {
        let tool = d.appendingPathComponent("ltfs")
        try "#!/bin/sh\ntouch '\(marker.path)'\necho '103 LTFS12016E No medium present.'\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
    }

    /// Bytes a write left in the bare mount point: the mount is refused and says what is there; nothing
    /// is deleted, and ltfs is not started.
    func testNothingIsMountedOverFilesLeftInTheMountPoint() throws {
        let marker = root.appendingPathComponent("ltfs-ran")
        let drv = try ltfsDriver(root, marker: marker)
        let mp = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp.appendingPathComponent("A/MASTER"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 300_000).write(to: mp.appendingPathComponent("A/MASTER/reel0.mov.replica-partial"))
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 10)) { e in
            XCTAssertTrue("\(e)".contains("A/MASTER/reel0.mov.replica-partial"), "\(e)")
            XCTAssertTrue("\(e)".contains("Nothing was deleted"), "\(e)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "ltfs was not started")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("A/MASTER/reel0.mov.replica-partial").path))
        XCTAssertNotNil(drv.bareMountPointProblem(drive: "0"))
        XCTAssertFalse(drv.locks.isClaimed("0"), "the claim is given back")
    }

    /// AlphaReplica's own empty leftovers (folders, empty `.replica-partial`, Finder's .DS_Store) are
    /// removed and the mount goes on; a user file among them stops it.
    func testOwnEmptyLeftoversAreRemoved() throws {
        let mp = root.appendingPathComponent("LTFS_1")
        try FileManager.default.createDirectory(at: mp.appendingPathComponent("B/MASTER"), withIntermediateDirectories: true)
        try Data().write(to: mp.appendingPathComponent("B/MASTER/reel0.mov.replica-partial"))
        try Data([1]).write(to: mp.appendingPathComponent(".DS_Store"))
        XCTAssertNil(LTFSDriver.clearBareMountPoint(mp))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mp.path), [])

        try FileManager.default.createDirectory(at: mp.appendingPathComponent("C"), withIntermediateDirectories: true)
        try Data().write(to: mp.appendingPathComponent("C/notes.txt"))
        XCTAssertNotNil(LTFSDriver.clearBareMountPoint(mp))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("C/notes.txt").path), "an empty file of somebody's is kept")
        XCTAssertNil(LTFSDriver.clearBareMountPoint(root.appendingPathComponent("absent")))

        // Through the driver: the mount goes on to ltfs once only own leftovers were there.
        let marker = root.appendingPathComponent("ltfs-ran")
        let drv = try ltfsDriver(root, marker: marker)
        let mp0 = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp0.appendingPathComponent("D"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 10)) { XCTAssertTrue("\($0)".contains("LTFS12016E"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "ltfs ran")
    }

    /// The quick check never takes a bare folder for the tape: its device is its parent's.
    func testQuickCheckSeesABareMountPoint() throws {
        let drv = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        let mp = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true)
        try drv.claim(drive: "0")
        defer { drv.release(drive: "0") }
        XCTAssertThrowsError(try drv.verifyMountQuickly(drive: "0", root: mp, tape: "ARCLTO8_403")) {
            XCTAssertTrue("\($0)".contains("not mounted there"), "\($0)")
        }
        drv.release(drive: "0")
        XCTAssertThrowsError(try drv.verifyMountQuickly(drive: "0", root: mp, tape: "ARCLTO8_403")) {
            XCTAssertTrue("\($0)".contains("no longer holds the drive"), "\($0)")
        }
        try drv.claim(drive: "0")
    }

    // MARK: smaller points

    /// The forms LTFS 2.4's mkltfs and ltfsck accept (their getopt_long tables), as `ps` prints them.
    func testBusyDrivesReadMkltfsAndLtfsckAsTheyParse() {
        let ps = """
          201 /opt/vendor/bin/ltfsck 1
          202 /opt/vendor/bin/ltfsck -f 0
          203 /usr/local/bin/mkltfs --device 2 --volume-name=TEST_01
          204 /usr/local/bin/mkltfs -fd 3
          205 /usr/local/bin/mkltfs --device=4
          206 /usr/local/bin/mkltfs -d 5
          207 /usr/local/bin/mkltfs -d6
          208 /opt/vendor/bin/ltfsck -g 3 7
          209 /Applications/AlphaReplica.app/Contents/Helpers/LTFS/bin/ltfsck --config=/Users/x/Library/Application Support/AlphaReplica/LTFS/ltfs.conf 8
          210 ltfsck -o capture_index 9
          211 /usr/bin/grep ltfsck
          212 /usr/bin/grep mkltfs -d 10
        """
        let b = LTFSDriver.busyDrives(processList: ps)
        XCTAssertEqual(b.keys.sorted(), ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"])
        XCTAssertEqual(b["2"]?.tape, "TEST_01")
        XCTAssertEqual(b["8"]?.owner, "AlphaReplica")
        XCTAssertEqual(b["1"]?.pid, 201)
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "ltfsck", ["-g", "3"]), nil, "a generation is not a drive")
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "ltfsck", ["--traverse", "forward", "1"]), "1")
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "mkltfs", ["--config=/x", "--volume-name=TEST_01"]), nil)
    }

    /// A mount is a leftover when its ltfs was started by this process or by one that is gone
    /// (launchd adopted it); never when another living process started it.
    func testWhoOwnsAnLTFSMount() {
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 1, me: 400), .leftover)
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 400, me: 400), .leftover)
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 450, me: 400), .otherProcess(450))
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: nil, parent: nil, me: 400), .unknown)
        XCTAssertEqual(LTFSDriver.parentPID(getpid()), getppid())
        XCTAssertNil(LTFSDriver.parentPID(Int32.max))
    }

    /// A tape LTFS mounted read-only gets its own reason.
    func testReadOnlyReasons() {
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14019I Medium is write protected. Mounting read-only.")?.contains("write-protected") == true)
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14074I Data partition has no space to write index.")?.contains("full") == true)
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14078I Medium is Read-Only in this device.")?.contains("only reads") == true)
        XCTAssertNil(LTFSDriver.readOnlyReason(log: "LTFS11031I Volume mounted successfully."))
    }

    // MARK: N2. paths stored decomposed before 0.3

    /// A catalogue of the previous build (schema 0) holding rows written decomposed, as LTFS and
    /// Canister's folders list names, inserted directly.
    func oldCatalogue(_ rows: [TapeCatalog.FileRow]) throws -> URL {
        let url = root.appendingPathComponent("tapes.sqlite")
        do { let c = try TapeCatalog(url: url); try c.upsertTape("ARCLTO8_410", generation: 8, capacity: 0, origin: "canister") }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for r in rows {
            var st: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO files(tape, path, size, mtime, xxh64, xxh128) VALUES(?,?,?,?,?,?)", -1, &st, nil), SQLITE_OK)
            let tr = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(st, 1, r.tape, -1, tr); sqlite3_bind_text(st, 2, r.path, -1, tr)
            sqlite3_bind_int64(st, 3, Int64(r.size))
            if let m = r.modified { sqlite3_bind_double(st, 4, m.timeIntervalSince1970) } else { sqlite3_bind_null(st, 4) }
            if let h = r.xxh64 { sqlite3_bind_text(st, 5, h, -1, tr) } else { sqlite3_bind_null(st, 5) }
            if let h = r.xxh128 { sqlite3_bind_text(st, 6, h, -1, tr) } else { sqlite3_bind_null(st, 6) }
            XCTAssertEqual(sqlite3_step(st), SQLITE_DONE)
            sqlite3_finalize(st)
        }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 0", nil, nil, nil), SQLITE_OK)
        return url
    }

    func userVersion(_ url: URL) -> Int32 {
        var db: OpaquePointer?; sqlite3_open(url.path, &db); defer { sqlite3_close(db) }
        var st: OpaquePointer?; sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &st, nil); defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_int(st, 0) : -1
    }

    /// One file catalogued under both forms (an import read it decomposed, a session wrote it
    /// composed): one row, with the best of both; a row only decomposed takes the composed path;
    /// the file as it was is copied once beside it.
    func testDecomposedRowsAreMergedOnceAtOpen() throws {
        let nfd = "Sce\u{0300}ne", nfc = "Sc\u{00E8}ne"
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        let url = try oldCatalogue([
            row("ARCLTO8_410", "\(nfd)/a.mov", size: 1000, modified: t0, xxh64: "00000000000000aa"),
            row("ARCLTO8_410", "\(nfc)/a.mov", size: 1000, modified: t0, xxh64: "00000000000000aa", xxh128: "0000000000000000000000000000bbbb"),
            row("ARCLTO8_410", "\(nfd)/b.mov", size: 2000, modified: t0, xxh64: nil, xxh128: "0000000000000000000000000000cccc"),
            row("ARCLTO8_410", "\(nfc)/b.mov", size: 2000, modified: t0.addingTimeInterval(60), xxh64: "00000000000000dd"),
            row("ARCLTO8_410", "\(nfd)/c.mov", size: 3000, modified: nil),
            row("ARCLTO8_410", "Plain/d.mov", size: 4000, modified: t0),
        ])
        let cat = try TapeCatalog(url: url)
        XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 3)
        let rows = try cat.files(onTape: "ARCLTO8_410")
        XCTAssertEqual(rows.map(\.path), ["Plain/d.mov", "\(nfc)/a.mov", "\(nfc)/b.mov", "\(nfc)/c.mov"])
        let a = rows.first { $0.path == "\(nfc)/a.mov" }, b = rows.first { $0.path == "\(nfc)/b.mov" }
        XCTAssertEqual(a?.xxh128, "0000000000000000000000000000bbbb", "the row with the xxh128 wins")
        XCTAssertEqual(b?.xxh128, "0000000000000000000000000000cccc", "hashes present over absent")
        XCTAssertEqual(b?.xxh64, "00000000000000dd", "what the winner lacks comes from the other (same size)")
        XCTAssertEqual(try cat.tape("ARCLTO8_410")?.used, 10_000, "each file counted once")
        XCTAssertEqual(try cat.tape("ARCLTO8_410")?.fileCount, 4)
        XCTAssertEqual(userVersion(url), TapeCatalog.schemaVersion)

        // The copy of the file before: the decomposed rows are in it.
        XCTAssertTrue(TapeCatalog.isValidCopy(cat.beforeNFCURL, files: 6))
        var copy: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(cat.beforeNFCURL.path, &copy, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var st: OpaquePointer?
        sqlite3_prepare_v2(copy, "SELECT count(*) FROM files WHERE path LIKE '%' || char(768) || '%'", -1, &st, nil)
        XCTAssertEqual(sqlite3_step(st), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(st, 0), 3)
        sqlite3_finalize(st); sqlite3_close(copy)

        // Opened again: nothing to do, and nothing written (another writer holding the file does not
        // make it wait).
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let start = Date()
        let again = try TapeCatalog(url: url, openTimeout: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.15)
        XCTAssertFalse(try again.hasPathsToMerge())
        sqlite3_exec(other, "COMMIT", nil, nil, nil)
    }

    /// The first copy taken before a merge is kept once it is a valid catalogue; something else at
    /// its name (not a catalogue) is replaced (final review, F2).
    func testTheCopyBeforeNFCIsMadeOnce() throws {
        let url = try oldCatalogue([row("ARCLTO8_410", "Sce\u{0300}ne/a.mov", size: 1)])
        let copy = URL(fileURLWithPath: url.path + ".before-nfc")
        try Data("earlier copy".utf8).write(to: copy)
        let cat = try TapeCatalog(url: url)
        XCTAssertEqual(try cat.mergeDecomposedPaths(), .init(rows: 1, copy: copy))
        XCTAssertTrue(TapeCatalog.isValidCopy(copy, files: 1), "not a catalogue: replaced")
        let first = try Data(contentsOf: copy)
        sql(url, "INSERT INTO files VALUES('ARCLTO8_410', 'Sce' || char(768) || 'ne/b.mov', 1, NULL, NULL, NULL);")
        XCTAssertEqual(try cat.mergeDecomposedPaths(), .init(rows: 1, copy: cat.latestBeforeNFCURL))
        XCTAssertEqual(try Data(contentsOf: copy), first, "the first copy is kept")
    }

    func sql(_ url: URL, _ statement: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    /// A catalogue with nothing decomposed is not copied, and gets the new schema.
    func testNothingDecomposedNoCopy() throws {
        let url = try oldCatalogue([row("ARCLTO8_410", "Plain/a.mov", size: 1)])
        let cat = try TapeCatalog(url: url)
        XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cat.beforeNFCURL.path))
        XCTAssertEqual(userVersion(url), TapeCatalog.schemaVersion)
    }

    // MARK: N4. a drive whose look failed

    /// Drive 0 cannot be read by LTFS; drive 1 is empty: the tape is asked for in drive 1, not
    /// hidden behind a look at drive 0 that fails every time.
    func testADriveWhoseLookFailedDoesNotHideTheInsert() {
        final class HalfBroken: TapeDriver {
            var name = "half"
            func drives() throws -> [TapeDrive] { [] }
            func tapeInfo(in drive: String) throws -> TapeInfo? {
                if drive == "0" { throw TapeError("LTFS could not mount drive 0: LTFS11331E") }
                throw TapeError.noTape(drive)
            }
            func format(drive: String, _ format: TapeFormat) throws {}
            func mount(drive: String, readOnly: Bool) throws -> URL { throw TapeError("no") }
            func unmount(drive: String) throws {}
            func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {}
            func preflight() -> [PreflightCheck] { [] }
        }
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.look(with: HalfBroken())
        XCTAssertNotNil(s.drive("0")?.problem)
        XCTAssertEqual(s.drive("1")?.holds, .empty)
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .insert(drive: "1"))
        // The only drive left is the one LTFS cannot read: it is looked at again, on its schedule.
        let one = TapeDriveScheduler(drives: ["0"])
        one.look(with: HalfBroken())
        XCTAssertEqual(one.decide(tape: "ARCLTO8_117"), .look(drives: ["0"]))
    }

    // MARK: N5. a format kept for later, applied late

    /// The reviewer's scenario: the format of ARCLTO8_420 could not be recorded (the catalogue was
    /// locked) and waits; the catalogue is free again and a session adds the rows of what it sealed;
    /// later the pending batch is applied. The rows stay, and the format date is the format's.
    func testRowsAddedAfterAFormatThatWaitsAreKept() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url, busyTimeout: 0.05)
        try cat.upsertTape("ARCLTO8_420", generation: 8, capacity: 0, origin: "canister")
        try cat.addFiles([row("ARCLTO8_420", "Old/erased.mov")])
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let when = Date(timeIntervalSince1970: 1_796_000_000)
        XCTAssertEqual(try cat.recordFormatSafely("ARCLTO8_420", generation: 8, capacity: 0, erased: "ARCLTO8_420", at: when).count, 1)
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)

        try cat.addFiles([row("ARCLTO8_420", "New/sealed.mov", xxh128: "0000000000000000000000000000eeee")])
        try cat.addPending()
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_420").map(\.path), ["New/sealed.mov"], "the erased file is gone, the sealed one stays")
        XCTAssertEqual(try cat.tape("ARCLTO8_420")?.formatted, when)
    }

    /// Still locked when the rows come: they wait too, after the format, and are added after it.
    func testRowsWaitBehindAFormatThatStillCannotBeRecorded() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url, busyTimeout: 0.05)
        try cat.upsertTape("ARCLTO8_421", generation: 8, capacity: 0, origin: "canister")
        try cat.addFiles([row("ARCLTO8_421", "Old/erased.mov"), row("ARCLTO8_422", "Other/kept.mov")])
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let when = Date(timeIntervalSince1970: 1_796_000_000)
        _ = try cat.recordFormatSafely("ARCLTO8_421", generation: 8, capacity: 0, erased: "ARCLTO8_421", at: when)
        XCTAssertNoThrow(try cat.addFiles([row("ARCLTO8_421", "New/sealed.mov")]), "kept beside the catalogue, behind the format")
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        try cat.addPending()
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_421").map(\.path), ["New/sealed.mov"])
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_422").map(\.path), ["Other/kept.mov"])
        XCTAssertEqual(try cat.tape("ARCLTO8_421")?.formatted, when)
    }

    /// A format kept for later is not applied over a later format recorded meanwhile.
    func testAnOlderPendingFormatDoesNotUndoALaterOne() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url, busyTimeout: 0.05)
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        _ = try cat.recordFormatSafely("ARCLTO8_423", generation: 8, capacity: 0, erased: nil, at: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        let later = Date(timeIntervalSince1970: 1_796_100_000)
        try cat.recordFormat("ARCLTO8_423", generation: 8, capacity: 0, at: later)
        try cat.recordIndex("ARCLTO8_423", rows: [row("ARCLTO8_423", "Film/a.mov")], generation: 8, capacity: 0)
        try cat.addPending()
        XCTAssertEqual(try cat.tape("ARCLTO8_423")?.formatted, later)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_423").count, 1)
    }
}
