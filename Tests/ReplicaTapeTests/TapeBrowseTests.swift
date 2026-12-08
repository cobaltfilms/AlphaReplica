import XCTest
import ReplicaEngine
@testable import ReplicaTape

/// Find & restore: a tape's folders, what is ticked, a search told as folders.
final class TapeBrowseTests: XCTestCase {
    func row(_ path: String, _ size: UInt64 = 10, tape: String = "T1") -> TapeCatalog.FileRow {
        .init(tape: tape, path: path, size: size, modified: nil, xxh64: nil, xxh128: nil)
    }

    lazy var rows = [row("FILM_A/RUSHES/DAY01/a.mov", 100), row("FILM_A/RUSHES/DAY02/b.mov", 200), row("FILM_A/MASTER/reel1.mov", 50),
                     row("FILM_B/RUSHES/c.mov", 7), row("readme.txt", 1), row("FILM_A/RUSHES/day10/x.mov", 3)]

    func testTreeFoldersTotalsAndOrder() {
        let t = TapeTree(tape: "T1", rows: rows)
        XCTAssertEqual(t.folders(in: "").map(\.name), ["FILM_A", "FILM_B"])
        XCTAssertEqual(t.files(in: "").map(\.path), ["readme.txt"])
        XCTAssertEqual(t.folder("FILM_A")?.files, 4)
        XCTAssertEqual(t.folder("FILM_A")?.bytes, 353)
        XCTAssertEqual(t.folder("")?.files, 6)
        // Finder order: DAY01, DAY02, day10 (numbers as numbers, case not first).
        XCTAssertEqual(t.folders(in: "/FILM_A/RUSHES/").map(\.name), ["DAY01", "DAY02", "day10"])
        XCTAssertEqual(Set(t.allFiles(under: "FILM_A/RUSHES").map(\.path)),
                       ["FILM_A/RUSHES/DAY01/a.mov", "FILM_A/RUSHES/DAY02/b.mov", "FILM_A/RUSHES/day10/x.mov"])
        XCTAssertNil(t.folder("FILM_C"))
        XCTAssertTrue(t.folders(in: "FILM_C").isEmpty)
    }

    func testFolderTickCoversInsideAndFoldsIt() {
        var s = RestoreSelection()
        s.toggle(tape: "T1", path: "FILM_A/RUSHES/DAY01/a.mov", isFolder: false)
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_A/RUSHES", isFolder: true), .partial)
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_B", isFolder: true), .off)
        s.toggle(tape: "T1", path: "FILM_A/RUSHES", isFolder: true)
        XCTAssertEqual(s.items.count, 1, "the file ticked inside is folded into the folder")
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_A/RUSHES/DAY01/a.mov", isFolder: false), .inherited)
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_A/RUSHES/DAY02", isFolder: true), .inherited)
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_A", isFolder: true), .partial)
        // A name that only starts like the folder is not inside it.
        XCTAssertEqual(s.state(tape: "T1", path: "FILM_A/RUSHES2/z.mov", isFolder: false), .off)
        // Unticking inside a ticked folder does nothing (untick the folder).
        s.toggle(tape: "T1", path: "FILM_A/RUSHES/DAY02", isFolder: true)
        XCTAssertEqual(s.items.count, 1)
        // Another tape is apart.
        XCTAssertEqual(s.state(tape: "T2", path: "FILM_A/RUSHES/DAY01/a.mov", isFolder: false), .off)
        s.toggle(tape: "T1", path: "FILM_A/RUSHES", isFolder: true)
        XCTAssertTrue(s.isEmpty)
    }

    func testRestorePathsFoldersWholeAndWholeTape() {
        let t = TapeTree(tape: "T1", rows: rows)
        var s = RestoreSelection()
        s.toggle(tape: "T1", path: "FILM_A/RUSHES", isFolder: true)
        s.toggle(tape: "T1", path: "FILM_B/RUSHES/c.mov", isFolder: false)
        let r = s.restore(onTape: "T1", tree: t)
        XCTAssertEqual(r.paths, ["FILM_A/RUSHES", "FILM_B/RUSHES/c.mov"])
        XCTAssertEqual(r.files.count, 4)
        XCTAssertEqual(r.files.reduce(0) { $0 + $1.size }, 310)

        var whole = RestoreSelection()
        whole.toggle(tape: "T1", path: "FILM_A", isFolder: true)
        whole.toggle(tape: "T1", path: "", isFolder: true)
        XCTAssertEqual(whole.items.count, 1, "the whole tape folds what was ticked on it")
        let w = whole.restore(onTape: "T1", tree: t)
        XCTAssertEqual(w.paths, ["FILM_A", "FILM_B", "readme.txt"], "a whole tape is read as its top folders and root files, never an empty path")
        XCTAssertEqual(w.files.count, 6)
        XCTAssertEqual(whole.restore(onTape: "T2", tree: t).paths, [])
    }

    func testSearchShowsAFolderOnceAtItsShallowestMatch() {
        let found = rows.filter { $0.path.localizedCaseInsensitiveContains("rushes") }
        let h = TapeSearch.group(found, query: "rushes")
        XCTAssertEqual(h.folders.map(\.path), ["FILM_A/RUSHES", "FILM_B/RUSHES"])
        XCTAssertTrue(h.files.isEmpty)
        // A file matched by its own name is a file.
        let f = TapeSearch.group([row("FILM_A/MASTER/reel1.mov", 50)], query: "reel")
        XCTAssertEqual(f.folders, [])
        XCTAssertEqual(f.files.map(\.path), ["FILM_A/MASTER/reel1.mov"])
        // A query with a slash matches along the path.
        let p = TapeSearch.group(found, query: "film_a/rushes/day0")
        XCTAssertEqual(p.folders.map(\.path), ["FILM_A/RUSHES/DAY01", "FILM_A/RUSHES/DAY02"])
        // Case is not told apart (accents are, as in the catalogue's search).
        let e = TapeSearch.group([row("Scène/a.mov")], query: "SCÈNE")
        XCTAssertEqual(e.folders.map(\.path), ["Scène"])
        XCTAssertEqual(TapeSearch.group(found, query: "  "), TapeSearch.Hits())
    }

    func testCatalogueSearchOnOneTapeAndTotals() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("browse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try TapeCatalog(url: dir.appendingPathComponent("tapes.sqlite"))
        try c.upsertTape("T1", generation: 8, capacity: 0, origin: "replica")
        try c.upsertTape("T2", generation: 8, capacity: 0, origin: "replica")
        try c.addFiles(rows + [row("FILM_A/RUSHES/z.mov", 5, tape: "T2"), row("FILM_A/RUSHES_2/q.mov", 9)])
        XCTAssertEqual(try c.search("rushes", tape: "T2").map(\.tape), ["T2"])
        XCTAssertEqual(try c.search("rushes").count, 6)
        XCTAssertEqual(try c.totals(onTape: "T1", under: "FILM_A/RUSHES").files, 3, "RUSHES_2 is another folder")
        XCTAssertEqual(try c.totals(onTape: "T1", under: "/FILM_A/RUSHES/").bytes, 303)
        XCTAssertEqual(try c.totals(onTape: "T1", under: "").files, 7)
        XCTAssertEqual(try c.totals(onTape: "T1", under: "readme.txt").files, 1)
    }
}
