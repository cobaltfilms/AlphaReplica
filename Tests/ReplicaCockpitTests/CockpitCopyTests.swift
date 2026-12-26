import XCTest
@testable import ReplicaCockpit
import ReplicaBatch
import ReplicaEngine

final class CockpitCopyTests: XCTestCase {
    var tmp: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("replica-cockpit-\(UUID().uuidString)")
        for (p, n) in [("NAS/FILM/MASTERS/H264/common.mov", 100), ("NAS/FILM/MASTERS/H264/other.mov", 40), ("NAS/FILM/MASTERS/H264/_old/first.mov", 30),
                       ("NAS/FILM/MASTERS/DCP/FILM_OV/ASSETMAP.xml", 5), ("NAS/FILM/MASTERS/DCP/FILM_OV/v.mxf", 500),
                       ("NAS/FILM/MASTERS/DCDM/FILM_20260101_0001.tif", 10), ("NAS/FILM/MASTERS/DCDM/FILM_20260101_0002.tif", 10),
                       ("NAS/FILM/MASTERS/DCDM/FILM_20260101_VO_0001.tif", 10), ("NAS/FILM/MASTERS/DCDM/FILM_20260101.mov", 10)] {
            let u = tmp.appendingPathComponent(p)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: n).write(to: u)
        }
        for d in ["A", "B"] { try fm.createDirectory(at: tmp.appendingPathComponent(d), withIntermediateDirectories: true) }
    }
    override func tearDown() { try? fm.removeItem(at: tmp) }

    var root: URL { tmp.appendingPathComponent("NAS") }
    func path(_ p: String) -> String { tmp.appendingPathComponent(p).path }
    var both: [(id: String, path: String)] { [("a", path("A")), ("b", path("B"))] }
    func item(_ kind: CockpitCopy.Item.Kind, _ p: String, _ folder: String, _ name: String, _ bytes: UInt64, count: Int? = nil, on: [String]) -> CockpitCopy.Item {
        .init(kind: kind, path: "FILM/MASTERS/" + p, folder: folder, name: name, bytes: bytes, prefix: kind == .sequence ? name : nil, count: count, disks: on)
    }
    func copy(_ items: [CockpitCopy.Item]) -> CockpitCopy {
        CockpitCopy(id: "c", name: "Film", source: .init(server: "nas", share: "WORK", root: ""),
                    disks: [.init(id: "a", name: "Disk 1", recipient: "Producer"), .init(id: "b", name: "Fund", recipient: "fund")], items: items)
    }
    lazy var film = copy([
        item(.file, "H264/other.mov", "H264", "other.mov", 40, on: ["b"]),
        item(.file, "H264/common.mov", "H264", "common.mov", 100, on: ["a", "b"]),
        item(.folder, "DCP/FILM_OV", "DCP", "FILM_OV", 505, on: ["a", "b"]),
        item(.sequence, "DCDM", "DCDM", "FILM_20260101", 20, count: 2, on: ["a", "b"]),
        item(.file, "H264/_old/first.mov", "H264", "first.mov", 30, on: ["a"]),
    ])
    func problems(_ c: CockpitCopy) -> String {
        do { _ = try c.batch(root: root, disks: both); return "" } catch { return "\(error)" }
    }

    /// What Cockpit's own tests serve.
    func testReadsTheList() throws {
        let json = #"{"copies":[{"id":"c1","name":"Film","author":"P","created":"2026-12-26T10:00:00Z","source":{"server":"nas","share":"WORK","root":"PROJECTS"},"disks":[{"id":"a","name":"Disk","labels":["142"],"bytes":1}],"items":[{"kind":"folder","path":"F/DCP/OV","folder":"DCP","name":"OV","bytes":100,"disks":["a"]}]},{"id":"c2","name":"Later","source":{"server":"","share":"","root":""},"disks":[],"items":[{"kind":"hologram"}]}]}"#
        let c = try CockpitBridge.decodeCopies(Data(json.utf8))
        XCTAssertEqual(c.map(\.id), ["c1"], "a copy this version cannot read is left out alone")
        XCTAssertEqual(c[0].disks[0].labels, ["142"]); XCTAssertNil(c[0].disks[0].volumeUUID)
        XCTAssertEqual(copy([]).disks.map(\.shownName), ["Disk 1 · Producer", "Fund"])
    }

    func testWhatIsSharedIsOneJobAndTheRestFollows() throws {
        let b = try film.batch(root: root, disks: both)
        XCTAssertEqual(b.jobs.map(\.to), [[path("A"), path("B")], [path("B")], [path("A")]])
        XCTAssertEqual(b.jobs[0].include, ["H264/common.mov", "DCP/FILM_OV", "DCDM/FILM_20260101_0001.tif", "DCDM/FILM_20260101_0002.tif"])
        XCTAssertEqual(b.jobs[2].from, path("NAS/FILM/MASTERS/H264/_old")); XCTAssertEqual(b.jobs[2].label, "H264")
        XCTAssertEqual(b.jobs.map(\.after), [[], ["1"], ["1"]])
        XCTAssertTrue(b.jobs.allSatisfy { $0.verify == .readBack })
        let plan = BatchPlan.make(b)
        XCTAssertTrue(plan.ok, "\(plan.problems)")
        XCTAssertEqual(plan.jobs.map(\.files), [5, 1, 1])
        // One disk today: only what it carries, in one job but for the file kept in _old.
        XCTAssertEqual(try film.batch(root: root, disks: [("b", path("B"))]).jobs.map(\.to), [[path("B")]])
        let less = try XCTUnwrap(b.without(disk: path("A")))
        XCTAssertEqual(less.jobs.map(\.to), [[path("B")], [path("B")]])
        XCTAssertNil(less.without(disk: path("B")))
    }

    func testWhatChangedSinceCockpitLookedIsRefused() {
        XCTAssertTrue(problems(copy([item(.file, "H264/common.mov", "H264", "common.mov", 99, on: ["a"])])).contains("prepare it again"))
        XCTAssertTrue(problems(copy([item(.file, "H264/gone.mov", "H264", "gone.mov", 9, on: ["a"])])).contains("any more"))
        XCTAssertTrue(problems(copy([item(.sequence, "DCDM", "DCDM", "FILM_20260101", 20, count: 3, on: ["a"])])).contains("had 3"))
        XCTAssertTrue(problems(copy([item(.file, "../secret", "", "secret", 9, on: ["a"])])).contains(".."))
        XCTAssertTrue(problems(copy([item(.file, "H264/common.mov", "../up", "common.mov", 100, on: ["a"])])).contains(".."))
        XCTAssertTrue(problems(copy([])).contains("nothing to copy"))
    }

    /// The real engine, with something already on one disk: both sealed, one MHL history each.
    func testBothDisksAreSealed() throws {
        try Data("notes".utf8).write(to: tmp.appendingPathComponent("A/notes.txt"))
        let b = try film.batch(root: root, disks: both)
        for j in b.jobs {
            var o = CopyOptions(); o.incremental = true
            let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: j.source, destinations: j.destinations, options: o, include: j.include))
            XCTAssertEqual(r.destinations.map(\.state.rawValue), j.to.map { _ in "sealed" }, "\(j.shownLabel): \(r.destinations.flatMap(\.failures))")
        }
        let common = ["H264/common.mov", "DCP/FILM_OV/v.mxf", "DCDM/FILM_20260101_0002.tif"]
        for f in common.map({ "A/" + $0 }) + common.map({ "B/" + $0 }) + ["A/H264/first.mov", "B/H264/other.mov", "A/notes.txt"] { XCTAssertTrue(fm.fileExists(atPath: path(f)), f) }
        for f in ["A/H264/other.mov", "B/H264/first.mov", "A/DCDM/FILM_20260101.mov"] { XCTAssertFalse(fm.fileExists(atPath: path(f)), f) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("B/ascmhl")).filter { $0.hasSuffix(".mhl") }.count, 2)
    }

    // MARK: Ledger

    func status(_ change: (inout BatchStatus) -> Void) throws -> BatchStatus {
        let b = try film.batch(root: root, disks: both)
        var s = try BatchStore(root: tmp.appendingPathComponent("lib")).add(b, plan: BatchPlan.make(b))
        change(&s)
        return s
    }
    func entry() -> CockpitCopyLedger.Entry {
        .init(copy: "c", name: "Film", claim: "k", disks: both.map { .init(id: $0.id, name: $0.id, path: $0.path, volume: $0.id, volumeUUID: nil) })
    }

    func testADiskIsSealedWhenAllItsJobsAre() throws {
        var e = entry()
        e.follow(try status { s in
            s.state = .running
            s.jobs[0].state = .done; s.jobs[0].destinations[0].state = "sealed"; s.jobs[0].destinations[1].state = "sealed"
            s.jobs[1].state = .running; s.jobs[1].phase = "copying"; s.jobs[1].percent = 50
            s.jobs[2].state = .done; s.jobs[2].destinations[0].state = "sealed"
        })
        XCTAssertEqual(e.disks.map(\.state), [.sealed, nil], "the first one can go while the other is written")
        XCTAssertEqual(e.disks[0].files, 6)
        XCTAssertEqual(e.untold.map(\.id), ["a"])

        let bad = try status { s in
            s.state = .failed
            s.jobs[0].state = .failed; s.jobs[0].destinations[0].state = "sealed"; s.jobs[0].destinations[1].state = "failed"
            s.jobs[0].destinations[1].failureCount = 2; s.jobs[0].destinations[1].failures = [.init(path: "x.mov", kind: "io", detail: "disk full")]
        }
        e.follow(bad)
        XCTAssertEqual(e.disks[1].state, .failed); XCTAssertEqual(e.disks[1].message, "x.mov: disk full (and 1 more)")
        e.disks[0].told = .sealed; e.disks[1].told = .failed
        XCTAssertFalse(e.isOver, "it may be tried again")
        e.follow(try status { s in s.state = .done; for i in s.jobs.indices { for d in s.jobs[i].destinations.indices { s.jobs[i].destinations[d].state = "sealed" } } })
        XCTAssertEqual(e.disks[1].state, .sealed); XCTAssertEqual(e.untold.map(\.id), ["b"], "said again, and now sealed")
        e.disks[1].told = .sealed
        XCTAssertTrue(e.isOver)
    }

    func testRemovedOrNeverStartedIsGivenBack() throws {
        var e = entry(); e.follow(try status { $0.state = .removed })
        XCTAssertEqual(e.disks.map(\.state), [.stopped, .stopped])
        e = entry(); e.follow(nil)
        XCTAssertEqual(e.disks.map(\.state), [.stopped, .stopped])
        e = entry(); e.follow(try status { $0.state = .interrupted })
        XCTAssertEqual(e.disks.map(\.state), [nil, nil], "the operator may go on")
        // Failed, then taken out: the failure stands, and the disks are free again.
        for i in e.disks.indices { e.disks[i].state = .failed; e.disks[i].told = .failed }
        XCTAssertFalse(e.isOver); XCTAssertEqual(e.volumesInUse.count, 2)
        e.follow(try status { $0.state = .removed })
        XCTAssertTrue(e.isOver && e.volumesInUse.isEmpty); XCTAssertEqual(e.disks.map(\.state), [.failed, .failed])
    }

    func testStandingSaysWhereTheDiskIs() throws {
        let s = try status { s in s.state = .running; s.jobs[0].state = .running; s.jobs[0].phase = "copying"; s.jobs[0].percent = 50 }
        let a = CockpitCopyLedger.Standing(s, disk: path("A"))
        XCTAssertEqual(a.phase, "copying"); XCTAssertEqual(a.bytes, 655); XCTAssertEqual(a.copied, 312); XCTAssertFalse(a.sealed)
        XCTAssertEqual(CockpitCopyLedger.Standing(try status { $0.state = .stopped }, disk: path("B")).phase, "paused")
    }

    func testTheRecordSurvivesARestartAndABadFile() throws {
        let u = tmp.appendingPathComponent("ledger/copies.json")
        var e = entry(); e.batch = "b1"; e.seq = 7
        XCTAssertTrue(CockpitCopyLedger(url: u).set(e))
        XCTAssertEqual(CockpitCopyLedger(url: u).entries, [e])
        try Data("{".utf8).write(to: u)
        let l = CockpitCopyLedger(url: u)
        XCTAssertTrue(l.entries.isEmpty); XCTAssertNotNil(l.problem)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: u.deletingLastPathComponent().path).filter { $0.contains("unreadable") }.count, 1)
    }

    func testAWrongTokenIsNotTakenForAnUnknownCopy() {
        XCTAssertFalse(CockpitBridge.Refusal(code: 404, message: "Not found").isAboutTheCopy)
        let r = CockpitBridge.Refusal(code: 409, message: #"{"error":"Already taken."}"#)
        XCTAssertTrue(r.isAboutTheCopy); XCTAssertEqual(r.reason, "Already taken.")
    }
}

/// The three calls against a real Cockpit with two disks waiting: only when its address and token are
/// given (`COCKPIT_COPIES_TEST="http://127.0.0.1:… token"`), never one in use.
final class CockpitCopyContractTests: XCTestCase {
    func testTheContractWithACockpit() async throws {
        guard let e = ProcessInfo.processInfo.environment["COCKPIT_COPIES_TEST"]?.split(separator: " "), e.count == 2, let u = URL(string: String(e[0])) else {
            throw XCTSkip("no Cockpit to talk to")
        }
        do { _ = try await CockpitBridge(baseURL: u, token: "wrong").copies(); XCTFail("a wrong token must be refused") }
        catch let r as CockpitBridge.Refusal { XCTAssertEqual(r.code, 404); XCTAssertFalse(r.isAboutTheCopy) }
        let c = CockpitBridge(baseURL: u, token: String(e[1]))
        let all = try await c.copies()
        let copy = try XCTUnwrap(all.first), disk = try XCTUnwrap(copy.disks.first)
        XCTAssertEqual(copy.disks.count, 2)
        let claim = CockpitClaim(claim: UUID().uuidString.lowercased(), agent: .init(name: "Test"), disks: [.init(id: disk.id, volume: "TEST", volumeUUID: nil)])
        try await c.claim(copy.id, claim)
        try await c.claim(copy.id, claim)
        do { try await c.claim(copy.id, CockpitClaim(claim: "other", agent: .init(name: "Other"), disks: claim.disks)); XCTFail("taken twice") }
        catch let r as CockpitBridge.Refusal { XCTAssertEqual(r.code, 409); XCTAssertNotNil(r.reason) }
        let stop = try await c.progress(copy.id, CockpitProgress(claim: claim.claim, seq: 1, disks: [.init(id: disk.id, phase: "copying", bytes: 2)]))
        XCTAssertEqual(stop, [])
        try await c.result(copy.id, CockpitResult(claim: claim.claim, disks: [.init(id: disk.id, state: .sealed, files: 1, bytes: 4, message: "")]))
        let left = try await c.copies()
        XCTAssertEqual(left.first?.disks.count, 1)
    }
}
