import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaEngine
import ReplicaHash
import ReplicaMHL

// The independent review of the same-name Merge (da495a5), its probe scenarios A–H lifted into
// tests, and the fixes: T1 names compared scalar by scalar, T2/T4 the shared files hashed in every
// folder by the engine as they are written (the session's start only looks at names and sizes),
// T3 one history checked against the merged tree, H1 Merge asked again at answer time, H2 the
// CLI's --as and --merge, H3 two histories, H5 CopyResult.sources.
final class MergeReviewTests: ReviewCase {
    typealias Unit = TapeSession.Unit
    let ctx = TapeSameName.Context()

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
    /// Names created with the exact bytes given (Foundation would decompose them).
    func rawFolder(_ path: String, _ files: [String: Data]) throws -> URL {
        let base = root.appendingPathComponent("RAID/\(path)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for (rel, d) in files {
            var cur = base.path
            let comps = rel.split(separator: "/").map(String.init)
            for (i, c) in comps.enumerated() {
                cur += "/" + c
                if i < comps.count - 1 { _ = cur.withCString { mkdir($0, 0o755) } }
                else {
                    let fd = cur.withCString { open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
                    XCTAssertGreaterThanOrEqual(fd, 0)
                    d.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
                    close(fd)
                }
            }
        }
        return base.standardizedFileURL
    }
    func data(_ seed: Int, _ n: Int = 50_000) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* (seed + 3) &+ seed) }) }
    func h128(_ u: URL) -> String? { try? FileHasher.hash(url: u, algorithms: [.xxh128])[.xxh128] }
    /// A merged item made without asking (`TapeMerge.compare` bypassed): what the engine does alone.
    func forced(_ a: URL, _ more: URL...) -> Unit { Unit(name: a.lastPathComponent, source: a, pathOnTape: a.lastPathComponent, bytes: 1, merged: more) }
    /// A merged item the way the sheet makes it (compared in full first).
    func merged(_ a: URL, _ more: URL...) throws -> Unit {
        var u = Unit(name: a.lastPathComponent, source: a, pathOnTape: a.lastPathComponent, bytes: 1)
        for b in more {
            let r = TapeMerge.compare(u.sources + [b])
            XCTAssertTrue(r.canMerge, r.refusal(name: u.name) ?? "")
            u = try TapeMerge.merged(u, adding: b, report: r)
        }
        return u
    }
    /// `seed` copied into `dest` by the engine: `dest` then carries an ascmhl history.
    func withHistory(_ seed: URL, into dest: URL) throws {
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: seed, destinations: [dest], options: options))
        XCTAssertTrue(r.isSealed)
    }
    func write(_ lib: FolderTapeDriver, _ cat: TapeCatalog, _ units: [Unit], options o: CopyOptions? = nil,
               onEvent: @escaping (TapeSession.Event) -> Void = { _ in }) throws -> TapeSession.Result {
        try session(lib, cat).write(units: units, to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: o ?? options, onEvent: onEvent)
    }

    // MARK: T1 / H — one folder's names in NFC, the other's in NFD

    func testH_NamesInTwoUnicodeFormsRefuseTheMergeAndNeverSeal() throws {
        let nfc = "Journ\u{00E9}e 1", nfd = "Journe\u{0301}e 1"
        XCTAssertEqual(nfc, nfd, "Swift calls them equal: the reason the comparison is scalar by scalar")
        let a = try rawFolder("FILM_A/RUSHES", ["\(nfc)/a.mov": data(1), "plain/x.mov": data(8, 200_000)])
        let b = try rawFolder("FILM_B/RUSHES", ["\(nfd)/b.mov": data(2)])
        let r = TapeMerge.compare([a, b])
        XCTAssertFalse(r.canMerge)
        let why = try XCTUnwrap(r.refusal(name: "RUSHES"))
        XCTAssertTrue(why.contains("one name on the tape"), why)
        XCTAssertTrue(why.contains("Journe\\u{301}e 1"), "the decomposed spelling is shown: \(why)")

        // The engine alone (a merge forced past the comparison) never seals it either.
        let lib = try twoTapes(), cat = try catalogue()
        let res = try write(lib, cat, [forced(a, b)])
        XCTAssertEqual(res.sealedUnits, [])
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201", under: "RUSHES/").count, 0)

        // H2: the same file under an NFC name in one folder, NFD in the other.
        let a2 = try rawFolder("FILM_A2/RUSHES", ["g\u{00E9}n\u{00E9}rique.mov": data(1), "a.mov": data(3)])
        let b2 = try rawFolder("FILM_B2/RUSHES", ["ge\u{0301}ne\u{0301}rique.mov": data(1), "b.mov": data(4)])
        let r2 = TapeMerge.compare([a2, b2])
        XCTAssertFalse(r2.canMerge)
        XCTAssertEqual(r2.shared, [])
        XCTAssertEqual(r2.conflicts.count, 1)

        // H3, control: the same two trees as two items (no merge) are both written.
        let lib3 = FolderTapeDriver(library: root.appendingPathComponent("lib3"), driveCount: 1)
        lib3.load(nil, in: "0"); try lib3.format(drive: "0", name: "ARCLTO8_203", serial: "000203")
        let res3 = try session(lib3, try TapeCatalog(url: root.appendingPathComponent("t3.sqlite")))
            .write(units: [Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 1), Unit(name: "FILM_B_RUSHES", source: b, pathOnTape: "FILM_B_RUSHES", bytes: 1)],
                   to: "ARCLTO8_203", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(res3.sealedUnits, ["RUSHES", "FILM_B_RUSHES"], "\(res3.failedUnits)")
    }

    // MARK: T3 / A — one history, records that no longer describe the merged tree

    func testA_OneHistoryMustDescribeTheMergedTree() throws {
        // A1: the SECOND folder's history records DAY1/a.mov; the file left it, and the first folder
        // has another DAY1/a.mov (same size).
        let seedB = try folder("seed1/RUSHES", ["DAY1/a.mov": data(2), "DAY2/b.mov": data(3)])
        let b = root.appendingPathComponent("RAID/FILM_B/RUSHES").standardizedFileURL
        try withHistory(seedB, into: b)
        try FileManager.default.removeItem(at: b.appendingPathComponent("DAY1/a.mov"))
        let a = try folder("FILM_A/RUSHES", ["DAY1/a.mov": data(1), "big.mov": data(7, 300_000)])
        let r = TapeMerge.compare([a, b])
        XCTAssertFalse(r.canMerge)
        let c = try XCTUnwrap(r.conflicts.first { $0.path == "DAY1/a.mov" })
        XCTAssertTrue(c.why.contains(a.path) && c.why.contains("ascmhl history of \(b.path)"), c.why)

        // Forced past the comparison: the engine's message names the folder the file came from.
        let lib = try twoTapes(), cat = try catalogue()
        let res = try write(lib, cat, [forced(a, b)])
        XCTAssertEqual(res.sealedUnits, [])
        let why = try XCTUnwrap(res.failedUnits.first?.why)
        XCTAssertTrue(why.contains("DAY1/a.mov") && why.contains("of the file read from \(a.path) differs from the ascmhl history of \(b.path)"), why)

        // A2: the FIRST folder has the history; the file it records now only in the second, another one.
        let seedA = try folder("seed2/RUSHES", ["DAY1/a.mov": data(2), "DAY2/b.mov": data(3)])
        let a2 = root.appendingPathComponent("RAID/FILM_A2/RUSHES").standardizedFileURL
        try withHistory(seedA, into: a2)
        try FileManager.default.removeItem(at: a2.appendingPathComponent("DAY1/a.mov"))
        let b2 = try folder("FILM_B2/RUSHES", ["DAY1/a.mov": data(1)])
        let r2 = TapeMerge.compare([a2, b2])
        XCTAssertFalse(r2.canMerge)
        XCTAssertTrue(r2.conflicts.contains { $0.path == "DAY1/a.mov" && $0.why.contains("taken from \(b2.path)") }, "\(r2.conflicts)")

        // A recorded file in no folder now, and one of another size: refused, folder and path named.
        try FileManager.default.removeItem(at: a2.appendingPathComponent("DAY2/b.mov"))
        let b3 = try folder("FILM_B3/RUSHES", ["DAY1/a.mov": data(2, 10)])
        let r3 = TapeMerge.compare([a2, b3])
        XCTAssertTrue(r3.conflicts.contains { $0.path == "DAY2/b.mov" && $0.why.contains("recorded in the ascmhl history of \(a2.path), in no folder now") }, "\(r3.conflicts)")
        XCTAssertTrue(r3.conflicts.contains { $0.path == "DAY1/a.mov" && $0.why.contains("10 bytes in \(b3.path)") }, "\(r3.conflicts)")
        // Names and sizes only (the session's look): the missing file and the size are seen, no file read.
        XCTAssertEqual(TapeMerge.compare([a2, b3], readContents: false).conflicts.map(\.path), ["DAY1/a.mov", "DAY2/b.mov"])

        // A3, control: the second folder's history, nothing stale: carried over, every file verified.
        let seed4 = try folder("seed4/RUSHES", ["DAY1/a.mov": data(2), "DAY2/b.mov": data(3)])
        let b4 = root.appendingPathComponent("RAID/FILM_B4/RUSHES").standardizedFileURL
        try withHistory(seed4, into: b4)
        let a4 = try folder("FILM_A4/RUSHES", ["DAY1/a.mov": data(2), "DAY3/c.mov": data(4)])
        let u4 = try merged(a4, b4)
        let lib4 = FolderTapeDriver(library: root.appendingPathComponent("lib4"), driveCount: 1)
        lib4.load(nil, in: "0"); try lib4.format(drive: "0", name: "ARCLTO8_204", serial: "000204")
        let res4 = try session(lib4, try TapeCatalog(url: root.appendingPathComponent("t4.sqlite")))
            .write(units: [u4], to: "ARCLTO8_204", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(res4.sealedUnits, ["RUSHES"], "\(res4.failedUnits)")
        let h = try MHLHistory.load(root: root.appendingPathComponent("lib4/ARCLTO8_204/RUSHES"))
        XCTAssertEqual(h.generations.count, 2, "the second folder's history continued")
        XCTAssertEqual(Set(h.generations.last?.list.files.map(\.path) ?? []), ["DAY1/a.mov", "DAY2/b.mov", "DAY3/c.mov"])
    }

    // MARK: T2 / T4 / B — the folders change after the session's look, before or while written

    func testB_AChangeAfterTheLookIsCaughtByTheEngine() throws {
        for variant in ["second-changes", "first-changes", "second-gains-a-file-of-that-size", "second-gains-a-file-of-another-size"] {
            let lab = root.appendingPathComponent(variant)
            let fm = FileManager.default
            let shared = data(9, 80_000)
            let first = try folder("\(variant)/FIRST", ["x.mov": data(40, 400_000)])
            let a = try folder("\(variant)/FILM_A/RUSHES", ["DAY1/a.mov": data(1), "shared.mov": shared])
            let b = try folder("\(variant)/FILM_B/RUSHES", ["DAY2/b.mov": data(2), "shared.mov": shared])
            let u = try merged(a, b)
            let lib = FolderTapeDriver(library: lab.appendingPathComponent("library"), driveCount: 1)
            lib.load(nil, in: "0"); try lib.format(drive: "0", name: "ARCLTO8_201", serial: "000201")
            let cat = try TapeCatalog(url: lab.appendingPathComponent("tapes.sqlite"))
            var done = false
            let res = try session(lib, cat).write(units: [Unit(name: "FIRST", source: first, pathOnTape: "FIRST", bytes: 400_000), u],
                                                  to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options) { e in
                // "Mounting": the look before the drive is over, nothing read yet.
                guard case .status(let s) = e, s.hasPrefix("Mounting"), !done else { return }
                done = true
                switch variant {
                case "second-changes": try? self.data(77, 80_000).write(to: b.appendingPathComponent("shared.mov"))
                case "first-changes": try? self.data(78, 80_000).write(to: a.appendingPathComponent("shared.mov"))
                case "second-gains-a-file-of-that-size":
                    try? fm.createDirectory(at: b.appendingPathComponent("DAY1"), withIntermediateDirectories: true)
                    try? self.data(79).write(to: b.appendingPathComponent("DAY1/a.mov"))
                default:
                    try? fm.createDirectory(at: b.appendingPathComponent("DAY1"), withIntermediateDirectories: true)
                    try? self.data(79, 1_000).write(to: b.appendingPathComponent("DAY1/a.mov"))
                }
            }
            XCTAssertTrue(done)
            XCTAssertEqual(res.sealedUnits, ["FIRST"], variant)
            let why = res.failedUnits.first { $0.unit == "RUSHES" }?.why ?? ""
            let rel = variant.hasPrefix("second-gains") ? "DAY1/a.mov" : "shared.mov"
            XCTAssertTrue(why.contains("\(rel): ") && why.contains("differs between \(a.path)") && why.contains("\(b.path)") && why.contains("not archived"), "\(variant): \(why)")
            XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201", under: "RUSHES/").count, 0, "\(variant): nothing of the item catalogued")
            XCTAssertFalse(fm.fileExists(atPath: lab.appendingPathComponent("library/ARCLTO8_201/RUSHES/\(rel)").path),
                           "\(variant): the copy is never left under its name")
            XCTAssertFalse((try? MHLHistory.load(root: lab.appendingPathComponent("library/ARCLTO8_201/RUSHES")))?.isEmpty == false, "\(variant): no seal")
        }
    }

    /// The session's look reads no file: a shared file that cannot be read passes it (names and sizes
    /// agree), the full comparison names it, and the engine fails the item on it.
    func testTheLookBeforeTheDriveReadsNoFile() throws {
        let a = try folder("FILM_A/RUSHES", ["shared.mov": data(9)])
        let b = try folder("FILM_B/RUSHES", ["shared.mov": data(9)])
        let u = try merged(a, b)
        chmod(b.appendingPathComponent("shared.mov").path, 0)
        XCTAssertTrue(TapeMerge.compare([a, b], readContents: false).canMerge)
        XCTAssertEqual(TapeMerge.compare([a, b]).conflicts.first?.why.hasPrefix("could not be read") ?? false, true)
        let lib = try twoTapes(), cat = try catalogue()
        let res = try write(lib, cat, [u])
        XCTAssertEqual(res.sealedUnits, [])
        XCTAssertTrue(res.failedUnits.first?.why.contains("could not be read in \(b.path)") == true, "\(res.failedUnits)")
    }

    /// The comparison says how far it is, and stops when asked.
    func testTheComparisonReportsProgressAndStops() throws {
        let a = try folder("FILM_A/RUSHES", ["s1.mov": data(1, 300_000), "s2.mov": data(2, 200_000), "a.mov": data(3)])
        let b = try folder("FILM_B/RUSHES", ["s1.mov": data(1, 300_000), "s2.mov": data(2, 200_000)])
        var last = TapeMerge.Progress()
        let r = TapeMerge.compare([a, b], progress: { last = $0 })
        XCTAssertTrue(r.canMerge)
        XCTAssertEqual(last.toRead, 2 * 500_000)
        XCTAssertEqual(last.read, last.toRead)
        var calls = 0
        let stopped = TapeMerge.compare([a, b], shouldContinue: { calls += 1; return calls < 3 })
        XCTAssertTrue(stopped.stopped)
        XCTAssertFalse(stopped.canMerge)
        XCTAssertThrowsError(try TapeMerge.merged(Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 1), adding: b, report: stopped))
        XCTAssertThrowsError(try TapeMerge.merged(Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 1), adding: b,
                                                  report: TapeMerge.compare([a, b], readContents: false))) { XCTAssertTrue("\($0)".contains("not compared")) }
    }

    // MARK: C — Stop

    func testC_StopBeforeAndWhileAMergedItemIsWritten() throws {
        let a = root.appendingPathComponent("RAID/FILM_A/RUSHES"), b = root.appendingPathComponent("RAID/FILM_B/RUSHES")
        for f in [a, b] {
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: f.appendingPathComponent("big.mov").path, contents: nil)
            let h = try FileHandle(forWritingTo: f.appendingPathComponent("big.mov")); try h.truncate(atOffset: 1 << 30); try h.close()   // sparse
        }
        let u = forced(a.standardizedFileURL, b.standardizedFileURL)
        let lib = try twoTapes(), cat = try catalogue()
        // Stopped before it starts: nothing touches the drive.
        let s0 = session(lib, cat); s0.cancel()
        let r0 = try s0.write(units: [u], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r0.failedUnits.map(\.why), [TapeSession.stoppedWhy])
        XCTAssertTrue(lib.mountLog.isEmpty)
        // Stop pressed 50 ms in: the look is quick (no file read), the write stops at once.
        let s = session(lib, cat)
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { s.cancel() }
        let r = try s.write(units: [u], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertEqual(r.sealedUnits, [])
        XCTAssertEqual(r.failedUnits.map(\.why), [TapeSession.stoppedWhy])
    }

    // MARK: H1 / D — Merge answered after the listed item went into a job

    func testD_MergeIsAskedAgainWhenAnswered() throws {
        let a = try folder("FILM_A/RUSHES", ["a.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["b.mov": data(2)])
        var items = [Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 50_000)]
        var q = TapeSameName.Queue()
        _ = q.add([b], to: &items, ctx)
        XCTAssertEqual(q.asking?.canMerge, true)
        let report = TapeMerge.compare([a, b])
        let inJob = TapeSameName.Context(inJobs: items)   // a job took the item meanwhile
        XCTAssertThrowsError(try q.answer(.merge(report), items: &items, inJob)) { XCTAssertTrue("\($0)".contains("in a job already"), "\($0)") }
        XCTAssertEqual(items, [Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 50_000)], "the item is untouched")
        XCTAssertEqual(q.asking?.choices, [.cancel, .rename], "the question now offers Cancel and Rename only")
        XCTAssertEqual(q.asking?.existingIsInJob, true)
        _ = try q.answer(.rename("FILM_B_RUSHES"), items: &items, inJob)
        XCTAssertEqual(items.map(\.name), ["RUSHES", "FILM_B_RUSHES"])

        // A rename onto a name a job took meanwhile is checked against the present state too.
        var items2 = [Unit(name: "RUSHES", source: a, pathOnTape: "RUSHES", bytes: 50_000)]
        var q2 = TapeSameName.Queue()
        _ = q2.add([b], to: &items2, ctx)
        let taken = TapeSameName.Context(inJobs: [Unit(name: "FILM_B_RUSHES", source: URL(fileURLWithPath: "/x/y"), pathOnTape: "FILM_B_RUSHES", bytes: 1)])
        XCTAssertThrowsError(try q2.answer(.rename("FILM_B_RUSHES"), items: &items2, taken))
    }

    // MARK: E — each file from its own folder

    func testE_ThreeFoldersEachFileFromItsOwnFolder() throws {
        let shared = data(9, 80_000)
        var fa: [String: Data] = ["shared.mov": shared, "only_a/x.mov": data(1)], fb: [String: Data] = ["shared.mov": shared, "only_b/x.mov": data(2), "bc.mov": data(5)]
        var fc: [String: Data] = ["only_c/x.mov": data(3), "bc.mov": data(5), "empty_c/.keep": Data()]
        for i in 0..<15 { fa["many/a\(i).bin"] = data(100 + i, 1000 + i * 37); fb["many/b\(i).bin"] = data(200 + i, 900 + i * 41); fc["many/c\(i).bin"] = data(300 + i, 800 + i * 43) }
        let a = try folder("FILM_A/RUSHES", fa), b = try folder("FILM_B/RUSHES", fb), c = try folder("FILM_C/RUSHES", fc)
        try FileManager.default.createDirectory(at: c.appendingPathComponent("really_empty"), withIntermediateDirectories: true)
        let u = try merged(a, b, c)
        XCTAssertEqual(u.sources, [a, b, c])
        let lib = try twoTapes(), cat = try catalogue()
        var o = options; o.prefetchFiles = 4   // read ahead, as a session from a share sets it
        let dup = try session(lib, cat).writeDuplicate(units: [u], targets: targets, generation: 8, options: o)
        XCTAssertEqual(dup.sealedOnAll, ["RUSHES"], "\(dup.results.map(\.failedUnits))")
        XCTAssertEqual(dup.results[0].copyResults.first?.sources, [a, b, c], "H5: the result names every folder")
        for (folder, files) in [(a, fa), (b, fb), (c, fc)] {
            for rel in files.keys where rel != "shared.mov" && rel != "bc.mov" {
                for tape in ["ARCLTO8_201", "ARCLTO8_202"] {
                    XCTAssertEqual(h128(library.appendingPathComponent("\(tape)/RUSHES/\(rel)")), h128(folder.appendingPathComponent(rel)), "\(tape) \(rel)")
                }
            }
        }
        XCTAssertTrue(exists("ARCLTO8_201/RUSHES/really_empty"))
        let rows = try cat.files(onTape: "ARCLTO8_201", under: "RUSHES/")
        XCTAssertEqual(rows.count, Set(fa.keys).union(fb.keys).union(fc.keys).count)
        for r in rows { XCTAssertEqual(r.xxh128, h128(library.appendingPathComponent("ARCLTO8_201/\(r.path)")), r.path) }
        let back = try TapeRestore.restore(paths: ["RUSHES"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: root.appendingPathComponent("RESTORE"))
        XCTAssertTrue(back.isVerified, "\(back.catalogMismatches)")
        // The same merged item once more on the tape (incremental, as the app and the CLI write):
        // what is sealed there already is carried, its other copies still hashed and found the same.
        var inc = options; inc.incremental = true
        let again = try write(lib, cat, [u], options: inc)
        XCTAssertEqual(again.sealedUnits, ["RUSHES"], "\(again.failedUnits)")
        // …and a copy that changed since in another folder is caught even when nothing is rewritten.
        try data(66, 80_000).write(to: b.appendingPathComponent("shared.mov"))
        let changed = try write(lib, cat, [u], options: inc)
        XCTAssertEqual(changed.sealedUnits, [])
        XCTAssertTrue(changed.failedUnits.first?.why.contains("shared.mov") == true, "\(changed.failedUnits)")
    }

    // MARK: F — what the comparison refuses

    func testF_OverlaysTheComparisonRefuses() throws {
        func refused(_ a: URL, _ b: URL) -> TapeMerge.Report { let r = TapeMerge.compare([a, b]); XCTAssertFalse(r.canMerge, "\(a.path) + \(b.path)"); return r }
        XCTAssertTrue(refused(try folder("f1/A/X", ["clip": data(1)]), try folder("f1/B/X", ["clip/inner.mov": data(2)])).conflicts[0].why.hasPrefix("a file in"))
        XCTAssertTrue(refused(try folder("f2/A/X", ["clip/inner.mov": data(2)]), try folder("f2/B/X", ["clip": data(1)])).conflicts[0].why.hasPrefix("a folder in"))
        XCTAssertTrue(refused(try folder("f3/A/X", ["Clip.mov": data(1)]), try folder("f3/B/X", ["clip.mov": data(1)])).conflicts[0].why.contains("one name on the tape"))
        XCTAssertTrue(refused(try folder("f4/A/X", ["Day1/a.mov": data(1)]), try folder("f4/B/X", ["DAY1/b.mov": data(2)])).conflicts[0].why.contains("one name on the tape"))
        XCTAssertTrue(refused(try rawFolder("f5/A/X", ["caf\u{00E9}.mov": data(1)]), try rawFolder("f5/B/X", ["cafe\u{0301}.mov": data(1)])).conflicts[0].why.contains("one name on the tape"))
        XCTAssertTrue(refused(try folder("f6/A/X", ["a.mov": data(1)]), try folder("f6/B/X", ["a.mov": data(2)])).conflicts[0].why.contains("different contents"))
        // A link is never copied (as for any item): a link beside the other's folder of that name is no conflict.
        let la = try folder("f7/A/X", ["real.mov": data(1)]), lb = try folder("f7/B/X", ["link/inner.mov": data(2)])
        try FileManager.default.createSymbolicLink(atPath: la.appendingPathComponent("link").path, withDestinationPath: "real.mov")
        XCTAssertTrue(TapeMerge.compare([la, lb]).canMerge)
        let outer = try folder("f8/A/X", ["a.mov": data(1), "sub/X/b.mov": data(2)])
        XCTAssertTrue(refused(outer, outer.appendingPathComponent("sub/X")).problem?.contains("one inside the other") == true)
        let alias = root.appendingPathComponent("RAID/f8/alias"); try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias.appendingPathComponent("X"), withDestinationURL: outer)
        XCTAssertTrue(refused(outer, alias.appendingPathComponent("X")).problem?.contains("the same folder") == true)
        if !PathCollisions.isCaseSensitive(root) {
            let otherCase = URL(fileURLWithPath: outer.path.replacingOccurrences(of: "/f8/A/X", with: "/F8/a/x"))
            XCTAssertTrue(refused(outer, otherCase).problem?.contains("the same folder") == true, "one folder under another case of its path")
        }
    }

    // MARK: G — saved jobs and results

    func testG_MergedJobsAndResultsNameEveryFolder() throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let spec = CopyJobSpec(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, source: URL(fileURLWithPath: "/a"),
                               destinations: [URL(fileURLWithPath: "/t")], mergedSources: [URL(fileURLWithPath: "/b")])
        XCTAssertEqual(try JSONDecoder().decode(CopyJobSpec.self, from: enc.encode(spec)), spec)
        // H5: a plain job's result: one source, described as before; a merged one names both.
        let src = try folder("CARD", ["a.mov": data(1)]), dst = root.appendingPathComponent("DEST")
        let plain = try CopyEngine(journal: nil).run(CopyJobSpec(source: src, destinations: [dst], options: options))
        XCTAssertEqual(plain.sources, [src])
        XCTAssertEqual(plain.sourceDescription, src.path)
        let other = try folder("CARD2", ["b.mov": data(2)])
        let m = try CopyEngine(journal: nil).run(CopyJobSpec(source: src, destinations: [root.appendingPathComponent("DEST2")], options: options, mergedSources: [other]))
        XCTAssertTrue(m.isSealed)
        XCTAssertEqual(m.source, src, "source stays the first folder")
        XCTAssertEqual(m.sources, [src, other])
        XCTAssertEqual(m.sourceDescription, "\(src.path) + \(other.path)")
        // The certificate's « Source »: CertificateTests.testAMergedResultNamesEveryFolder.
    }

    // MARK: The engine: other copies hashed while written, not read again at read-back

    func testTheReadBackDoesNotReadAnotherCopyFoundTheSameUnchanged() throws {
        let a = try folder("FILM_A/RUSHES", ["shared.mov": data(9, 300_000), "a.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["shared.mov": data(9, 300_000)])
        let journal = try Journal(url: root.appendingPathComponent("j.sqlite"))
        var spec = CopyJobSpec(source: a, destinations: [root.appendingPathComponent("T/RUSHES")], options: options, mergedSources: [b])
        spec.options.verification = .sizeOnly
        let checks = MergeChecks()
        let e1 = CopyEngine(journal: journal); e1.mergeChecks = checks
        XCTAssertTrue(try e1.run(spec).destinations[0].failures.isEmpty)
        // Unreadable now, unchanged otherwise: the read-back trusts what the write found.
        chmod(b.appendingPathComponent("shared.mov").path, 0)
        spec.options.verification = .readBack
        let e2 = CopyEngine(journal: journal); e2.mergeChecks = checks
        XCTAssertTrue(try e2.run(spec).isSealed)
        // Without what the write found, the copy is read again — and cannot be.
        let fresh = CopyJobSpec(source: a, destinations: [root.appendingPathComponent("T2/RUSHES")], options: options, mergedSources: [b])
        let e3 = CopyEngine(journal: nil)
        let r3 = try e3.run(fresh)
        XCTAssertFalse(r3.isSealed)
        XCTAssertTrue(r3.destinations[0].failures.contains { $0.path == "shared.mov" && $0.detail.contains("could not be read in \(b.path)") })
    }

    // MARK: H2 — the CLI's --as and --merge

    var replicaBinary: URL? {
        let u = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("replica")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }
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

    func testH2_AsFollowsAFolderAndOnlyTapeWriteTakesAsOrMerge() throws {
        let a = try folder("FILM_A/RUSHES", ["a.mov": data(1)])
        let b = try folder("FILM_B/RUSHES", ["b.mov": data(2)])
        _ = try twoTapes()
        let cat = root.appendingPathComponent("cli.sqlite").path
        let base = ["tape", "write", "--simulated", library.path, "--catalog", cat, "--no-full-speed"]
        for args in [[a.path, b.path, "--tape", "ARCLTO8_201", "--as", "FILM_B_RUSHES", "--drive", "0"],   // after --tape's value
                     ["--as", "FILM_B_RUSHES", a.path, "--tape", "ARCLTO8_201"],                            // before any folder
                     [a.path, "--merge", "--as", "X", "--tape", "ARCLTO8_201"],                             // after a flag
                     [a.path, "--as", "X", "--as", "Y", "--tape", "ARCLTO8_201"]] {                         // twice
            let r = try replica(base + args)
            XCTAssertEqual(r.status, 2, "\(args): \(r.out)")
            XCTAssertTrue(r.out.contains("--as NAME goes right after the folder it renames"), r.out)
        }
        XCTAssertFalse(exists("ARCLTO8_201/RUSHES"))
        XCTAssertFalse(exists("ARCLTO8_201/FILM_B_RUSHES"))
        var r = try replica(["copy", a.path, root.appendingPathComponent("D").path, "--as", "X"])
        XCTAssertEqual(r.status, 2, r.out)
        XCTAssertTrue(r.out.contains("unknown option --as"), r.out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("D").path))
        r = try replica(["copy", a.path, root.appendingPathComponent("D").path, "--merge"])
        XCTAssertTrue(r.status == 2 && r.out.contains("unknown option --merge"), r.out)
        r = try replica(["tape", "eject", "--simulated", library.path, "--drive", "1", "--merge"])
        XCTAssertTrue(r.status == 2 && r.out.contains("unknown option --merge"), r.out)
        // Right after a folder it works.
        r = try replica(base + [a.path, b.path, "--as", "FILM_B_RUSHES", "--tape", "ARCLTO8_201", "--drive", "0"])
        XCTAssertEqual(r.status, 0, r.out)
        XCTAssertTrue(exists("ARCLTO8_201/FILM_B_RUSHES/b.mov"))
    }
}
