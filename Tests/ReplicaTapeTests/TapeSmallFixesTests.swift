import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine

/// Small findings of a review of the tape code (2026-12-07): a stopped write's `.replica-partial`
/// and how a stopped item is told, two merges of the catalogue at once, the notes a merge reads.
final class TapeSmallFixesTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-small-fixes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    var library: URL { root.appendingPathComponent("library") }

    func source(_ name: String, files: Int, size: Int) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(size + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 3)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func session(_ d: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: d, catalog: cat); s.holdFullSpeed = false; s.mountRetryPause = 0.01; return s
    }

    func tree(_ u: URL) -> [String] {
        (FileManager.default.enumerator(atPath: u.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    // MARK: G1. a stopped write's .replica-partial is not a file of the tape

    /// The reviewer's scenario: a write stopped on a fresh tape leaves `A/MASTER/reel0.mov.replica-partial`
    /// and catalogues nothing; the next session finds a tape the catalogue does not know and reads its
    /// list. The partial is not catalogued: after A is written again the catalogue, `used` and the
    /// export name only files that are on the tape.
    func testAStoppedWritesPartialIsNotCatalogued() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let d = FolderTapeDriver(library: library)
        d.load(nil)
        var o = CopyOptions(); o.bufferSize = 1 << 16
        let a = TapeSession.Unit(name: "A", source: try source("A", files: 1, size: 4 << 20), pathOnTape: "A", bytes: 4 << 20)
        let b = TapeSession.Unit(name: "B", source: try source("B", files: 1, size: 100_000), pathOnTape: "B", bytes: 100_000)

        let first = session(d, cat)
        let r1 = try first.write(units: [a], to: "ARCLTO8_501", drive: "0", generation: 8, formatIfBlank: true, options: o) { e in
            if case .unit(_, .progress(let p)) = e, p.destinationBytes.first ?? 0 > 0 { first.cancel() }
        }
        XCTAssertTrue(r1.sealedUnits.isEmpty)
        // G6. A stopped item says what applies to a tape session: run it again (not "resume the job").
        XCTAssertEqual(r1.failedUnits.map(\.unit), ["A"])
        XCTAssertEqual(r1.failedUnits.first?.why, TapeSession.stoppedWhy)
        XCTAssertFalse(r1.failedUnits.contains { $0.why.contains("resume") }, "\(r1.failedUnits)")
        let tape = library.appendingPathComponent("ARCLTO8_501")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tape.appendingPathComponent("A/MASTER/reel0.mov.replica-partial").path),
                      "the stopped write left its partial: \(tree(tape))")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_501").count, 0)

        // The list alone skips it.
        XCTAssertEqual(try TapeIndexer.list(root: tape, tape: "ARCLTO8_501").map(\.path), [])

        let r2 = try session(d, cat).write(units: [b, a], to: "ARCLTO8_501", drive: "0", generation: 8, formatIfBlank: false, options: o)
        XCTAssertEqual(r2.sealedUnits.sorted(), ["A", "B"], "\(r2.failedUnits)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.appendingPathComponent("A/MASTER/reel0.mov.replica-partial").path))
        let paths = try cat.files(onTape: "ARCLTO8_501").map(\.path)
        XCTAssertFalse(paths.contains { $0.hasSuffix(".replica-partial") }, "\(paths)")
        XCTAssertTrue(paths.contains("A/MASTER/reel0.mov"))
        XCTAssertTrue(paths.contains("B/MASTER/reel0.mov"))
        let real = try cat.files(onTape: "ARCLTO8_501").filter { FileManager.default.fileExists(atPath: tape.appendingPathComponent($0.path).path) }
            .reduce(UInt64(0)) { $0 + $1.size }
        XCTAssertEqual(try cat.tape("ARCLTO8_501")?.used, real, "used counts only files on the tape")

        let export = root.appendingPathComponent("export")
        _ = try CatalogExport.exportAll(catalog: cat, to: export)
        let jsonl = try String(contentsOf: export.appendingPathComponent("tapes/ARCLTO8_501.jsonl"), encoding: .utf8)
        XCTAssertFalse(jsonl.contains("replica-partial"), jsonl)

        // An index job lists the tape the same way.
        try Data([1, 2, 3]).write(to: tape.appendingPathComponent("B/MASTER/late.mov.replica-partial"))
        XCTAssertFalse(try TapeIndexer.list(root: tape, tape: "ARCLTO8_501").contains { $0.path.hasSuffix(".replica-partial") })
    }
}

// MARK: G3. two merges at once; the notes a merge reads

extension TapeFinalReviewTests {
    /// The copy's temporaries beside `target` (`<target>.<pid>-<n>.partial…`, or an older `.partial`).
    func temporaries(beside target: URL) -> [String] {
        let dir = target.deletingLastPathComponent(), prefix = target.lastPathComponent + "."
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && $0.contains(".partial") }.sorted()
    }

    /// The pid of a process that has ended.
    func endedProcess() throws -> pid_t {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        return p.processIdentifier
    }

    /// The reviewer's scenario: two merges at once (the app and the CLI) wrote the same `.partial`
    /// copy and one failed with "disk I/O error". Each copy has its own temporary now, and the merges
    /// take their copies one after the other: both succeed, the first copy is the catalogue as it was.
    func testTwoMergesAtOnce() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url, extra: """
        WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<20000)
        INSERT INTO files SELECT 'T2', 'Sce' || char(768) || 'ne ' || x || '/reel.mov', x, 5, NULL, NULL FROM c;
        """)
        let decomposed = "SELECT count(*) FROM files WHERE path LIKE '%' || char(768) || '%'"
        _ = try TapeCatalog(url: url)
        let a = try TapeCatalog(url: url), b = try TapeCatalog(url: url)
        let errors = Locked([String]())
        let counts = Locked([Int]())
        let group = DispatchGroup()
        for cat in [a, b] {
            DispatchQueue.global().async(group: group) {
                do { _ = try cat.mergeDecomposedPaths { n in counts.mutate { $0.append(n) } } }
                catch { errors.mutate { $0.append("\(error)") } }
            }
        }
        group.wait()
        XCTAssertEqual(errors.value, [])
        XCTAssertTrue(counts.value.contains(20_003), "\(counts.value)")
        XCTAssertEqual(scalar(url, decomposed), "0")
        XCTAssertFalse(try a.hasPathsToMerge())
        XCTAssertEqual(scalar(a.beforeNFCURL, decomposed), "20003", "the first copy is the catalogue before any merge")
        XCTAssertEqual(temporaries(beside: a.beforeNFCURL), [])
        XCTAssertEqual(temporaries(beside: a.latestBeforeNFCURL), [])

        // Copies to one name at once, from two connections: none fails.
        let target = URL(fileURLWithPath: url.path + ".copy")
        for _ in 0..<5 {
            let group = DispatchGroup()
            for cat in [a, b] {
                DispatchQueue.global().async(group: group) {
                    do { try cat.copy(to: target) } catch { errors.mutate { $0.append("\(error)") } }
                }
            }
            group.wait()
        }
        XCTAssertEqual(errors.value, [])
        XCTAssertTrue(TapeCatalog.isValidCopy(target))
        XCTAssertEqual(temporaries(beside: target), [])
    }

    /// Temporaries of a process that has ended are removed; a live process's (pid 1) and other names are kept.
    func testOnlyTemporariesOfEndedProcessesAreRemoved() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let target = cat.beforeNFCURL, dead = try endedProcess()
        let names = ["\(dead)-1.partial", "\(dead)-1.partial-wal", "\(dead)-2.partial-shm", "1-1.partial", "\(dead)-1.partial.keep", "\(dead)-.partial", "x-1.partial"]
        for n in names { try Data("x".utf8).write(to: URL(fileURLWithPath: target.path + "." + n)) }
        TapeCatalog.removeStaleTemporaries(of: target)
        XCTAssertEqual(temporaries(beside: target), ["1-1.partial", "\(dead)-.partial", "\(dead)-1.partial.keep", "x-1.partial"].map { target.lastPathComponent + "." + $0 }.sorted())
    }

    /// The reviewer's scenario: a merge reads the notes, another merge meanwhile merges them and
    /// empties the table, 0.2.8 then adds a decomposed row. The note it leaves had the id of one the
    /// first merge read, and the first merge deleted it: the row was never merged. Ids are never
    /// given again now: the note waits for the next merge.
    func testANoteAddedDuringASlowMergeIsKept() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        oldCatalogue(url)
        let first = try TapeCatalog(url: url)
        try first.mergeDecomposedPaths()
        olderAppWrites(url, tape: "T2", path: "E\u{0301}te\u{0301}/a.mov")
        olderAppWrites(url, tape: "T2", path: "E\u{0301}te\u{0301}/b.mov")
        let second = try TapeCatalog(url: url)
        var once = false
        let m = try first.mergeDecomposedPaths { _ in
            guard !once else { return }
            once = true
            do { _ = try second.mergeDecomposedPaths() } catch { XCTFail("\(error)") }
            XCTAssertEqual(self.scalar(url, "SELECT count(*) FROM nfc_pending"), "0", "the other merge emptied the notes")
            self.olderAppWrites(url, tape: "T3", path: "Nin\u{0303}o/c.mov")
        }
        XCTAssertEqual(m.rows, 0, "the other merge did them")
        XCTAssertTrue(try first.hasPathsToMerge(), "the note added meanwhile is kept")
        XCTAssertEqual(try first.mergeDecomposedPaths().rows, 1)
        XCTAssertEqual(try first.files(onTape: "T3").map(\.path), ["Ni\u{00F1}o/c.mov"])
        XCTAssertFalse(try first.hasPathsToMerge())
    }

    /// A catalogue a development build created at schema 3, whose `nfc_pending` could give an id
    /// again: opened, the table is made again with AUTOINCREMENT, its notes kept under their ids, the
    /// triggers still note; an empty one the same.
    func testADevelopmentSchema3NotesTableIsMadeAgain() throws {
        for notes in [true, false] {
            let url = root.appendingPathComponent("dev-\(notes).sqlite")
            oldCatalogue(url, extra: """
            ALTER TABLE tapes ADD COLUMN formatted REAL;
            CREATE TABLE erased(name TEXT PRIMARY KEY, erased REAL NOT NULL, renamed TEXT);
            CREATE TABLE nfc_pending(tape TEXT NOT NULL, path TEXT NOT NULL);
            CREATE TRIGGER files_nfc_insert AFTER INSERT ON files WHEN NEW.path GLOB '*[^ -~]*'
                BEGIN INSERT INTO nfc_pending(tape, path) VALUES(NEW.tape, NEW.path); END;
            CREATE TRIGGER files_nfc_update AFTER UPDATE OF path ON files WHEN NEW.path GLOB '*[^ -~]*'
                BEGIN INSERT INTO nfc_pending(tape, path) VALUES(NEW.tape, NEW.path); END;
            \(notes ? "INSERT INTO nfc_pending(rowid, tape, path) VALUES(5, '', ''), (7, 'T1', '\(nfd)/a.mov');" : "")
            PRAGMA user_version = 3;
            """)
            let cat = try TapeCatalog(url: url)
            XCTAssertTrue(scalar(url, "SELECT sql FROM sqlite_master WHERE name = 'nfc_pending'").contains("AUTOINCREMENT"))
            XCTAssertEqual(scalar(url, "SELECT group_concat(id || ':' || tape, ',') FROM nfc_pending"), notes ? "5:,7:T1" : "NULL")
            XCTAssertEqual(scalar(url, "SELECT count(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'files_nfc%'"), "2")
            XCTAssertEqual(scalar(url, "SELECT count(*) FROM files"), "6", "no row changed")
            XCTAssertEqual(try cat.hasPathsToMerge(), notes)
            olderAppWrites(url, tape: "T2", path: "E\u{0301}te\u{0301}/a.mov")
            XCTAssertEqual(scalar(url, "SELECT max(id) FROM nfc_pending"), notes ? "8" : "1")
            if notes { XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 4) }
            else { XCTAssertEqual(try cat.mergeDecomposedPaths().rows, 1) }
            XCTAssertEqual(scalar(url, "SELECT count(*) FROM nfc_pending"), "0")
            let last = Int(scalar(url, "SELECT seq FROM sqlite_sequence WHERE name = 'nfc_pending'")) ?? 0
            XCTAssertGreaterThanOrEqual(last, notes ? 8 : 1)
            olderAppWrites(url, tape: "T2", path: "E\u{0301}te\u{0301}/b.mov")
            let id = scalar(url, "SELECT max(id) FROM nfc_pending")
            XCTAssertEqual(id, "\(last + 1)", "an id is never given again, the table emptied")
            // Opened again: up to date, nothing made again.
            let before = scalar(url, "SELECT sql FROM sqlite_master WHERE name = 'nfc_pending'")
            _ = try TapeCatalog(url: url)
            XCTAssertEqual(scalar(url, "SELECT sql FROM sqlite_master WHERE name = 'nfc_pending'"), before)
            XCTAssertEqual(scalar(url, "SELECT max(id) FROM nfc_pending"), id)
        }
    }
}
