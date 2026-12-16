import XCTest
import SQLite3
@testable import ReplicaTape

/// A catalogue of tens of millions of files (Paul, 2026-12-16: 19 million imported from Cockpit; the
/// launch froze 19 s counting every tape's files, a search took 17 s): each tape's totals are kept
/// by triggers (schema 4), and the search goes through `TapeSearchIndex`.
final class CatalogueScaleTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func row(_ tape: String, _ path: String, _ size: UInt64) -> TapeCatalog.FileRow {
        .init(tape: tape, path: path, size: size, modified: Date(timeIntervalSince1970: 1_700_000_000), xxh64: nil, xxh128: nil)
    }

    func sql(_ url: URL, _ text: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, text, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    func scalar(_ url: URL, _ text: String) -> String {
        var db: OpaquePointer?
        sqlite3_open(url.path, &db); defer { sqlite3_close(db) }
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, text, -1, &st, nil); defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW else { return "" }
        return sqlite3_column_text(st, 0).map { String(cString: $0) } ?? "NULL"
    }

    /// The totals as counting the files gives them.
    func counted(_ cat: TapeCatalog) throws -> [String: (UInt64, Int)] {
        var out: [String: (UInt64, Int)] = [:]
        for t in try cat.tapes() {
            let rows = try cat.files(onTape: t.name)
            out[t.name] = (rows.reduce(0) { $0 + $1.size }, rows.count)
        }
        return out
    }

    func assertTotalsRight(_ cat: TapeCatalog, file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try counted(cat)
        for t in try cat.tapes() {
            XCTAssertEqual(t.used, c[t.name]?.0, "\(t.name) bytes", file: file, line: line)
            XCTAssertEqual(t.fileCount, c[t.name]?.1, "\(t.name) files", file: file, line: line)
        }
    }

    // MARK: totals

    func testTotalsFollowEveryWrite() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.upsertTape("A", generation: 8, capacity: 1, origin: "replica")
        try cat.upsertTape("B", generation: 8, capacity: 1, origin: "replica")
        try cat.addFiles([row("A", "F/a.mov", 10), row("A", "F/b.mov", 20), row("B", "x.mov", 5)])
        try assertTotalsRight(cat)
        // INSERT OR REPLACE of a known path: the old row's size leaves, the new one's comes.
        try cat.addFiles([row("A", "F/a.mov", 100)], mode: .replace)
        try assertTotalsRight(cat)
        try cat.addFiles([row("A", "F/b.mov", 7), row("A", "F/c.mov", 1)], mode: .keepKnown)
        try assertTotalsRight(cat)
        try cat.recordIndex("B", rows: [row("B", "y.mov", 3), row("B", "z.mov", 4)], generation: 8, capacity: 1)
        try assertTotalsRight(cat)
        try cat.recordFormat("B", generation: 8, capacity: 1)
        try assertTotalsRight(cat)
        XCTAssertEqual(try cat.tape("B")?.fileCount, 0)
        try cat.removeTape("A")
        XCTAssertNil(try cat.tape("A"))
        // An earlier AlphaReplica, writing with plain SQL, runs the triggers too.
        sql(cat.url, "INSERT INTO files(tape, path, size) VALUES('B', 'old.mov', 9); UPDATE files SET size = 11 WHERE path = 'old.mov';")
        try assertTotalsRight(cat)
        XCTAssertEqual(try cat.tape("B")?.used, 11)
    }

    func testRevisionGrowsAtEachChangeOfATapesFiles() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.upsertTape("A", generation: 8, capacity: 1, origin: "replica")
        let r0 = try cat.revisions()["A"]
        XCTAssertEqual(r0?.files, 0)
        try cat.addFiles([row("A", "a.mov", 1)])
        let r1 = try cat.revisions()["A"]!
        XCTAssertNotEqual(r1, r0)
        sql(cat.url, "UPDATE files SET path = 'b.mov' WHERE path = 'a.mov'")
        let r2 = try cat.revisions()["A"]!
        XCTAssertGreaterThan(r2.revision, r1.revision, "a rename changes neither count nor size, but the revision")
        sql(cat.url, "UPDATE files SET xxh64 = 'aa' WHERE path = 'b.mov'")
        XCTAssertEqual(try cat.revisions()["A"], r2, "a hash added changes nothing the index keeps")
    }

    /// A schema-3 catalogue (0.5.1) gets the totals table and its triggers when opened, counted once.
    func testASchema3CatalogueIsCountedOnce() throws {
        let url = root.appendingPathComponent("old.sqlite")
        do {
            let cat = try TapeCatalog(url: url)
            try cat.upsertTape("A", generation: 8, capacity: 1, origin: "canister")
            try cat.upsertTape("E", generation: 8, capacity: 1, origin: "canister")
            try cat.addFiles([row("A", "a.mov", 10), row("A", "b/c.mov", 32)])
        }
        sql(url, """
            DROP TRIGGER files_totals_insert; DROP TRIGGER files_totals_delete; DROP TRIGGER files_totals_update;
            DROP TABLE tape_totals; PRAGMA user_version = 3;
            INSERT INTO files(tape, path, size) VALUES('A', 'd.mov', 100);
            """)
        let cat = try TapeCatalog(url: url)
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "4")
        XCTAssertEqual(try cat.tape("A")?.used, 142)
        XCTAssertEqual(try cat.tape("A")?.fileCount, 3)
        XCTAssertEqual(try cat.tape("E")?.fileCount, 0)
        try cat.addFiles([row("A", "e.mov", 1)])
        try assertTotalsRight(cat)
    }

    // MARK: search index

    func catalogue() throws -> TapeCatalog {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        try cat.upsertTape("ARCLTO8_001", generation: 8, capacity: 1, origin: "replica")
        try cat.upsertTape("ARCLTO8_002", generation: 8, capacity: 1, origin: "cockpit")
        var rows: [TapeCatalog.FileRow] = []
        for i in 0..<300 {
            rows.append(row("ARCLTO8_001", "FILM_A/RUSHES/A001_C\(String(format: "%03d", i))/A001_C\(String(format: "%03d", i))_0001.ari", UInt64(i + 1)))
        }
        rows += [row("ARCLTO8_001", "FILM_A/Été/Sound 100%.wav", 5), row("ARCLTO8_001", "FILM_A/Ete/A001xC003.mov", 6),
                 row("ARCLTO8_002", "Docu/B002_C010.mxf", 7), row("ARCLTO8_002", "Docu/PROXY/b002_c010.mov", 8), row("ARCLTO8_002", "x", 1)]
        try cat.addFiles(rows)
        return cat
    }

    func index(_ cat: TapeCatalog) throws -> TapeSearchIndex {
        let ix = try TapeSearchIndex(url: TapeSearchIndex.url(beside: cat.url))
        let work = try ix.work(against: try cat.revisions())
        for t in work.build { try ix.build(t, from: cat) }
        return ix
    }

    func searched(_ q: String, _ cat: TapeCatalog, _ ix: TapeSearchIndex?, limit: Int = 10_000) throws -> CatalogueSearch.Result {
        CatalogueSearch.run(q, tapes: try cat.tapes().map(\.name), revisions: try cat.revisions(), catalog: cat, index: ix, limit: limit)
    }

    /// The index finds what the catalogue's own search finds, wildcard characters taken literally.
    func testTheIndexFindsWhatTheCatalogueFinds() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        XCTAssertEqual(try ix.work(against: try cat.revisions()).build, [], "built")
        for q in ["A001_C003", "a001_c00", "b002_c010", "100%", "Été", "ete", "ari", "RUSHES/A001", "C29", "x", "zz", "%", "_"] {
            let fast = try searched(q, cat, ix), slow = try searched(q, cat, nil)
            XCTAssertEqual(fast.slow, [], q)
            XCTAssertEqual(slow.slow.count, 2, q)
            XCTAssertEqual(fast.rows.map(\.path), slow.rows.map(\.path), q)
            XCTAssertEqual(fast.rows.map(\.size), slow.rows.map(\.size), q)
        }
        XCTAssertEqual(try searched("A001_C003", cat, ix).rows.map(\.path).first, "FILM_A/RUSHES/A001_C003/A001_C003_0001.ari",
                       "\"_\" is not a wildcard: A001xC003 is not found")
        XCTAssertEqual(try searched("A001_C003", cat, ix).rows.count, 1)
    }

    func testALimitCutsEachTapeInPathOrder() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        let r = try searched("A001_C", cat, ix, limit: 50)
        XCTAssertEqual(r.cut, ["ARCLTO8_001"])
        XCTAssertEqual(r.rows.count, 50)
        XCTAssertEqual(r.rows.map(\.path), r.rows.map(\.path).sorted())
        XCTAssertEqual(r.rows.first?.path, "FILM_A/RUSHES/A001_C000/A001_C000_0001.ari")
    }

    /// A tape changed since it was indexed is searched in the catalogue until it is read again;
    /// a tape gone leaves the index.
    func testAChangedTapeIsSearchedInTheCatalogueUntilIndexedAgain() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        try cat.addFiles([row("ARCLTO8_002", "Docu/NEW_B002_C010.mov", 9)])
        let r = try searched("B002_C010", cat, ix)
        XCTAssertEqual(r.slow, ["ARCLTO8_002"])
        XCTAssertEqual(r.rows.count, 3, "the new file is found")
        XCTAssertEqual(try ix.work(against: try cat.revisions()).build, ["ARCLTO8_002"])
        try ix.build("ARCLTO8_002", from: cat)
        let again = try searched("B002_C010", cat, ix)
        XCTAssertEqual(again.slow, [])
        XCTAssertEqual(again.rows.map(\.path), r.rows.map(\.path))
        try cat.removeTape("ARCLTO8_002")
        XCTAssertEqual(try ix.work(against: try cat.revisions()).drop, ["ARCLTO8_002"])
        try ix.drop("ARCLTO8_002")
        XCTAssertNil(try ix.indexed()["ARCLTO8_002"])
        XCTAssertEqual(scalar(ix.url, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'd%' AND type = 'table'"), "1")
    }

    func testFolderTotalsAreTheTreesOnes() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        let revs = try cat.revisions()
        for t in try cat.tapes() {
            let tree = TapeTree(tape: t.name, rows: try cat.files(onTape: t.name))
            for p in ["", "FILM_A", "FILM_A/RUSHES", "/FILM_A/Été/", "FILM_A/RUSHES/A001_C007", "Docu", "Docu/PROXY", "nowhere"] {
                let fromIndex = try ix.totals(tape: t.name, path: p, revision: revs[t.name]!)
                let f = tree.folder(p)
                XCTAssertEqual(fromIndex?.bytes, f?.bytes ?? 0, "\(t.name) \(p)")
                XCTAssertEqual(fromIndex?.files, f?.files ?? 0, "\(t.name) \(p)")
            }
        }
        try cat.addFiles([row("ARCLTO8_002", "Docu/z.mov", 1)])
        XCTAssertNil(try ix.totals(tape: "ARCLTO8_002", path: "Docu", revision: try cat.revisions()["ARCLTO8_002"]!), "stale")
    }

    /// Stopped half-way, a build changes nothing; a file of another layout (or no SQLite file) is made again.
    func testAStoppedBuildChangesNothingAndABadFileIsMadeAgain() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        try cat.addFiles((0..<12_000).map { row("ARCLTO8_002", "Bulk/f\($0).dat", 1) })
        XCTAssertThrowsError(try ix.build("ARCLTO8_002", from: cat, shouldStop: { true })) { XCTAssertTrue($0 is TapeSearchIndex.Stopped) }
        XCTAssertEqual(try ix.indexed()["ARCLTO8_002"]?.files, 3, "the old tables still serve")
        XCTAssertEqual(try searched("b002_c010", cat, ix).rows.count, 2)

        let other = root.appendingPathComponent("other-search.sqlite")
        try Data("not a database".utf8).write(to: other)
        let fresh = try TapeSearchIndex(url: other)
        XCTAssertEqual(try fresh.indexed().count, 0)
        sql(other, "PRAGMA user_version = 99")
        XCTAssertEqual(try TapeSearchIndex(url: other).indexed().count, 0)
        XCTAssertEqual(scalar(other, "PRAGMA user_version"), "\(TapeSearchIndex.formatVersion)")
    }

    func testCancelledSearchStops() throws {
        let cat = try catalogue()
        let ix = try index(cat)
        let r = CatalogueSearch.run("A001", tapes: try cat.tapes().map(\.name), revisions: try cat.revisions(), catalog: cat, index: ix,
                                    limit: 100, isCancelled: { true })
        XCTAssertTrue(r.cancelled)
        XCTAssertEqual(r.rows.count, 0)
    }
}
