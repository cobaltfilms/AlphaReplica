import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit
import ReplicaHash

/// docs/bridge.md § 1c: Cockpit consulted live — search, folder, the files of one entry — and a
/// restore from a tape known only to Cockpit, checked against what Cockpit gave, the catalogue left alone.
final class CockpitLiveTests: XCTestCase {
    var root: URL!
    var library: URL { root.appendingPathComponent("library") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-cockpit-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A planner answering from memory: `lines` per volume, pages of `pageSize`.
    final class FakeLive: CockpitLive.Source, @unchecked Sendable {
        var volumes: [CockpitCatalogue.Volume] = []
        var lines: [String: [CockpitCatalogue.Line]] = [:]
        var pageSize = 2
        var answer409Times = 0
        var asked: [(volume: String, under: String)] = []

        func volumes() async throws -> [CockpitCatalogue.Volume] { volumes }
        func page(volume: String, page: String?) async throws -> CockpitCatalogue.Page { try await self.page(volume: volume, under: "", page: page) }
        func page(volume: String, under: String, page: String?) async throws -> CockpitCatalogue.Page {
            asked.append((volume, under))
            if answer409Times > 0 { answer409Times -= 1; throw CockpitCatalogue.Changed() }
            guard let v = volumes.first(where: { $0.name == volume }) else { throw CockpitBridge.Refusal(code: 404, message: "") }
            let all = (lines[volume] ?? []).filter { under.isEmpty || $0.path == under || $0.path.hasPrefix(under + "/") }
            let start = Int(page ?? "0") ?? 0, end = min(all.count, start + pageSize)
            return .init(volume: volume, fingerprint: v.fingerprint, files: Array(all[start..<end]), next: end < all.count ? String(end) : nil)
        }
        func search(_ text: String, volume: String?, limit: Int) async throws -> CockpitLive.Hits {
            var hits: [CockpitLive.Hit] = []
            for (v, ls) in lines where volume == nil || v == volume {
                let tree = TapeTree(tape: v, rows: ls.map { .init(tape: v, path: $0.path, size: $0.size ?? 0, modified: nil, xxh64: nil, xxh128: nil) })
                func walk(_ p: String) {
                    for f in tree.folders(in: p) {
                        if f.name.localizedCaseInsensitiveContains(text) { hits.append(.init(volume: v, path: f.path, folder: true)) } else { walk(f.path) }
                    }
                    for f in tree.files(in: p) where (f.path as NSString).lastPathComponent.localizedCaseInsensitiveContains(text) {
                        hits.append(.init(volume: v, path: f.path, folder: false, size: f.size))
                    }
                }
                walk("")
            }
            return .init(hits: Array(hits.prefix(limit)), more: hits.count > limit)
        }
        func folder(volume: String, path: String) async throws -> CockpitLive.Listing {
            guard let ls = lines[volume] else { throw CockpitBridge.Refusal(code: 404, message: "") }
            let tree = TapeTree(tape: volume, rows: ls.map { .init(tape: volume, path: $0.path, size: $0.size ?? 0, modified: nil, xxh64: nil, xxh128: nil) })
            return .init(volume: volume, path: path,
                         entries: tree.folders(in: path).map { .init(name: $0.name, folder: true, files: $0.files, bytes: $0.bytes) }
                            + tree.files(in: path).map { .init(name: ($0.path as NSString).lastPathComponent, folder: false, files: 1, bytes: $0.size) })
        }
    }

    final class Box<T>: @unchecked Sendable { var value: T? }
    func run<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<Result<T, Error>>(), sem = DispatchSemaphore(value: 0)
        Task.detached { do { box.value = .success(try await body()) } catch { box.value = .failure(error) }; sem.signal() }
        sem.wait()
        return try box.value!.get()
    }

    /// Files on a simulated tape, with Cockpit's lines for them (xxh64 for those `hashed`).
    func makeTape(_ name: String, _ files: [(String, Int, Bool)]) throws -> FakeLive {
        var lines: [CockpitCatalogue.Line] = []
        for (rel, n, hashed) in files {
            let u = library.appendingPathComponent(name).appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((0..<n).map { UInt8(($0 * 13 + rel.count) % 251) }).write(to: u)
            let h = hashed ? try FileHasher.hash(url: u, algorithms: [.xxh64])[.xxh64] : nil
            lines.append(.init(path: rel, size: UInt64(n), mtime: nil, xxh64: h, xxh128: nil))
        }
        let p = FakeLive()
        p.volumes = [.init(name: name, kind: "lto", generation: 8, files: lines.count, bytes: lines.reduce(0) { $0 + ($1.size ?? 0) },
                           fingerprint: "f1", catalogued: nil)]
        p.lines[name] = lines
        return p
    }

    func testRestoreFromATapeOnlyCockpitKnowsIsCheckedAgainstCockpitAndWritesNothing() throws {
        let p = try makeTape("ARCLTO8_900", [("FILM_Z/RUSHES/A001.mov", 70_000, true), ("FILM_Z/RUSHES/A002.mov", 1_234, true),
                                             ("FILM_Z/notes.txt", 12, false), ("FILM_Y/B001.mov", 500, true)])
        let cat = try TapeCatalog(url: root.appendingPathComponent("cat/tapes.sqlite"))
        let items = [RestoreSelection.Item(tape: "ARCLTO8_900", path: "FILM_Z/RUSHES", isFolder: true),
                     RestoreSelection.Item(tape: "ARCLTO8_900", path: "FILM_Z/notes.txt", isFolder: false)]
        let parts = try run { try await items.asyncMap { i in (item: i, rows: CockpitLive.rows(try await CockpitLive.files(from: p, volume: "ARCLTO8_900", under: i.path), tape: "ARCLTO8_900")) } }
        let plan = CockpitLive.restorePlan(parts)
        XCTAssertEqual(plan.paths, ["FILM_Z/RUSHES", "FILM_Z/notes.txt"])
        XCTAssertEqual(plan.files.map(\.path), ["FILM_Z/RUSHES/A001.mov", "FILM_Z/RUSHES/A002.mov", "FILM_Z/notes.txt"])
        let d = FolderTapeDriver(library: library)
        d.load("ARCLTO8_900")
        let dest = root.appendingPathComponent("RESTORE")
        let r = try TapeRestore.restore(paths: plan.paths, tape: "ARCLTO8_900", drive: "0", driver: d, catalog: cat,
                                        destination: dest, expected: plan.files)
        XCTAssertTrue(r.isVerified, "\(r.catalogMismatches) \(r.notInCatalogue) \(r.notRestored)")
        XCTAssertEqual(r.copy.fileCount, 3)
        XCTAssertEqual(r.withoutHash, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("FILM_Y").path))
        XCTAssertNil(try cat.tape("ARCLTO8_900"), "nothing of Cockpit's is written into the catalogue")

        // A file that differs from Cockpit's hash is caught.
        var bad = plan.files; bad[0].xxh64 = "0000000000000000"
        let r2 = try TapeRestore.restore(paths: ["FILM_Z/RUSHES"], tape: "ARCLTO8_900", drive: "0", driver: d, catalog: cat,
                                         destination: root.appendingPathComponent("RESTORE2"), expected: bad)
        XCTAssertEqual(r2.catalogMismatches, ["FILM_Z/RUSHES/A001.mov"])
        XCTAssertFalse(r2.isVerified)
    }

    func testFilesReadsEveryPageAndStartsAgainOnceWhenTheListChanges() throws {
        let p = try makeTape("ARCLTO8_901", (0..<5).map { ("D/f\($0).mov", 10 + $0, false) })
        p.answer409Times = 1
        let lines = try run { try await CockpitLive.files(from: p, volume: "ARCLTO8_901", under: "D") }
        XCTAssertEqual(lines.count, 5)
        p.answer409Times = 2
        XCTAssertThrowsError(try run { try await CockpitLive.files(from: p, volume: "ARCLTO8_901", under: "D") }) {
            XCTAssertTrue($0 is CockpitCatalogue.Changed)
        }
    }

    func testRowsLeaveOutBadPathsAndDuplicates() {
        let lines: [CockpitCatalogue.Line] = [
            .init(path: "A/b.mov", size: 5, mtime: nil, xxh64: "ABCDEF0123456789", xxh128: nil),
            .init(path: "A/../etc/passwd", size: 1, mtime: nil, xxh64: nil, xxh128: nil),
            .init(path: "A/c\u{0007}.mov", size: 1, mtime: nil, xxh64: nil, xxh128: nil),
            .init(path: "A/Sce\u{0300}ne.mov", size: 2, mtime: nil, xxh64: nil, xxh128: nil),
            .init(path: "A/Sc\u{00E8}ne.mov", size: 2, mtime: nil, xxh64: nil, xxh128: nil),
            .init(path: "/A/d.mov", size: nil, mtime: nil, xxh64: nil, xxh128: nil),
        ]
        let rows = CockpitLive.rows(lines, tape: "T")
        XCTAssertEqual(rows.map(\.path), ["A/b.mov", "A/Sce\u{0300}ne.mov", "A/d.mov"])
        XCTAssertEqual(rows[0].xxh64, "abcdef0123456789")
        XCTAssertEqual(rows[2].size, 0)
    }

    func testRestorePlanForAWholeTapeAndASequence() {
        let rows = ["A/x.mov", "A/B/y.mov", "root.txt", "S/Plan.000001.dpx", "S/Plan.000002.dpx"].map {
            TapeCatalog.FileRow(tape: "T", path: $0, size: 1, modified: nil, xxh64: nil, xxh128: nil)
        }
        let whole = CockpitLive.restorePlan([(.init(tape: "T", path: "", isFolder: true), rows)])
        XCTAssertEqual(whole.paths, ["A", "S", "root.txt"])
        XCTAssertEqual(whole.files.count, 5)
        // A folded sequence is ticked as one entry; it is read as its frames.
        let seq = CockpitLive.restorePlan([(.init(tape: "T", path: "S/Plan.[######].dpx", isFolder: false), Array(rows[3...]))])
        XCTAssertEqual(seq.paths, ["S/Plan.000001.dpx", "S/Plan.000002.dpx"])
    }

    func testLTFSNameLeavesOutNeoFindersSuffix() {
        XCTAssertEqual(CockpitLive.ltfsName("ARCLTO7_024(ltfs)"), "ARCLTO7_024")
        XCTAssertEqual(CockpitLive.ltfsName("ARCLTO7_024 (LTFS) "), "ARCLTO7_024")
        XCTAssertEqual(CockpitLive.ltfsName("ARCLTO8_116"), "ARCLTO8_116")
        XCTAssertEqual(CockpitLive.ltfsName("ARCLTO7_023 !FAIL!"), "ARCLTO7_023 !FAIL!")
        XCTAssertEqual(CockpitLive.ltfsName("(ltfs)"), "(ltfs)")
        XCTAssertEqual(CockpitLive.ltfsName("A(ltfs)B"), "A(ltfs)B")
    }

    func testListingRowsAndTapes() {
        let l = CockpitLive.Listing(volume: "T", path: "FILM", entries: [
            .init(name: "RUSHES", folder: true, files: 4, bytes: 400), .init(name: "Plan.[######].dpx", folder: false, files: 30, bytes: 3000),
            .init(name: "a.mov", folder: false, files: 1, bytes: nil)])
        let r = CockpitLive.rows(of: l, tape: "T")
        XCTAssertEqual(r.folders, [TapeTree.Folder(name: "RUSHES", path: "FILM/RUSHES", bytes: 400, files: 4)])
        XCTAssertEqual(r.files.map(\.path), ["FILM/Plan.[######].dpx", "FILM/a.mov"])
        XCTAssertEqual(r.files[1].size, 0)
        let t = CockpitLive.tape(.init(name: "ARCLTO8_073", kind: "lto", generation: 8, files: 9, bytes: 99, fingerprint: "x", catalogued: nil))
        XCTAssertEqual(t.origin, CockpitLive.origin)
        XCTAssertEqual(t.fileCount, 9)
        XCTAssertEqual(t.used, 99)
    }

    func testDecodesTheLiveAnswers() throws {
        let s = #"{"hits":[{"volume":"V","path":"F/RUSHES","folder":true},{"volume":"V","path":"F/P.[####].dpx","folder":false,"size":12,"images":3}],"more":true}"#
        let h = try CockpitCatalogue.decoder.decode(CockpitLive.Hits.self, from: Data(s.utf8))
        XCTAssertTrue(h.more)
        XCTAssertEqual(h.hits[1].images, 3)
        XCTAssertNil(h.hits[0].size)
        let f = #"{"volume":"V","path":"","entries":[{"name":"F","folder":true,"files":2,"bytes":10},{"name":"x","folder":false,"files":1}]}"#
        let l = try CockpitCatalogue.decoder.decode(CockpitLive.Listing.self, from: Data(f.utf8))
        XCTAssertEqual(l.entries.count, 2)
        XCTAssertNil(l.entries[1].bytes)
    }

    /// The HTTP calls: the planner's address, the bridge token, `under` only when given.
    func testHTTPAsksTheRoutesOfTheContract() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Recorder.self]
        Recorder.seen = []
        let http = CockpitCatalogue.HTTP(baseURL: URL(string: "https://planner.example/")!, token: "secret", session: URLSession(configuration: config))
        _ = try run { try await http.search("RUSH", volume: "V 1", limit: 10) }
        _ = try run { try await http.folder(volume: "V", path: "") }
        _ = try run { try await http.folder(volume: "V", path: "A/Sc\u{00E8}ne") }
        _ = try run { try await http.page(volume: "V", under: "A/b.mov", page: "p2") }
        _ = try run { try await http.page(volume: "V", under: "", page: nil) }
        let urls = Recorder.seen.map { $0.url!.absoluteString }
        XCTAssertEqual(urls, ["https://planner.example/api/replica/catalogue/search?q=RUSH&limit=10&volume=V%201",
                              "https://planner.example/api/replica/catalogue/folder?volume=V",
                              "https://planner.example/api/replica/catalogue/folder?volume=V&path=A/Sc%C3%A8ne",
                              "https://planner.example/api/replica/catalogue/files?volume=V&under=A/b.mov&page=p2",
                              "https://planner.example/api/replica/catalogue/files?volume=V"])
        XCTAssertTrue(Recorder.seen.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer secret" })
    }

    final class Recorder: URLProtocol {
        nonisolated(unsafe) static var seen: [URLRequest] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.seen.append(request)
            let path = request.url!.path
            let body = path.hasSuffix("/search") ? #"{"hits":[],"more":false}"#
                : path.hasSuffix("/folder") ? #"{"volume":"V","path":"","entries":[]}"#
                : #"{"volume":"V","fingerprint":"f","files":[]}"#
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}

extension Array where Element: Sendable {
    func asyncMap<T>(_ f: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await f(e)) }
        return out
    }
}
