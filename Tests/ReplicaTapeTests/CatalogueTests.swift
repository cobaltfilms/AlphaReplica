import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine
import ReplicaHash

/// SPEC § 3.8 step 1: the catalogue shared by the app and the CLI, and the review of Cockpit's importer.
final class CatalogueTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-catalogue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func row(_ tape: String, _ path: String, size: UInt64 = 10, xxh64: String? = nil, xxh128: String? = nil) -> TapeCatalog.FileRow {
        TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: xxh64, xxh128: xxh128)
    }

    func makeFolder(_ name: String, files: Int, seed: Int = 3) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(40_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + seed)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func session(_ driver: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: driver, catalog: cat)
        s.holdFullSpeed = false
        return s
    }

    var smallBuffers: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }

    func exported(_ folder: URL) throws -> [[String: Any]] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("tapes.json"))) as! [[String: Any]]
    }

    // MARK: two writers

    /// Another process (here the sqlite3 tool) holds the catalogue's write lock: a write waits for it
    /// instead of failing at once, as it did when the CLI wrote beside the app.
    func testASecondProcessWaitsInsteadOfFailing() throws {
        let tool = URL(fileURLWithPath: "/usr/bin/sqlite3")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: tool.path), "no sqlite3 tool")
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url)
        try cat.upsertTape("ARCLTO8_117", generation: 8, capacity: 0, origin: "replica")
        let probe = try TapeCatalog(url: url, busyTimeout: 0)
        let p = Process()
        p.executableURL = tool
        p.arguments = [url.path]
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(Data("PRAGMA busy_timeout=10000;\nBEGIN IMMEDIATE;\nINSERT INTO files VALUES('ARCLTO8_117','other/x.mov',5,NULL,NULL,NULL);\n".utf8))
        // Wait until the other process holds the lock.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, (try? probe.addFiles([row("PROBE", "p")])) != nil {
            try? probe.removeTape("PROBE")
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertThrowsError(try probe.addFiles([row("PROBE", "p")]), "the other process holds the write lock")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            input.fileHandleForWriting.write(Data("COMMIT;\n.quit\n".utf8))
        }
        let start = Date()
        XCTAssertNoThrow(try cat.addFiles([row("ARCLTO8_117", "mine/y.mov")]))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.5, "it waited for the other writer")
        p.waitUntilExit()
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_117").map(\.path), ["mine/y.mov", "other/x.mov"])
    }

    /// Two connections (as two processes have) writing at once: every row lands.
    func testTwoWritersAtOnce() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let a = try TapeCatalog(url: url), b = try TapeCatalog(url: url)
        let lock = NSLock()
        var errors: [String] = []
        let rows = (0..<40).map { i in (0..<50).map { row("T\(i % 4)", "batch\(i)/f\($0)") } }
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            let c = i % 2 == 0 ? a : b
            do {
                try c.upsertTape("T\(i % 4)", generation: 8, capacity: 0, origin: "replica")
                try c.addFiles(rows[i])
            } catch { lock.lock(); errors.append("\(error)"); lock.unlock() }
        }
        XCTAssertEqual(errors, [])
        XCTAssertEqual(try a.tapes().reduce(0) { $0 + $1.fileCount }, 2000)
    }

    // MARK: Canister import and origin

    func canisterFolder(tape: String, files: [String], list: String? = nil) throws -> URL {
        let canister = root.appendingPathComponent("Canister-\(UUID().uuidString)")
        for f in files {
            let u = canister.appendingPathComponent("Catalogs/\(tape) (260913)/\(f)")
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: u)
        }
        let lists = canister.appendingPathComponent("Media Hash Lists")
        try FileManager.default.createDirectory(at: lists, withIntermediateDirectories: true)
        if let list { try Data(list.utf8).write(to: lists.appendingPathComponent("Canister Media Hash List - 2026-09-13 at 09.56.11 - 1 folders - \(tape).mhl")) }
        return canister
    }

    /// Canister's catalogue imported again over a tape AlphaReplica appended to: what AlphaReplica
    /// recorded (sizes, both hashes) stays, the tape stays AlphaReplica's, Canister's own weights still fill in.
    func testCanisterImportAgainKeepsSizesAndHashes() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.upsertTape("ARCLTO8_116", generation: 8, capacity: 0, origin: "replica")
        try cat.addFiles([row("ARCLTO8_116", "New/clip.mov", size: 777, xxh64: "1111111111111111", xxh128: String(repeating: "2", count: 32))])
        let list = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.1"><tapeinfo><name>ARCLTO8_116</name></tapeinfo>
        <hash><file>Old/a.mov</file><size>123</size><xxhash64be>00ab12cd34ef5678</xxhash64be></hash>
        </hashlist>
        """
        // Canister never knew New/clip.mov's weight: a stub with no list entry (size 0, no hash).
        let canister = try canisterFolder(tape: "ARCLTO8_116", files: ["Old/a.mov", "New/clip.mov"], list: list)
        let s = try CanisterImport.run(canisterFolder: canister, into: cat)
        XCTAssertEqual(s.tapes, ["ARCLTO8_116"])
        let files = Dictionary(uniqueKeysWithValues: try cat.files(onTape: "ARCLTO8_116").map { ($0.path, $0) })
        XCTAssertEqual(files["New/clip.mov"]?.size, 777)
        XCTAssertEqual(files["New/clip.mov"]?.xxh64, "1111111111111111")
        XCTAssertEqual(files["New/clip.mov"]?.xxh128, String(repeating: "2", count: 32))
        XCTAssertEqual(files["Old/a.mov"]?.size, 123)
        XCTAssertEqual(files["Old/a.mov"]?.xxh64, "00ab12cd34ef5678")
        XCTAssertEqual(try cat.tape("ARCLTO8_116")?.origin, "replica", "an import never turns an AlphaReplica tape back into a Canister one")

        // An import of a size where Canister had none fills it; a later import without it keeps it.
        try cat.addFiles([row("ARCLTO8_116", "Old/b.mov", size: 0)], mode: .keepKnown)
        try cat.addFiles([row("ARCLTO8_116", "Old/b.mov", size: 55, xxh64: "00000000000000aa")], mode: .keepKnown)
        try cat.addFiles([row("ARCLTO8_116", "Old/b.mov", size: 0)], mode: .keepKnown)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_116").first { $0.path == "Old/b.mov" }?.size, 55)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_116").first { $0.path == "Old/b.mov" }?.xxh64, "00000000000000aa")
    }

    /// A Canister catalogue older than AlphaReplica's format of the tape lists files the format destroyed.
    func testCanisterImportSkipsATapeFormattedSince() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.recordFormat("ARCLTO8_116", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_800_000_000))   // 2027
        let s = try CanisterImport.run(canisterFolder: try canisterFolder(tape: "ARCLTO8_116", files: ["Old/a.mov"]), into: cat)
        XCTAssertEqual(s.skipped, ["ARCLTO8_116"])
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_116").isEmpty)
    }

    /// A tape first imported from Canister becomes AlphaReplica's at its first write (before, readers
    /// that skip Canister tapes missed what was appended), and `updated` moves when the session ends.
    func testOriginChangesAtTheFirstWrite() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let lib = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: lib.appendingPathComponent("ARCLTO8_116/Old"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 123).write(to: lib.appendingPathComponent("ARCLTO8_116/Old/a.mov"))
        _ = try CanisterImport.run(canisterFolder: try canisterFolder(tape: "ARCLTO8_116", files: ["Old/a.mov"]), into: cat)
        XCTAssertEqual(try cat.tape("ARCLTO8_116")?.origin, "canister")
        let imported = try XCTUnwrap(cat.tape("ARCLTO8_116")?.updated)

        let driver = FolderTapeDriver(library: lib)
        driver.load("ARCLTO8_116")
        Thread.sleep(forTimeInterval: 0.01)
        let r = try session(driver, cat).write(units: [.init(name: "Film", source: try makeFolder("Film", files: 2), pathOnTape: "Film", bytes: 80_001)],
                                               to: "ARCLTO8_116", drive: "0", generation: 8, formatIfBlank: false, options: smallBuffers)
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
        let t = try XCTUnwrap(cat.tape("ARCLTO8_116"))
        XCTAssertEqual(t.origin, "replica")
        XCTAssertEqual(t.fileCount, 3, "Canister's file and the two written")
        XCTAssertGreaterThan(t.updated, imported)
        XCTAssertNil(t.formatted, "AlphaReplica did not format it")
    }

    // MARK: a tape the catalogue does not know

    /// A non-blank tape with no file in the catalogue (written by another tool): its file list is read
    /// from the tape before the append, with the hashes of the tape's own index where it has them,
    /// and the export describes the whole tape.
    func testUnknownTapeIsIndexedBeforeTheAppendAndExportedWhole() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let lib = root.appendingPathComponent("library")
        let tape = lib.appendingPathComponent("ARCLTO8_300")
        let fm = FileManager.default
        try fm.createDirectory(at: tape.appendingPathComponent("Before/MASTER"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tape.appendingPathComponent("AlphaReplica"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1000).write(to: tape.appendingPathComponent("Before/MASTER/old.mov"))
        try Data(repeating: 8, count: 2000).write(to: tape.appendingPathComponent("Before/notes.txt"))
        try Data(repeating: 9, count: 10).write(to: tape.appendingPathComponent("Before/.DS_Store"))
        let h64 = "0123456789abcdef", h128 = String(repeating: "c", count: 32)
        try Data("""
        {"path":"Before/MASTER/old.mov","size":1000,"tape":"ARCLTO8_300","xxh128":"\(h128)","xxh64":"\(h64)"}
        {"path":"Before/notes.txt","size":1999,"tape":"ARCLTO8_300","xxh64":"ffffffffffffffff"}

        """.utf8).write(to: tape.appendingPathComponent("AlphaReplica/ARCLTO8_300.jsonl"))

        let driver = FolderTapeDriver(library: lib)
        driver.load("ARCLTO8_300")
        var status: [String] = []
        let lock = NSLock()
        let r = try session(driver, cat).write(units: [.init(name: "New", source: try makeFolder("New", files: 2), pathOnTape: "New", bytes: 80_001)],
                                               to: "ARCLTO8_300", drive: "0", generation: 8, formatIfBlank: false, options: smallBuffers) { e in
            if case .status(let s) = e { lock.lock(); status.append(s); lock.unlock() }
        }
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
        // Every file on the tape, hidden ones too (a session archives them), except the tape's own index.
        XCTAssertTrue(status.contains { $0.contains("holds 3 files the catalogue does not know") }, "\(status)")
        let files = Dictionary(uniqueKeysWithValues: try cat.files(onTape: "ARCLTO8_300").map { ($0.path, $0) })
        XCTAssertEqual(Set(files.keys), ["Before/.DS_Store", "Before/MASTER/old.mov", "Before/notes.txt", "New/MASTER/reel0.mov", "New/MASTER/reel1.mov"])
        XCTAssertEqual(files["Before/MASTER/old.mov"]?.xxh64, h64, "hash from the tape's own index")
        XCTAssertEqual(files["Before/MASTER/old.mov"]?.xxh128, h128)
        XCTAssertNil(files["Before/notes.txt"]?.xxh64, "the index's size differs: no hash is taken from it")
        XCTAssertEqual(files["Before/notes.txt"]?.size, 2000)
        XCTAssertNotNil(files["New/MASTER/reel0.mov"]?.xxh128)

        let out = root.appendingPathComponent("Export")
        XCTAssertEqual(try CatalogExport.exportAll(catalog: cat, to: out), 1)
        let lines = try String(contentsOf: out.appendingPathComponent("tapes/ARCLTO8_300.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        let t = try XCTUnwrap(exported(out).first)
        XCTAssertEqual(t["fileCount"] as? Int, 5)
        XCTAssertEqual((t["used"] as? NSNumber)?.uint64Value, 3010 + 40_000 + 40_001)
        // The tape's own index now lists the whole tape too.
        let own = try String(contentsOf: tape.appendingPathComponent("AlphaReplica/ARCLTO8_300.jsonl"), encoding: .utf8)
        XCTAssertEqual(own.split(separator: "\n").count, 5)
    }

    /// A tape the catalogue knows is not listed again (the list of a full LTO tape is long).
    func testKnownTapeIsNotListedAgain() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let lib = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: lib.appendingPathComponent("ARCLTO8_301/Stray"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 5).write(to: lib.appendingPathComponent("ARCLTO8_301/Stray/x.bin"))
        try cat.upsertTape("ARCLTO8_301", generation: 8, capacity: 0, origin: "replica")
        try cat.addFiles([row("ARCLTO8_301", "Known/a.mov")])
        let driver = FolderTapeDriver(library: lib)
        driver.load("ARCLTO8_301")
        let r = try session(driver, cat).write(units: [.init(name: "N", source: try makeFolder("N", files: 1), pathOnTape: "N", bytes: 40_000)],
                                               to: "ARCLTO8_301", drive: "0", generation: 8, formatIfBlank: false, options: smallBuffers)
        XCTAssertTrue(r.isComplete)
        XCTAssertFalse(try cat.files(onTape: "ARCLTO8_301").contains { $0.path == "Stray/x.bin" })
    }

    // MARK: format date

    func testFormatIsRecordedAndExported() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        let when = Date(timeIntervalSince1970: 1_796_000_000)
        try TapeFormatting.format(TapeFormat(name: "ARCLTO8_117", serial: "261207"), drive: "0", driver: driver, catalog: cat,
                                  generation: 8, confirmed: nil, now: when)
        XCTAssertEqual(try cat.tape("ARCLTO8_117")?.formatted, when)
        XCTAssertEqual(try cat.tape("ARCLTO8_117")?.origin, "replica")
        let out = root.appendingPathComponent("Export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertEqual(try exported(out).first?["formatted"] as? String, ISO8601DateFormatter().string(from: when))

        // Erased as another name (as `replica tape format --erase` and the TAPE pane do): the old
        // tape's entries go, the new one carries the new date, and the old .jsonl leaves the export.
        try cat.addFiles([row("ARCLTO8_117", "Film/a.mov")])
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("tapes/ARCLTO8_117.jsonl").path))
        var erase = TapeFormat(name: "ARCLTO8_118", serial: "261207")
        XCTAssertThrowsError(try TapeFormatting.format(erase, drive: "0", driver: driver, catalog: cat, generation: 8, confirmed: nil),
                             "a tape that holds a volume is not formatted unless its name is confirmed")
        erase.erase = true
        try TapeFormatting.format(erase, drive: "0", driver: driver, catalog: cat, generation: 8, confirmed: "ARCLTO8_117", now: when + 60)
        XCTAssertNil(try cat.tape("ARCLTO8_117"))
        XCTAssertEqual(try cat.tape("ARCLTO8_118")?.formatted, when + 60)
        XCTAssertEqual(try driver.loadedTape(in: "0"), "ARCLTO8_118")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.appendingPathComponent("tapes/ARCLTO8_117.jsonl").path), "a stale .jsonl goes")
        XCTAssertEqual(try exported(out).map { $0["name"] as? String }, ["ARCLTO8_118"])

        // Erased under its own name: its old files are gone from the catalogue.
        try cat.addFiles([row("ARCLTO8_118", "x")])
        try TapeFormatting.format(erase, drive: "0", driver: driver, catalog: cat, generation: 8, confirmed: "ARCLTO8_118", now: when + 120)
        XCTAssertEqual(try cat.tape("ARCLTO8_118")?.fileCount, 0)
        XCTAssertEqual(try cat.tape("ARCLTO8_118")?.formatted, when + 120)
    }

    /// A blank tape is never formatted under a name the catalogue lists files for: that is another tape.
    func testFormatRefusesANameAnotherTapeHas() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.upsertTape("ARCLTO8_117", generation: 8, capacity: 0, origin: "canister")
        try cat.addFiles([row("ARCLTO8_117", "Film/a.mov")])
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_117", serial: "261207"), drive: "0", driver: driver,
                                                       catalog: cat, generation: 8, confirmed: nil))
        XCTAssertNil(try driver.loadedTape(in: "0"), "the drive was not touched")
        XCTAssertEqual(try cat.tape("ARCLTO8_117")?.fileCount, 1)
    }

    /// A session that finds a blank tape formats it and records the date.
    func testBlankTapeInASessionRecordsItsFormatDate() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        let before = Date()
        let r = try session(driver, cat).write(units: [.init(name: "F", source: try makeFolder("F", files: 1), pathOnTape: "F", bytes: 40_000)],
                                               to: "ARCLTO8_119", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertTrue(r.isComplete)
        let f = try XCTUnwrap(cat.tape("ARCLTO8_119")?.formatted)
        XCTAssertGreaterThanOrEqual(f.timeIntervalSince1970, before.timeIntervalSince1970.rounded(.down))
        let out = root.appendingPathComponent("Export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertNotNil(try exported(out).first?["formatted"] as? String)
    }

    // MARK: rows kept for later

    /// A unit sealed on tape whose rows the catalogue refuses is reported sealed, with a warning, and
    /// its rows are added at the next chance (the next session or export).
    func testSealedUnitIsKeptWhenTheCatalogueRefusesItsRows() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url)
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        cat.addFilesFailure = CatalogError("database is locked")
        let r = try session(driver, cat).write(units: [.init(name: "F", source: try makeFolder("F", files: 2), pathOnTape: "F", bytes: 80_001)],
                                               to: "ARCLTO8_120", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertEqual(r.sealedUnits, ["F"])
        XCTAssertTrue(r.isComplete)
        XCTAssertEqual(r.warnings.count, 1)
        XCTAssertTrue(r.warnings[0].contains("kept"), r.warnings[0])
        XCTAssertEqual(try cat.tape("ARCLTO8_120")?.fileCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cat.pendingFolder.path).count, 1)

        cat.addFilesFailure = nil
        _ = try CatalogExport.exportAll(catalog: cat, to: root.appendingPathComponent("Export"))
        XCTAssertEqual(try cat.tape("ARCLTO8_120")?.fileCount, 2)
        XCTAssertNotNil(try cat.files(onTape: "ARCLTO8_120").first?.xxh128)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cat.pendingFolder.path).count, 0)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Export/tapes/ARCLTO8_120.jsonl"), encoding: .utf8)
                        .split(separator: "\n").count, 2)
    }

    // MARK: an old catalogue

    /// A tapes.sqlite written before 0.3 (no format date) opens, gains the column, and keeps its rows.
    func testOldCatalogueOpens() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE tapes(name TEXT PRIMARY KEY, generation INTEGER, capacity INTEGER NOT NULL DEFAULT 0,
                origin TEXT NOT NULL, location TEXT NOT NULL DEFAULT '', updated REAL NOT NULL);
            CREATE TABLE files(tape TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL,
                xxh64 TEXT, xxh128 TEXT, PRIMARY KEY(tape, path));
            CREATE INDEX files_name ON files(path COLLATE NOCASE);
            INSERT INTO tapes VALUES('ARCLTO8_100', 8, 12000000000000, 'canister', 'Vault A3', 1790000000);
            INSERT INTO files VALUES('ARCLTO8_100', 'Film/a.mov', 42, NULL, '00000000000000aa', NULL);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let cat = try TapeCatalog(url: url)
        let t = try XCTUnwrap(cat.tape("ARCLTO8_100"))
        XCTAssertNil(t.formatted)
        XCTAssertEqual(t.location, "Vault A3")
        XCTAssertEqual(t.fileCount, 1)
        let out = root.appendingPathComponent("Export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertNil(try exported(out).first?["formatted"], "absent when unknown")
        try cat.recordFormat("ARCLTO8_101", generation: 8, capacity: 0)
        XCTAssertNotNil(try cat.tape("ARCLTO8_101")?.formatted)
        // And it opens again (the column is not added twice).
        XCTAssertNoThrow(try TapeCatalog(url: url))
    }

    // MARK: index jobs (docs/bridge.md § 7b)

    func indexedTape() throws -> (TapeCatalog, URL) {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let tape = root.appendingPathComponent("library/ARCLTO8_090")
        try FileManager.default.createDirectory(at: tape.appendingPathComponent("Film/MASTER"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1000).write(to: tape.appendingPathComponent("Film/MASTER/same.mov"))
        try Data(repeating: 2, count: 3000).write(to: tape.appendingPathComponent("Film/MASTER/grown.mov"))
        try Data(repeating: 3, count: 500).write(to: tape.appendingPathComponent("Film/new.wav"))
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        try cat.recordFormat("ARCLTO8_090", generation: 8, capacity: 0, at: when)
        try cat.addFiles([row("ARCLTO8_090", "Film/MASTER/same.mov", size: 1000, xxh64: "00000000000000aa", xxh128: String(repeating: "a", count: 32)),
                          row("ARCLTO8_090", "Film/MASTER/grown.mov", size: 2000, xxh64: "00000000000000bb"),
                          row("ARCLTO8_090", "Film/gone.mov", size: 10)])
        return (cat, tape)
    }

    /// An index lists the whole tape: what is gone leaves the catalogue, a file of unchanged size
    /// keeps its hashes, the format date stays, the tape becomes AlphaReplica's.
    func testIndexJobRecordsTheTapeWhole() throws {
        let (cat, tape) = try indexedTape()
        var phases: [TapeIndexer.Phase] = []
        let r = try TapeIndexer(root: tape, tape: "ARCLTO8_090").run(hash: false, catalog: cat) { phases.append($0.phase) }
        XCTAssertEqual(r.files, 3)
        XCTAssertEqual(r.bytes, 4500)
        XCTAssertEqual(r.hashed, 0)
        XCTAssertEqual(Set(phases), [.indexing])
        let files = Dictionary(uniqueKeysWithValues: try cat.files(onTape: "ARCLTO8_090").map { ($0.path, $0) })
        XCTAssertEqual(Set(files.keys), ["Film/MASTER/same.mov", "Film/MASTER/grown.mov", "Film/new.wav"])
        XCTAssertEqual(files["Film/MASTER/same.mov"]?.xxh128, String(repeating: "a", count: 32), "size unchanged: hashes kept")
        XCTAssertNil(files["Film/MASTER/grown.mov"]?.xxh64, "size changed: the old hash no longer describes it")
        XCTAssertEqual(files["Film/MASTER/grown.mov"]?.size, 3000)
        let t = try XCTUnwrap(cat.tape("ARCLTO8_090"))
        XCTAssertEqual(t.formatted, Date(timeIntervalSince1970: 1_790_000_000), "the format date is kept, unchanged")
        XCTAssertEqual(t.origin, "replica")
        let out = root.appendingPathComponent("Export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertEqual(try exported(out).first?["formatted"] as? String, "2026-09-21T14:13:20Z", "UTC, with Z")
    }

    func testIndexJobWithHashesReadsEveryFile() throws {
        let (cat, tape) = try indexedTape()
        var phases: Set<TapeIndexer.Phase> = []
        let r = try TapeIndexer(root: tape, tape: "ARCLTO8_090").run(hash: true, catalog: cat) { phases.insert($0.phase) }
        XCTAssertEqual(r.hashed, 3)
        XCTAssertEqual(phases, [.indexing, .hashing])
        for f in try cat.files(onTape: "ARCLTO8_090") {
            let h = try FileHasher.hash(url: tape.appendingPathComponent(f.path), algorithms: [.xxh64, .xxh128])
            XCTAssertEqual(f.xxh64, h[.xxh64], f.path)
            XCTAssertEqual(f.xxh128, h[.xxh128], f.path)
        }
        XCTAssertNotEqual(try cat.files(onTape: "ARCLTO8_090").first { $0.path == "Film/MASTER/same.mov" }?.xxh128,
                          String(repeating: "a", count: 32), "what was read replaces what the catalogue said")
    }

    /// Cancelled while hashing: the list is recorded all the same, with the hashes known; cancelled
    /// before, nothing changes.
    func testIndexJobCancelled() throws {
        let (cat, tape) = try indexedTape()
        let before = try cat.files(onTape: "ARCLTO8_090")
        let early = TapeIndexer(root: tape, tape: "ARCLTO8_090")
        early.cancel()
        XCTAssertThrowsError(try early.run(hash: true, catalog: cat)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_090"), before)

        let ix = TapeIndexer(root: tape, tape: "ARCLTO8_090")
        XCTAssertThrowsError(try ix.run(hash: true, catalog: cat) { if $0.phase == .hashing { ix.cancel() } }) { XCTAssertTrue($0 is CancellationError) }
        let files = try cat.files(onTape: "ARCLTO8_090")
        XCTAssertEqual(files.count, 3)
        XCTAssertFalse(files.contains { $0.path == "Film/gone.mov" })
        XCTAssertEqual(files.first { $0.path == "Film/MASTER/same.mov" }?.xxh128, String(repeating: "a", count: 32))
    }

    // MARK: the loaded tape's room

    func testTapeInfoGivesTheRoomLeft() throws {
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.capacity = { _ in 1_000_000 }
        driver.load(nil)
        try driver.format(drive: "0", name: "ARCLTO8_121", serial: "261207")
        try Data(repeating: 1, count: 300_000).write(to: driver.library.appendingPathComponent("ARCLTO8_121/a.bin"))
        let info = try XCTUnwrap(driver.tapeInfo(in: "0"))
        XCTAssertEqual(info.name, "ARCLTO8_121")
        XCTAssertEqual(info.free, 700_000)
        XCTAssertEqual(info.usableFree, 650_000, "5 % of the tape kept for the LTFS index")
        driver.load(nil)
        XCTAssertNil(try driver.tapeInfo(in: "0"), "a blank tape")
    }
}
