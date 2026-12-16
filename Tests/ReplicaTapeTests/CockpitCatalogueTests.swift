import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit
import ReplicaHash

/// docs/bridge.md § 1b: Cockpit's catalogue imported, and a tape AlphaReplica never wrote restored from it.
final class CockpitCatalogueTests: XCTestCase {
    var root: URL!
    var library: URL { root.appendingPathComponent("library") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-cockpit-catalogue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("cat/tapes.sqlite")) }

    /// A planner that answers from memory, in pages of `pageSize`.
    final class FakePlanner: CockpitCatalogue.Source, @unchecked Sendable {
        var volumes: [CockpitCatalogue.Volume] = []
        var lines: [String: [CockpitCatalogue.Line]] = [:]
        var pageSize = 2
        var pagesAsked: [String] = []
        /// Called before each page: may change the planner (a fingerprint that moves mid-read).
        var beforePage: ((String, String?) -> Void)?
        var answer409Once: Set<String> = []

        func volumes() async throws -> [CockpitCatalogue.Volume] { volumes }
        func page(volume: String, page: String?) async throws -> CockpitCatalogue.Page {
            beforePage?(volume, page)
            pagesAsked.append(volume)
            if answer409Once.remove(volume) != nil { throw CockpitCatalogue.Changed() }
            guard let v = volumes.first(where: { $0.name == volume }) else { throw CockpitBridge.Refusal(code: 404, message: "") }
            let all = lines[volume] ?? []
            let start = Int(page ?? "0") ?? 0
            let end = min(all.count, start + pageSize)
            return CockpitCatalogue.Page(volume: volume, fingerprint: v.fingerprint, files: Array(all[start..<end]),
                                         next: end < all.count ? String(end) : nil)
        }
        func add(_ name: String, kind: String = "lto", fingerprint: String = "f1", catalogued: Date? = Date(timeIntervalSince1970: 1_700_000_000),
                 _ files: [(String, UInt64, String?)]) {
            volumes.removeAll { $0.name == name }
            volumes.append(.init(name: name, kind: kind, generation: TapeName.generation(name), files: files.count,
                                 bytes: files.reduce(0) { $0 + $1.1 }, fingerprint: fingerprint, catalogued: catalogued))
            lines[name] = files.map { CockpitCatalogue.Line(path: $0.0, size: $0.1, mtime: nil, xxh64: $0.2, xxh128: nil) }
        }
    }

    func importNow(_ p: FakePlanner, _ cat: TapeCatalog) throws -> CockpitCatalogueImport.Summary {
        let box = Box<Result<CockpitCatalogueImport.Summary, Error>>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.value = .success(try await CockpitCatalogueImport.run(from: p, into: cat)) } catch { box.value = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try box.value!.get()
    }
    final class Box<T>: @unchecked Sendable { var value: T? }

    func testImportsTapesPageByPageAndSkipsUnchanged() throws {
        let cat = try catalogue(), p = FakePlanner()
        p.add("ARCLTO8_116", [("FILM_A/a.mov", 10, "0123456789abcdef"), ("FILM_A/b.mov", 20, nil), ("FILM_B/c.mov", 30, "00000000000000FF")])
        p.add("COBALT_22", kind: "disk", [("x.mov", 1, nil)])
        let s = try importNow(p, cat)
        XCTAssertEqual(s.imported.map(\.tape), ["ARCLTO8_116"])
        XCTAssertEqual(s.disks, 1)
        let t = try XCTUnwrap(try cat.tape("ARCLTO8_116"))
        XCTAssertEqual(t.origin, "cockpit")
        XCTAssertEqual(t.generation, 8)
        XCTAssertNil(try cat.tape("COBALT_22"), "disks are not imported yet")
        let rows = try cat.files(onTape: "ARCLTO8_116")
        XCTAssertEqual(rows.map(\.path), ["FILM_A/a.mov", "FILM_A/b.mov", "FILM_B/c.mov"])
        XCTAssertEqual(rows.map(\.xxh64), ["0123456789abcdef", nil, "00000000000000ff"])
        XCTAssertEqual(p.pagesAsked.count, 2)
        // Again, same fingerprint: not read.
        let again = try importNow(p, cat)
        XCTAssertEqual(again.unchanged, 1)
        XCTAssertEqual(p.pagesAsked.count, 2)
        // A new fingerprint: read again and replaced (a file gone, a file added).
        p.add("ARCLTO8_116", fingerprint: "f2", [("FILM_A/a.mov", 10, "0123456789abcdef"), ("FILM_C/d.mov", 5, nil)])
        _ = try importNow(p, cat)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_116").map(\.path), ["FILM_A/a.mov", "FILM_C/d.mov"])
    }

    func testTapeWrittenByAlphaReplicaIsCompletedNeverChanged() throws {
        let cat = try catalogue()
        try cat.recordFormat("ARCLTO8_201", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_600_000_000))
        try cat.addFiles([.init(tape: "ARCLTO8_201", path: "F/a.mov", size: 10, modified: nil, xxh64: "1111111111111111", xxh128: String(repeating: "a", count: 32))])
        let p = FakePlanner()
        p.add("ARCLTO8_201", [("F/a.mov", 99, "2222222222222222"), ("F/old.mov", 7, "3333333333333333")])
        let s = try importNow(p, cat)
        XCTAssertEqual(s.imported.first?.outcome, .completed)
        let rows = try cat.files(onTape: "ARCLTO8_201")
        XCTAssertEqual(rows.first { $0.path == "F/a.mov" }?.size, 10)
        XCTAssertEqual(rows.first { $0.path == "F/a.mov" }?.xxh64, "1111111111111111")
        XCTAssertEqual(rows.first { $0.path == "F/old.mov" }?.xxh64, "3333333333333333")
        XCTAssertEqual(try cat.tape("ARCLTO8_201")?.origin, "replica")
        // Its rows are still exported; a tape of origin cockpit is not.
        p.add("ARCLTO8_116", [("x.mov", 1, nil)])
        _ = try importNow(p, cat)
        let out = root.appendingPathComponent("export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("tapes/ARCLTO8_201.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.appendingPathComponent("tapes/ARCLTO8_116.jsonl").path))
    }

    func testTapeFormattedAfterCockpitCataloguedItIsSkipped() throws {
        let cat = try catalogue()
        try cat.recordFormat("ARCLTO8_202", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_800_000_000))
        let p = FakePlanner()
        p.add("ARCLTO8_202", catalogued: Date(timeIntervalSince1970: 1_700_000_000), [("gone.mov", 1, nil)])
        p.add("ARCLTO8_203", catalogued: nil, [("ok.mov", 1, nil)])
        let s = try importNow(p, cat)
        XCTAssertEqual(s.skipped.map(\.tape), ["ARCLTO8_202"])
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_202").isEmpty)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_203").count, 1, "a tape AlphaReplica never formatted is imported without a date")
    }

    func testBadAnswersLeaveTheTapeAsItWas() throws {
        let cat = try catalogue(), p = FakePlanner()
        p.add("ARCLTO8_001", [("a.mov", 1, nil)])
        p.add("ARCLTO8_002", [("../escape.mov", 1, nil)])
        p.add("ARCLTO8_003", [("b.mov", 1, nil)])
        p.volumes[2].files = 5   // announces more than it gives
        p.add("ARCLTO8_004", [("c.mov", 1, "nothex!!nothex!!")])
        let s = try importNow(p, cat)
        XCTAssertEqual(Set(s.imported.map(\.tape)), ["ARCLTO8_001", "ARCLTO8_004"])
        XCTAssertEqual(Set(s.failed.map(\.tape)), ["ARCLTO8_002", "ARCLTO8_003"])
        XCTAssertNil(try cat.tape("ARCLTO8_002"))
        XCTAssertNil(try cat.files(onTape: "ARCLTO8_004").first?.xxh64, "a malformed hash is dropped, not trusted")
        // A list naming one volume twice is refused whole.
        p.volumes.append(p.volumes[0])
        XCTAssertThrowsError(try importNow(p, cat))
    }

    func testChangedWhileReadIsReadAgainOnce() throws {
        let cat = try catalogue(), p = FakePlanner()
        p.add("ARCLTO8_010", [("a.mov", 1, nil), ("b.mov", 1, nil), ("c.mov", 1, nil)])
        p.answer409Once = ["ARCLTO8_010"]
        let s = try importNow(p, cat)
        XCTAssertEqual(s.imported.map(\.tape), ["ARCLTO8_010"])
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_010").count, 3)
    }

    func testTapeCockpitRetiredLeavesOnlyIfItWasCockpits() throws {
        let cat = try catalogue(), p = FakePlanner()
        p.add("ARCLTO8_020", [("a.mov", 1, nil)])
        p.add("ARCLTO8_021", [("b.mov", 1, nil)])
        try cat.recordFormat("ARCLTO8_021", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_600_000_000))
        _ = try importNow(p, cat)
        p.volumes.removeAll()
        p.add("ARCLTO8_099", [("z.mov", 1, nil)])
        let s = try importNow(p, cat)
        XCTAssertEqual(s.removed, ["ARCLTO8_020"])
        XCTAssertNotNil(try cat.tape("ARCLTO8_021"), "AlphaReplica's own tape is never removed by an import")
        // An empty list removes nothing.
        p.volumes.removeAll()
        XCTAssertEqual(try importNow(p, cat).removed, [])
        XCTAssertNotNil(try cat.tape("ARCLTO8_099"))
    }

    /// The point of it all: a tape AlphaReplica never wrote, known only from Cockpit, restored and
    /// verified against Cockpit's xxh64; a file Cockpit has no hash for is restored, not verified.
    func testRestoreFromATapeKnownOnlyFromCockpit() throws {
        let cat = try catalogue()
        let tape = library.appendingPathComponent("ARCLTO8_116")
        var files: [(String, UInt64, String?)] = []
        for (rel, n, hashed) in [("FILM_A/RUSHES/A001.mov", 70_000, true), ("FILM_A/RUSHES/A002.mov", 1_234, true), ("FILM_A/notes.txt", 12, false)] {
            let u = tape.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((0..<n).map { UInt8(($0 * 7 + rel.count) % 251) }).write(to: u)
            let h = try FileHasher.hash(url: u, algorithms: [.xxh64])[.xxh64]
            files.append((rel, UInt64(n), hashed ? h : nil))
        }
        let p = FakePlanner(); p.add("ARCLTO8_116", files)
        _ = try importNow(p, cat)
        let d = FolderTapeDriver(library: library)
        d.load("ARCLTO8_116")
        let dest = root.appendingPathComponent("RESTORE")
        let r = try TapeRestore.restore(paths: ["FILM_A"], tape: "ARCLTO8_116", drive: "0", driver: d, catalog: cat, destination: dest)
        XCTAssertTrue(r.isVerified, "\(r.catalogMismatches) \(r.notInCatalogue) \(r.notRestored)")
        XCTAssertEqual(r.withoutHash, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("FILM_A/RUSHES/A001.mov").path))

        // A file on the tape that differs from Cockpit's hash is caught.
        var bad = files; bad[0].2 = "0000000000000000"
        p.add("ARCLTO8_116", fingerprint: "f2", bad)
        _ = try importNow(p, cat)
        let r2 = try TapeRestore.restore(paths: ["FILM_A/RUSHES"], tape: "ARCLTO8_116", drive: "0", driver: d, catalog: cat,
                                         destination: root.appendingPathComponent("RESTORE2"))
        XCTAssertEqual(r2.catalogMismatches, ["FILM_A/RUSHES/A001.mov"])
        XCTAssertFalse(r2.isVerified)
    }

    func testDecodesThePlannersJSON() throws {
        let list = #"{"volumes":[{"name":"ARCLTO8_116","kind":"lto","generation":8,"files":1,"bytes":5,"fingerprint":"x","catalogued":"2026-09-13T00:00:00.000Z"},{"name":"COBALT_22","kind":"disk","files":0,"bytes":0,"fingerprint":"y"}]}"#
        struct E: Decodable { var volumes: [CockpitCatalogue.Volume] }
        let v = try CockpitCatalogue.decoder.decode(E.self, from: Data(list.utf8)).volumes
        XCTAssertEqual(v.map(\.name), ["ARCLTO8_116", "COBALT_22"])
        XCTAssertNotNil(v[0].catalogued)
        XCTAssertNil(v[1].generation)
        let page = #"{"volume":"ARCLTO8_116","fingerprint":"x","files":[{"path":"a/b.mov","size":5,"mtime":"2026-09-12T10:11:12Z","xxh64":"0123456789abcdef"}]}"#
        let p = try CockpitCatalogue.decoder.decode(CockpitCatalogue.Page.self, from: Data(page.utf8))
        XCTAssertNil(p.next)
        XCTAssertEqual(p.files.first?.size, 5)
    }
}

extension CockpitCatalogueTests {
    /// Cockpit answers 503 while it counts: nothing imported, nothing removed, a plain message.
    func testStillCountingRemovesNothing() throws {
        final class Counting: CockpitCatalogue.Source, @unchecked Sendable {
            func volumes() async throws -> [CockpitCatalogue.Volume] { throw CockpitCatalogue.StillCounting(retryAfter: 120) }
            func page(volume: String, page: String?) async throws -> CockpitCatalogue.Page { fatalError() }
        }
        let cat = try catalogue(), p = FakePlanner()
        p.add("ARCLTO8_030", [("a.mov", 1, nil)])
        _ = try importNow(p, cat)
        let box = Box<Error>(), sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { _ = try await CockpitCatalogueImport.run(from: Counting(), into: cat) } catch { box.value = error }
            sem.signal()
        }
        sem.wait()
        XCTAssertEqual("\(box.value!)", "Cockpit is still counting its catalogue; try again in 2 min")
        XCTAssertNotNil(try cat.tape("ARCLTO8_030"))
    }
}

extension CockpitCatalogueTests {
    func testXXH64FormsOfOneValue() {
        let canonical = "0123456789abcdef"
        XCTAssertEqual(XXH64Forms.match(expected: "0123456789ABCDEF", computed: canonical), .canonical)
        XCTAssertEqual(XXH64Forms.match(expected: "efcdab8967452301", computed: canonical), .byteSwapped)
        XCTAssertEqual(XXH64Forms.match(expected: String(UInt64(canonical, radix: 16)!), computed: canonical), .decimal)
        XCTAssertEqual(XXH64Forms.match(expected: "0123456789abcdee", computed: canonical), .none)
        XCTAssertEqual(XXH64Forms.match(expected: "d41d8cd98f00b204e9800998ecf8427e", computed: canonical), .none)
    }

    /// A Canister list's `<xxhash64>` in the other byte order, as Cockpit passes it on: verified all the same.
    func testRestoreAcceptsTheOtherByteOrder() throws {
        let cat = try catalogue()
        let u = library.appendingPathComponent("ARCLTO8_117/F/a.mov")
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<9_000).map { UInt8($0 % 241) }).write(to: u)
        let h = try FileHasher.hash(url: u, algorithms: [.xxh64])[.xxh64]!
        let swapped = String(UInt64(h, radix: 16)!.byteSwapped, radix: 16).leftPadded(16)
        let p = FakePlanner(); p.add("ARCLTO8_117", [("F/a.mov", 9_000, swapped)])
        _ = try importNow(p, cat)
        let d = FolderTapeDriver(library: library); d.load("ARCLTO8_117")
        let r = try TapeRestore.restore(paths: ["F"], tape: "ARCLTO8_117", drive: "0", driver: d, catalog: cat, destination: root.appendingPathComponent("R"))
        XCTAssertTrue(r.isVerified, "\(r.catalogMismatches)")
        XCTAssertEqual(r.withoutHash, 0)
    }
}

private extension String {
    func leftPadded(_ n: Int) -> String { String(repeating: "0", count: max(0, n - count)) + self }
}
