import XCTest
@testable import ReplicaBatch
import ReplicaEngine
import ReplicaHash
import ReplicaMHL

final class BatchTests: XCTestCase {
    var tmp: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("replica-batch-\(UUID().uuidString)")
        for (p, n) in [("CARD/Clip/a.mxf", 1000), ("CARD/Clip/b.mxf", 2000), ("CARD/index.xml", 10), ("CARD/.DS_Store", 5), ("CARD/x.tmp", 7)] {
            let u = tmp.appendingPathComponent(p)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: n).write(to: u)
        }
        try fm.createDirectory(at: tmp.appendingPathComponent("RAID"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? fm.removeItem(at: tmp) }

    func path(_ p: String) -> String { tmp.appendingPathComponent(p).path }
    func batch(_ o: [String: Any]) throws -> Batch { try Batch(manifest: JSONSerialization.data(withJSONObject: o)) }
    func problems(_ o: [String: Any]) -> [BatchProblem] {
        do { _ = try batch(o); return [] } catch let e as BatchRefused { return e.problems } catch { XCTFail("\(error)"); return [] }
    }

    // MARK: Manifest

    func testExampleIsReadAndDefaultsApply() throws {
        let b = try Batch(manifest: Data(Batch.example.utf8))
        XCTAssertEqual(b.jobs.map(\.id), ["cam-a", "sound", "luts"])
        XCTAssertEqual(b.jobs[0].destinations.map(\.path), ["/Volumes/RAID/PEX/DAY04/A012", "/Volumes/SHUTTLE/PEX/DAY04/A012"])
        XCTAssertEqual(b.jobs[1].destinations.first?.path, "/Volumes/RAID/PEX/DAY04/SOUND/S004")
        XCTAssertEqual(b.jobs[2].to, ["/Volumes/SHUTTLE/PEX"], "a job's list replaces the default")
        XCTAssertEqual(b.jobs[2].hash, [.xxh128, .md5])
        XCTAssertNil(b.jobs[0].verify, "left to the app's settings")
        XCTAssertTrue(b.jobs[0].incremental)
        XCTAssertEqual(try JSONDecoder().decode(Batch.self, from: JSONEncoder().encode(b)), b)
    }

    /// The schema a program writes from and the keys the reader takes are the same.
    func testSchemaMatchesTheReader() throws {
        let top = try XCTUnwrap(Batch.schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(top.keys), Batch.batchKeys)
        XCTAssertEqual(Set(((top["defaults"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]).keys), Batch.optionKeys)
        let items = (top["jobs"] as? [String: Any])?["items"] as? [String: Any]
        XCTAssertEqual(Set((items?["properties"] as? [String: Any] ?? [:]).keys), Batch.jobKeys)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(Batch.schema))
    }

    func testEveryMistakeIsSaidWithItsPlace() {
        let p = problems(["jobz": 1, "defaults": ["incremental": 1, "hash": "crc"],
                          "jobs": [["id": "a", "from": "CARD", "to": "/tmp/x", "overwrite": true],
                                   ["id": "a", "from": "/c", "to": "/tmp/x", "label": "../up"],
                                   ["from": "/c", "include": ["/abs"]]]])
        let found = Set(p.map { "\($0.job ?? "-").\($0.field ?? "-")" })
        XCTAssertEqual(found, ["-.jobz", "-.defaults.incremental", "-.defaults.hash", "a.from", "a.overwrite", "a.id", "a.label", "job3.include", "job3.to"])
        XCTAssertEqual(problems(["jobs": []]).map(\.field), ["jobs"])
        XCTAssertEqual(problems(["version": 2, "jobs": [["from": "/c", "to": "/d"]]]).map(\.field), ["version"])
        XCTAssertThrowsError(try Batch(manifest: Data("{".utf8))) { XCTAssertTrue($0 is BatchRefused) }
    }

    // MARK: Plan

    func testSelectionFindsPathsAndTheirFolders() {
        let s = PathSelection(["H264/a.mov", "/DCP/OV/", "top.txt"])
        for p in ["H264/a.mov", "DCP/OV", "DCP/OV/x/y.mxf", "top.txt"] { XCTAssertTrue(s.contains(p), p) }
        for p in ["H264", "H264/a.mov2", "H264/b.mov", "DCP", "DCP/OV2/x", "top"] { XCTAssertFalse(s.contains(p), p) }
        XCTAssertTrue(s.leads(through: "H264") && s.leads(through: "DCP") && !s.leads(through: "DCP/OV") && !s.leads(through: "PRORES"))
        XCTAssertEqual(s.missing(from: ["DCP/OV/x/y.mxf", "H264/b.mov"]), ["H264/a.mov", "top.txt"])
    }

    /// Two jobs in one folder are refused, unless one waits for the other.
    func testJobsMayFillOneFolderInTurn() throws {
        var a = BatchJob(id: "a", from: path("CARD"), label: "", include: ["index.xml"], to: [path("RAID")])
        a.title = "Common"
        var b = BatchJob(id: "b", from: path("CARD"), label: "Clip", include: ["Clip/a.mxf"], to: [path("RAID")])
        XCTAssertEqual(a.destinations.map { $0.standardizedFileURL.path }, [URL(fileURLWithPath: path("RAID")).standardizedFileURL.path])
        var batch = Batch(); batch.jobs = [a, b]
        XCTAssertEqual(BatchPlan.make(batch).problems.map(\.job), ["b"])
        b.after = ["a"]; batch.jobs = [a, b]
        let p = BatchPlan.make(batch)
        XCTAssertTrue(p.ok, "\(p.problems)")
        XCTAssertEqual(p.jobs.map(\.label), ["Common", "Clip"])
        XCTAssertEqual(p.jobs.map(\.files), [1, 1])
        // A batch kept by an earlier version has neither key.
        let old = try BatchJSON.text(BatchJob(id: "x", from: "/c", label: "x", to: ["/d"]))
        XCTAssertFalse(old.contains("after"))
        XCTAssertNil(try JSONDecoder().decode(BatchJob.self, from: Data(old.utf8)).after)
    }

    func testPlanCountsWhatTheEngineTakesAndWritesNothing() throws {
        let p = BatchPlan.make(try batch(["jobs": [["id": "a", "from": path("CARD"), "to": [path("RAID/NEW/DAY01")], "ignore": "*.tmp"]]]))
        XCTAssertTrue(p.ok, "\(p.problems)")
        XCTAssertEqual(p.jobs[0].files, 3); XCTAssertEqual(p.jobs[0].bytes, 3010)
        XCTAssertEqual(p.jobs[0].destinations[0].bytesToWrite, 3010)
        XCTAssertFalse(fm.fileExists(atPath: path("RAID/NEW")))
    }

    func testPlanWithASelection() throws {
        func plan(_ include: [String]) throws -> BatchPlan {
            BatchPlan.make(try batch(["jobs": [["id": "a", "from": path("CARD"), "to": path("RAID"), "include": include]]]))
        }
        XCTAssertEqual(try plan(["Clip/", "index.xml"]).bytes, 3010)
        XCTAssertEqual(try plan(["Clip", "nope.mxf"]).problems.map(\.field), ["include"])
    }

    func testPlanRefusesWhatCannotWork() throws {
        let b = try batch(["jobs": [
            ["id": "gone", "from": path("NOCARD"), "to": path("RAID")],
            ["id": "volume", "from": path("CARD"), "to": "/Volumes/NOT-MOUNTED-\(UUID().uuidString)/x"],
            ["id": "file", "from": path("CARD/index.xml"), "to": path("RAID")],
            ["id": "inside", "from": path("CARD"), "to": path("CARD/Clip"), "label": "copy"],
            ["id": "one", "from": path("CARD"), "to": path("RAID"), "label": "Same"],
            ["id": "two", "from": path("CARD/Clip"), "to": path("RAID"), "label": "same/below"],
            ["id": "chained", "from": path("RAID/Same"), "to": path("RAID"), "label": "z"],
        ]])
        let found = Set(BatchPlan.make(b).problems.map { "\($0.job ?? "-").\($0.field ?? "-")" })
        XCTAssertTrue(found.isSuperset(of: ["gone.from", "volume.to", "file.from", "inside.to", "two.label", "chained.from"]), "\(found)")
        XCTAssertFalse(found.contains("one.label"))
    }

    func testPlanWarnsOfFilesThatStayAsTheyAre() throws {
        try fm.createDirectory(at: tmp.appendingPathComponent("RAID/CARD"), withIntermediateDirectories: true)
        try Data("other".utf8).write(to: tmp.appendingPathComponent("RAID/CARD/index.xml"))
        let p = BatchPlan.make(try batch(["jobs": [["from": path("CARD"), "to": path("RAID")]]]))
        XCTAssertTrue(p.ok); XCTAssertEqual(p.jobs[0].warnings.count, 1)
    }

    // MARK: Store

    func testStoreAndPresence() throws {
        let store = BatchStore(root: tmp.appendingPathComponent("lib"))
        let b = try batch(["name": "N", "jobs": [["id": "a", "from": path("CARD"), "to": path("RAID")]]])
        XCTAssertFalse(store.appIsRunning)
        var s = try store.add(b, plan: BatchPlan.make(b))
        XCTAssertEqual(try store.status(s.id), s); XCTAssertEqual(try store.batch(s.id), b)
        XCTAssertEqual(store.ids(), [s.id])
        for bad in ["", "..", "../lib/\(s.id)", "nope"] { XCTAssertThrowsError(try store.status(bad)) }

        var app = store.announce()
        XCTAssertNotNil(app); XCTAssertTrue(store.appIsRunning); XCTAssertNil(store.announce(), "one app answers")
        s.jobs[0].state = .running; s.settle(); try store.save(s)
        XCTAssertEqual(try store.status(s.id).state, .running)
        app = nil
        XCTAssertFalse(store.appIsRunning)
        XCTAssertEqual(try store.status(s.id).state, .interrupted, "nobody runs it any more")
        XCTAssertEqual(try store.saved(s.id).state, .running, "looking writes nothing")

        try store.ask(.start, s.id); XCTAssertTrue(store.isAsked(.start, s.id))
        store.clear(.start, s.id); XCTAssertFalse(store.isAsked(.start, s.id))
    }

    func testStatesAddUp() throws {
        let b = try batch(["jobs": [["id": "a", "from": "/a", "to": "/x"], ["id": "b", "from": "/b", "to": "/x"]]])
        var s = BatchStatus(id: "i", batch: b, plan: BatchPlan(ok: true, name: "", files: 0, bytes: 0, jobs: [], problems: []))
        func state(_ x: BatchStatus.JobState, _ y: BatchStatus.JobState) -> BatchStatus.State { s.jobs[0].state = x; s.jobs[1].state = y; s.settle(); return s.state }
        XCTAssertEqual(state(.done, .queued), .running)
        XCTAssertEqual(state(.done, .done), .done); XCTAssertEqual(s.exitCode, 0); XCTAssertFalse(s.sealed)
        XCTAssertEqual(state(.failed, .stopped), .failed); XCTAssertEqual(s.remaining, ["a", "b"])
        XCTAssertEqual(state(.done, .stopped), .stopped); XCTAssertEqual(s.exitCode, 4)
    }
}
