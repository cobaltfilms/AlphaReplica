import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaEngine
import ReplicaHash
import ReplicaMHL

// Paul, 2026-12-08: « Si deux dossiers de même nom sont glissés, demande quoi faire : annuler,
// renommer ou merger. » What the TAPE list asks (`TapeSameName`), the merge (`TapeMerge`, the engine's
// merged job), the session, the planner and the CLI.
final class SameNameTests: ReviewCase {
    typealias Unit = TapeSession.Unit
    let ctx = TapeSameName.Context()

    /// A folder at RAID/<path> holding `files` (relative path → contents).
    func folder(_ path: String, _ files: [String: Data]) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(path)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        for (rel, data) in files {
            let f = u.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: f)
        }
        return u.standardizedFileURL
    }
    func data(_ seed: Int, _ n: Int = 50_000) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* (seed + 3) &+ seed) }) }
    func listed(_ u: URL, bytes: UInt64 = 1) -> Unit { Unit(name: u.lastPathComponent, source: u, pathOnTape: u.lastPathComponent, bytes: bytes) }

    // MARK: Rename

    func testRenameSuggestionValidationAndTapePlace() throws {
        let a = try folder("FILM_A/RUSHES", ["DAY1/a.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["DAY1/a.mov": data(2)])
        var items = [listed(a, bytes: bytes(a))]
        var q = TapeSameName.Queue()
        XCTAssertEqual(q.add([b], to: &items, ctx), [])
        let c = try XCTUnwrap(q.asking)
        XCTAssertEqual(c.folder, b)
        XCTAssertEqual(c.existing.source, a)
        XCTAssertTrue(c.canMerge)
        XCTAssertEqual(c.choices, [.cancel, .rename, .merge])
        XCTAssertEqual(c.suggestion, "FILM_B_RUSHES", "the parent folder and the name")

        // Validated live: free and valid.
        for bad in ["", "  ", "RUSHES", "rushes", "a/b", ".hidden", "..", "AlphaReplica", "x\u{7}y"] {
            XCTAssertNotNil(TapeSameName.renameProblem(bad, folder: b, items: items, ctx), bad)
        }
        XCTAssertNil(TapeSameName.renameProblem("FILM_B_RUSHES", folder: b, items: items, ctx))
        // A suggestion already taken moves on to a free one.
        let taken = items + [Unit(name: "FILM_B_RUSHES", source: URL(fileURLWithPath: "/elsewhere/X"), pathOnTape: "FILM_B_RUSHES", bytes: 1)]
        XCTAssertEqual(TapeSameName.suggestion(for: b, items: taken, ctx), "FILM_B_RUSHES_2")

        // A name that is not free leaves the question open.
        XCTAssertThrowsError(try q.answer(.rename("Rushes"), items: &items, ctx))
        XCTAssertNotNil(q.asking)
        XCTAssertEqual(items.count, 1)

        let steps = try q.answer(.rename(" FILM_B_RUSHES "), items: &items, ctx)
        XCTAssertNil(q.asking)
        let renamed = Unit(name: "FILM_B_RUSHES", source: b, pathOnTape: "FILM_B_RUSHES", bytes: 0)
        XCTAssertEqual(steps, [.renamed(renamed, from: "RUSHES")])
        XCTAssertEqual(items.last, renamed, "the item's tape place follows the name")
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path), "the folder on disk is never renamed")

        // Written: each to its own place.
        items[1].bytes = bytes(b)
        let lib = try twoTapes(), cat = try catalogue()
        let r = try session(lib, cat).write(units: items, to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r.sealedUnits, ["RUSHES", "FILM_B_RUSHES"])
        XCTAssertTrue(exists("ARCLTO8_201/RUSHES/DAY1/a.mov"))
        XCTAssertTrue(exists("ARCLTO8_201/FILM_B_RUSHES/DAY1/a.mov"))
        XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent("ARCLTO8_201/FILM_B_RUSHES/DAY1/a.mov")), data(2))
    }

    /// A folder whose parent gives no useful name (/Volumes/RUSHES) gets RUSHES_2.
    func testSuggestionWithoutAParent() {
        let items = [Unit(name: "RUSHES", source: URL(fileURLWithPath: "/RAID/RUSHES"), pathOnTape: "RUSHES", bytes: 1)]
        XCTAssertEqual(TapeSameName.suggestion(for: URL(fileURLWithPath: "/Volumes/RUSHES"), items: items, ctx), "RUSHES_2")
        XCTAssertEqual(TapeSameName.suggestion(for: URL(fileURLWithPath: "/RUSHES"), items: items, ctx), "RUSHES_2")
    }

    // MARK: Merge

    func merged(_ a: URL, _ b: URL) throws -> Unit {
        var items = [listed(a, bytes: bytes(a))]
        var q = TapeSameName.Queue()
        _ = q.add([b], to: &items, ctx)
        let r = TapeMerge.compare([a, b])
        XCTAssertTrue(r.canMerge, "\(String(describing: r.refusal(name: "x")))")
        let steps = try q.answer(.merge(r), items: &items, ctx)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(steps, [.merged(items[0], folder: b)])
        return items[0]
    }

    /// Identical files at one path are kept once; the catalogue holds every file with the hashes of
    /// its own source; the MHL says the item was merged; a restore gives back the merged tree.
    func testMergeKeepsIdenticalFilesOnceAndRestoresTheMergedTree() throws {
        let shared = data(9, 80_000)
        let a = try folder("FILM_A/RUSHES", ["DAY1/a.mov": data(1), "shared.mov": shared, ".DS_Store": data(5, 10)])
        let b = try folder("FILM_B/RUSHES", ["DAY2/b.mov": data(2), "DAY1/c.mov": data(3), "shared.mov": shared, ".DS_Store": data(6, 12)])
        let r = TapeMerge.compare([a, b])
        XCTAssertTrue(r.canMerge)
        XCTAssertEqual(r.shared, ["shared.mov"])
        XCTAssertEqual(r.files, 4)
        XCTAssertEqual(r.bytes, UInt64(50_000 * 3 + 80_000))

        let u = try merged(a, b)
        XCTAssertEqual(u.sources, [a, b])
        XCTAssertEqual(u.bytes, r.bytes)
        XCTAssertTrue(u.isMerged)

        let lib = try twoTapes(), cat = try catalogue()
        let res = try session(lib, cat).write(units: [u], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(res.sealedUnits, ["RUSHES"], "\(res.failedUnits)")
        let onTape = library.appendingPathComponent("ARCLTO8_201/RUSHES")
        XCTAssertEqual(tree(onTape).filter { !$0.hasPrefix("ascmhl") }, ["DAY1", "DAY1/a.mov", "DAY1/c.mov", "DAY2", "DAY2/b.mov", "shared.mov"])

        // Catalogue: one row per file, its hash that of its real source.
        let rows = try cat.files(onTape: "ARCLTO8_201", under: "RUSHES/").sorted { $0.path < $1.path }
        XCTAssertEqual(rows.map(\.path), ["RUSHES/DAY1/a.mov", "RUSHES/DAY1/c.mov", "RUSHES/DAY2/b.mov", "RUSHES/shared.mov"])
        func h(_ u: URL) throws -> String? { try FileHasher.hash(url: u, algorithms: [.xxh128])[.xxh128] }
        XCTAssertEqual(rows[1].xxh128, try h(b.appendingPathComponent("DAY1/c.mov")))
        XCTAssertEqual(rows[2].xxh128, try h(b.appendingPathComponent("DAY2/b.mov")))
        XCTAssertEqual(rows[0].xxh128, try h(a.appendingPathComponent("DAY1/a.mov")))

        // MHL: one history, every file, and the folders it was read from named.
        let history = try MHLHistory.load(root: onTape)
        XCTAssertEqual(history.generations.count, 1)
        let list = try XCTUnwrap(history.generations.last?.list)
        XCTAssertEqual(Set(list.files.map(\.path)), ["DAY1/a.mov", "DAY1/c.mov", "DAY2/b.mov", "shared.mov"])
        XCTAssertTrue(list.creator.comment?.contains("Merged from 2 folders: \(a.path) ; \(b.path)") == true, "\(String(describing: list.creator.comment))")

        // Restore: the merged tree comes back, verified against the catalogue.
        let dest = root.appendingPathComponent("RESTORE", isDirectory: true)
        let back = try TapeRestore.restore(paths: ["RUSHES"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: dest)
        XCTAssertTrue(back.isVerified, "\(back.catalogMismatches)")
        XCTAssertEqual(tree(dest.appendingPathComponent("RUSHES")).filter { !$0.hasPrefix("ascmhl") }, ["DAY1", "DAY1/a.mov", "DAY1/c.mov", "DAY2", "DAY2/b.mov", "shared.mov"])
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("RUSHES/DAY2/b.mov")), data(2))
    }

    /// Files at one path that are not the same file refuse the merge, with the list (first 20 and a
    /// count); the question stays open for Cancel or Rename.
    func testConflictingFilesRefuseTheMergeWithTheList() throws {
        var fa: [String: Data] = [:], fb: [String: Data] = [:]
        for i in 0..<22 { fa[String(format: "CARD/C%03d.mov", i)] = data(i, 4_000); fb[String(format: "CARD/C%03d.mov", i)] = data(i + 100, 4_000) }   // same size, other bytes
        fa["SIZE.mov"] = data(1, 100); fb["SIZE.mov"] = data(1, 101)
        fa["Case.mov"] = data(2, 100); fb["case.mov"] = data(2, 100)
        fa["THING"] = data(3, 10); fb["THING/inner.mov"] = data(3, 10)
        fa["same.mov"] = data(4, 100); fb["same.mov"] = data(4, 100)
        let a = try folder("FILM_A/RUSHES", fa), b = try folder("FILM_B/RUSHES", fb)
        let r = TapeMerge.compare([a, b])
        XCTAssertFalse(r.canMerge)
        XCTAssertEqual(r.conflicts.count, 25)
        XCTAssertEqual(r.shared, ["same.mov"])
        XCTAssertTrue(r.conflicts.contains { $0.path == "SIZE.mov" && $0.why.contains("100 bytes") })
        XCTAssertTrue(r.conflicts.contains { $0.path == "CARD/C000.mov" && $0.why.contains("different contents") })
        XCTAssertTrue(r.conflicts.contains { $0.path == "case.mov" && $0.why.contains("one name on the tape") })
        XCTAssertTrue(r.conflicts.contains { $0.path == "THING" && $0.why.contains("a file in") })
        let text = try XCTUnwrap(r.refusal(name: "RUSHES"))
        XCTAssertTrue(text.contains("25 paths are in both folders"))
        XCTAssertEqual(text.split(separator: "\n").count, 1 + 20 + 1)
        XCTAssertTrue(text.hasSuffix("… and 5 more"))

        var items = [listed(a)]
        var q = TapeSameName.Queue()
        _ = q.add([b], to: &items, ctx)
        XCTAssertThrowsError(try q.answer(.merge(r), items: &items, ctx)) { XCTAssertTrue("\($0)".contains("cannot be merged")) }
        XCTAssertNotNil(q.asking, "the sheet stays open")
        XCTAssertEqual(items, [listed(a)])
        _ = try q.answer(.rename("FILM_B_RUSHES"), items: &items, ctx)
        XCTAssertEqual(items.map(\.name), ["RUSHES", "FILM_B_RUSHES"])
    }

    /// One folder inside the other, or both with their own MHL history at the top: refused.
    func testFoldersThatCannotBeOneItem() throws {
        let a = try folder("X/RUSHES", ["a.mov": data(1)])
        let inner = try folder("X/RUSHES/sub/RUSHES", ["b.mov": data(2)])
        XCTAssertTrue(TapeMerge.compare([a, inner]).problem?.contains("one inside the other") == true)
        let c = try folder("Y/RUSHES", ["c.mov": data(3)])
        let d = try folder("Z/RUSHES", ["d.mov": data(4)])
        for f in [c, d] {
            _ = try CopyEngine(journal: nil).run(CopyJobSpec(source: try folder("cards/\(f.deletingLastPathComponent().lastPathComponent)", ["x.mov": data(7)]),
                                                             destinations: [f], options: options))
        }
        let two = try XCTUnwrap(TapeMerge.compare([c, d]).refusal(name: "RUSHES"))
        XCTAssertTrue(two.contains("\(c.path) and \(d.path) both carry their own ASC MHL history; one item can only continue one history — Rename instead"), two)
    }

    /// The folders changed after the merge was accepted. A one.mov of another size appears: the
    /// session's look before the drive (names and sizes) refuses the item, nothing of it written.
    /// One of the same size: only its bytes tell, read by the engine as the item is written — the
    /// item is written but not sealed, nothing of it catalogued (MergeReviewTests B).
    func testAMergeThatNoLongerHoldsIsRefusedBeforeWriting() throws {
        let a = try folder("FILM_A/RUSHES", ["one.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["two.mov": data(2)])
        let u = try merged(a, b)
        try data(5, 40_000).write(to: b.appendingPathComponent("one.mov"))   // a one.mov of another size appears
        let lib = try twoTapes(), cat = try catalogue()
        let r = try session(lib, cat).write(units: [u], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r.sealedUnits, [])
        XCTAssertEqual(r.failedUnits.first?.unit, "RUSHES")
        XCTAssertTrue(r.failedUnits.first?.why.contains("one.mov") == true, "\(r.failedUnits)")
        XCTAssertFalse(exists("ARCLTO8_201/RUSHES"))
        XCTAssertTrue(lib.mountLog.isEmpty, "refused before the drive was touched")
        let d = try session(lib, cat).writeDuplicate(units: [u], targets: targets, generation: 8, options: options)
        XCTAssertTrue(d.results.allSatisfy { $0.sealedUnits.isEmpty })
        XCTAssertTrue(lib.mountLog.isEmpty)

        try data(5).write(to: b.appendingPathComponent("one.mov"))   // the same size, other bytes
        let r2 = try session(lib, cat).write(units: [u], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r2.sealedUnits, [])
        XCTAssertTrue(r2.failedUnits.first?.why.contains("one.mov: sourceChanged — differs between \(a.path) and \(b.path): not archived") == true, "\(r2.failedUnits)")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201", under: "RUSHES/").count, 0)
    }

    // MARK: Several folders, compositions, jobs

    /// Several folders dropped at once: one question per clash, in the order dropped.
    func testSeveralFoldersAskOncePerClashInOrder() throws {
        let f = { (p: String) in URL(fileURLWithPath: "/RAID/\(p)") }
        var items: [Unit] = []
        var q = TapeSameName.Queue()
        let drop = [f("A/RUSHES"), f("B/RUSHES"), f("C/SOUND"), f("D/SOUND"), f("E/VFX"), f("A/RUSHES")]
        var steps = q.add(drop, to: &items, ctx)
        XCTAssertEqual(steps, [.added(listed(f("A/RUSHES"), bytes: 0))])
        XCTAssertEqual(q.asking?.folder, f("B/RUSHES"))
        XCTAssertEqual(q.waiting, [f("C/SOUND"), f("D/SOUND"), f("E/VFX"), f("A/RUSHES")])

        steps = try q.answer(.cancel, items: &items, ctx)
        XCTAssertEqual(steps, [.cancelled(f("B/RUSHES")), .added(listed(f("C/SOUND"), bytes: 0))])
        XCTAssertEqual(q.asking?.folder, f("D/SOUND"))
        XCTAssertEqual(q.asking?.suggestion, "D_SOUND")

        steps = try q.answer(.rename("D_SOUND"), items: &items, ctx)
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(steps[1], .added(listed(f("E/VFX"), bytes: 0)))
        XCTAssertEqual(steps[2], .alreadyListed(f("A/RUSHES")), "the same folder dropped again is no question")
        XCTAssertNil(q.asking)
        XCTAssertEqual(items.map(\.name), ["RUSHES", "SOUND", "D_SOUND", "VFX"])

        // Dropped while a question is open: after the folders already waiting.
        _ = q.add([f("F/VFX")], to: &items, ctx)
        XCTAssertEqual(q.asking?.folder, f("F/VFX"))
        _ = q.add([f("G/GRADE")], to: &items, ctx)
        XCTAssertEqual(q.waiting, [f("G/GRADE")])
        XCTAssertEqual(q.clear(), [f("F/VFX"), f("G/GRADE")])
        XCTAssertNil(q.asking)
    }

    /// A composition's item keeps its name: a dropped folder clashing with it may only be
    /// cancelled or renamed. An item in a job cannot take another folder either.
    func testACompositionItemOffersOnlyCancelOrRename() throws {
        let comp = Unit(name: "RUSHES", source: URL(fileURLWithPath: "/RAID/PEX/RUSHES"), pathOnTape: "PEX/RUSHES", bytes: 10)
        var items = [Unit(name: "PEX", source: URL(fileURLWithPath: "/RAID/PEX/MASTER"), pathOnTape: "PEX", bytes: 10)]
        let fromCockpit = TapeSameName.Context(isFromComposition: { $0.source.path.hasPrefix("/RAID/PEX") })
        var q = TapeSameName.Queue()
        _ = q.add([URL(fileURLWithPath: "/RAID/OTHER/PEX")], to: &items, fromCockpit)
        let c = try XCTUnwrap(q.asking)
        XCTAssertTrue(c.existingIsFromComposition)
        XCTAssertFalse(c.canMerge)
        XCTAssertEqual(c.choices, [.cancel, .rename])
        XCTAssertThrowsError(try q.answer(.merge(TapeMerge.Report(sources: [])), items: &items, fromCockpit)) { XCTAssertTrue("\($0)".contains("comes from Cockpit")) }
        _ = try q.answer(.rename("OTHER_PEX"), items: &items, fromCockpit)
        XCTAssertEqual(items.map(\.name), ["PEX", "OTHER_PEX"])
        XCTAssertEqual(items[0].pathOnTape, "PEX", "the composition's item is untouched")

        // A folder landing inside a composition item's place (no same name): Cancel or Rename.
        items = [comp]
        _ = q.add([URL(fileURLWithPath: "/RAID/X/PEX")], to: &items, fromCockpit)
        XCTAssertEqual(q.asking?.choices, [.cancel, .rename])
        XCTAssertTrue(q.asking?.why.contains("inside") == true)
        _ = try q.answer(.cancel, items: &items, fromCockpit)

        // An item in a running job.
        let inJob = TapeSameName.Context(inJobs: [listed(URL(fileURLWithPath: "/RAID/A/VFX"))])
        items = []
        _ = q.add([URL(fileURLWithPath: "/RAID/B/VFX")], to: &items, inJob)
        XCTAssertEqual(q.asking?.existingIsInJob, true)
        XCTAssertEqual(q.asking?.choices, [.cancel, .rename])
        XCTAssertEqual(q.asking?.suggestion, "B_VFX")
    }

    /// Two items of one composition with one name: refused, the planner's to fix.
    func testTwoCompositionItemsOfOneNameAreThePlannersToFix() {
        let a = Unit(name: "MASTER", source: URL(fileURLWithPath: "/RAID/A/MASTER"), pathOnTape: "A/MASTER", bytes: 1)
        let b = Unit(name: "master", source: URL(fileURLWithPath: "/RAID/B/MASTER"), pathOnTape: "B/MASTER", bytes: 1)
        let why = TapeSameName.compositionProblem(b, planned: [a], inJobs: [])
        XCTAssertTrue(why?.contains("the planner must give them different names") == true, "\(String(describing: why))")
        XCTAssertNil(TapeSameName.compositionProblem(Unit(name: "Other", source: URL(fileURLWithPath: "/RAID/C"), pathOnTape: "C", bytes: 1), planned: [a], inJobs: []))
    }

    // MARK: Planner and duplicate

    /// A merged item is one item: never split across tapes, in every mode.
    func testThePlannerKeepsAMergedItemWhole() throws {
        let TB: UInt64 = 1_000_000_000_000
        // Each folder alone would fit on a tape; together they do not: the item waits, whole.
        let tapes = [TapePlanner.Tape(name: "T1", free: 6 * TB), .init(name: "T2", free: 6 * TB)]
        let mergedItem = TapePlanner.Unit(id: "RUSHES", bytes: 9 * TB)
        let other = TapePlanner.Unit(id: "SOUND", bytes: 1 * TB)
        let spread = TapePlanner.spread(units: [mergedItem, other], tapes: tapes)
        XCTAssertEqual(spread.tooBig, ["RUSHES"])
        XCTAssertFalse(spread.assignments.contains { $0.units.contains("RUSHES") })
        XCTAssertEqual(TapePlanner.duplicate(units: [mergedItem, other], tapes: tapes).tooBig, ["RUSHES"])
        let plan = TapePlanner.plan(units: [.init(id: "RUSHES", bytes: 5 * TB), other], tapes: tapes, newTapeCapacity: 6 * TB, newTapeName: { "N\($0)" })
        XCTAssertEqual(plan.assignments.filter { $0.units.contains("RUSHES") }.count, 1)

        // Duplicate: the merged tree whole on both tapes.
        let a = try folder("FILM_A/RUSHES", ["a.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["b/b.mov": data(2)])
        let u = try merged(a, b)
        let lib = try twoTapes(), cat = try catalogue()
        let d = try session(lib, cat).writeDuplicate(units: [u], targets: targets, generation: 8, options: options)
        XCTAssertEqual(d.sealedOnAll, ["RUSHES"])
        for t in ["ARCLTO8_201", "ARCLTO8_202"] {
            XCTAssertEqual(tree(library.appendingPathComponent("\(t)/RUSHES")).filter { !$0.hasPrefix("ascmhl") }, ["a.mov", "b", "b/b.mov"])
        }
    }

    // MARK: Saved state

    /// An item or a job saved before merges existed decodes with none.
    func testOldItemsAndJobsDecode() throws {
        let u = try JSONDecoder().decode(Unit.self, from: Data(#"{"name":"A","source":"file:///RAID/A/","pathOnTape":"A","bytes":3}"#.utf8))
        XCTAssertEqual(u.merged, [])
        let m = Unit(name: "A", source: URL(fileURLWithPath: "/RAID/A"), pathOnTape: "A", bytes: 3, merged: [URL(fileURLWithPath: "/RAID/B/A")])
        XCTAssertEqual(try JSONDecoder().decode(Unit.self, from: JSONEncoder().encode(m)), m)
        let spec = CopyJobSpec(source: URL(fileURLWithPath: "/A"), destinations: [URL(fileURLWithPath: "/B")])
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as! [String: Any]
        XCTAssertNil(json["mergedSources"])
        json["include"] = ["x"]
        let back = try JSONDecoder().decode(CopyJobSpec.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.mergedSources, [])
        XCTAssertEqual(back.include, ["x"])
    }

    // MARK: CLI

    var replicaBinary: URL? {
        let u = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("replica")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    /// `replica` with a throwaway home (never the real Application Support).
    func replica(_ args: [String]) throws -> (status: Int32, out: String) {
        let bin = try XCTUnwrap(replicaBinary, "build the replica tool first (swift build)")
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        env["CFFIXED_USER_HOME"] = home.path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out, as: UTF8.self))
    }

    func testCLIRefusesAClashAndOffersAsAndMerge() throws {
        let shared = data(8)
        let a = try folder("FILM_A/RUSHES", ["a.mov": data(1), "s.mov": shared])
        let b = try folder("FILM_B/RUSHES", ["b.mov": data(2), "s.mov": shared])
        let c = try folder("FILM_C/RUSHES", ["s.mov": data(9)])
        _ = try twoTapes()
        let cat = root.appendingPathComponent("cli.sqlite").path
        let base = ["tape", "write", "--simulated", library.path, "--catalog", cat, "--no-full-speed"]

        var r = try replica(base + [a.path, b.path, "--tape", "ARCLTO8_201", "--drive", "0"])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.out.contains("--as NAME") && r.out.contains("--merge"), r.out)
        XCTAssertFalse(exists("ARCLTO8_201/RUSHES"), "nothing written")

        // --as right after the folder it renames.
        r = try replica(base + [a.path, b.path, "--as", "FILM_B_RUSHES", "--tape", "ARCLTO8_201", "--drive", "0"])
        XCTAssertEqual(r.status, 0, r.out)
        XCTAssertTrue(exists("ARCLTO8_201/RUSHES/a.mov"))
        XCTAssertTrue(exists("ARCLTO8_201/FILM_B_RUSHES/b.mov"))
        r = try replica(base + [a.path, "--as", "a/b", "--tape", "ARCLTO8_202", "--drive", "1"])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.out.contains("without “/”"), r.out)

        // --merge: one item; a file that differs refuses it, with the path.
        r = try replica(base + [a.path, c.path, "--merge", "--tape", "ARCLTO8_202", "--drive", "1"])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.out.contains("cannot be merged") && r.out.contains("s.mov"), r.out)
        XCTAssertFalse(exists("ARCLTO8_202/RUSHES"))
        r = try replica(base + [a.path, b.path, "--merge", "--tape", "ARCLTO8_202", "--drive", "1"])
        XCTAssertEqual(r.status, 0, r.out)
        XCTAssertEqual(tree(library.appendingPathComponent("ARCLTO8_202/RUSHES")).filter { !$0.hasPrefix("ascmhl") }, ["a.mov", "b.mov", "s.mov"])
        XCTAssertTrue(r.out.contains("1 in both folders kept once"), r.out)
    }
}
