import XCTest
@testable import ReplicaSync
import ReplicaEngine

/// Saved syncs on real folders: last known state, structure, mirror, archive.
final class SyncTaskTests: XCTestCase {
    private var root: URL!
    private var a: URL { root.appendingPathComponent("A") }
    private var b: URL { root.appendingPathComponent("B") }
    private var store: SyncStore { SyncStore(root: root.appendingPathComponent("syncs")) }
    private var task = SyncTask()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("synctask-\(UUID())")
        for u in [a, b] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        task = SyncTask(name: "Library", a: a.path, b: b.path)
        try store.save(task)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// `text` repeated to 1.2 MB when `big`, so that its contents are proof on their own.
    private func put(_ side: URL, _ path: String, _ text: String, big: Bool = false, date: Double = 1_600_000_000) throws {
        let u = side.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((big ? String(repeating: text + "\n", count: 1_200_000 / (text.utf8.count + 1) + 1) : text).utf8).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: u.path)
    }
    private func text(_ side: URL, _ path: String) -> String? {
        (try? String(contentsOf: side.appendingPathComponent(path), encoding: .utf8)).map { String($0.prefix { $0 != "\n" }) }
    }
    /// Files of a side, archive left out.
    private func files(_ side: URL) -> [String] {
        (FileManager.default.enumerator(atPath: side.path)!.allObjects as! [String]).filter {
            var d: ObjCBool = false
            return FileManager.default.fileExists(atPath: side.appendingPathComponent($0).path, isDirectory: &d) && !d.boolValue && !$0.hasPrefix(SyncArchive.folderName)
        }.sorted()
    }
    private func remove(_ side: URL, _ path: String) throws { try FileManager.default.removeItem(at: side.appendingPathComponent(path)) }
    @discardableResult private func sync(_ change: (inout SyncTask) -> Void = { _ in }) throws -> (plan: SyncPlan, outcome: SyncRun.Outcome) {
        change(&task)
        let job = try SyncJob(task, store), plan = try job.compare()
        let o = try job.apply(plan, toDecide: plan.toDecide, retryPause: 0)
        XCTAssertEqual(o.failures.map { "\($0.path): \($0.detail)" }, [])
        return (plan, o)
    }
    private func compare() throws -> SyncPlan { try SyncJob(task, store).compare() }

    // MARK: Since the last sync

    func testAChangeOnOneSideReplacesTheOtherAndKeepsTheOldVersion() throws {
        try put(a, "notes.txt", "one"); try sync()
        XCTAssertEqual(text(b, "notes.txt"), "one")
        try put(b, "notes.txt", "two!", date: 1_600_000_100)
        let r = try sync()
        XCTAssertEqual(r.outcome.replaced, 1); XCTAssertEqual(text(a, "notes.txt"), "two!")
        let kept = SyncArchive(side: .a, root: a).list()
        XCTAssertEqual(kept.map(\.path), ["notes.txt"]); XCTAssertEqual(kept.first?.why, .replaced)
        XCTAssertEqual(try String(contentsOf: SyncArchive(side: .a, root: a).url(kept[0]), encoding: .utf8), "one")
        XCTAssertTrue(try compare().isIdle)
    }

    /// Same size, another date: read whole, wherever the change is.
    func testAChangeThatKeepsTheSizeIsSeen() throws {
        try put(a, "n.txt", "one"); try sync()
        try put(a, "n.txt", "two", date: 1_600_000_100)
        XCTAssertEqual(try sync().outcome.replaced, 1); XCTAssertEqual(text(b, "n.txt"), "two")
        try put(b, "n.txt", "two", date: 1_600_000_500)             // only touched
        XCTAssertTrue(try compare().isIdle)
    }

    func testChangedOnBothSidesIsAskedOrTheNewerWins() throws {
        try put(a, "n.txt", "one"); try sync()
        try put(a, "n.txt", "from A", date: 1_600_000_100); try put(b, "n.txt", "from B..", date: 1_600_000_200)
        let p = try compare()
        XCTAssertEqual(p.conflicts.count, 1); XCTAssertTrue(p.isIdle)
        try sync { $0.changedBoth = .newer }
        XCTAssertEqual(text(a, "n.txt"), "from B..")
    }

    func testRemovedOnOneSide() throws {
        for f in ["1", "2", "3"] { try put(a, f, "file " + f) }
        try sync()
        try remove(a, "1")
        XCTAssertEqual(try compare().gone.map(\.file.path), ["1"])
        XCTAssertEqual(files(b), ["1", "2", "3"])
        try sync { $0.removed = .remove }
        XCTAssertEqual(files(b), ["2", "3"])
        XCTAssertEqual(SyncArchive(side: .b, root: b).list().map(\.why), [.removed])
        // Removed here, but changed there meanwhile: nobody decides that alone.
        try remove(b, "2"); try put(a, "2", "file 2, better", date: 1_600_000_100)
        XCTAssertEqual(try compare().gone.map(\.side), [.a])
        try sync { $0.removed = .copyBack }
        XCTAssertEqual(text(b, "2"), "file 2, better")
    }

    /// The question comes back until it is answered, also after another sync.
    func testAnUnansweredRemovalIsNotForgotten() throws {
        try put(a, "x", "x"); try put(a, "y", "y"); try sync()
        try remove(a, "x"); try sync(); try put(a, "z", "z"); try sync()
        XCTAssertEqual(try compare().gone.map(\.file.path), ["x"])
        XCTAssertEqual(files(a), ["y", "z"])
    }

    func testAFileMovedOnOneSideFollowsOnTheOther() throws {
        try put(a, "In/film.mov", "film", big: true); try put(a, "In/note.txt", "a small note"); try put(a, "In/stays", "s"); try sync()
        for f in ["film.mov", "note.txt"] {
            try FileManager.default.createDirectory(at: a.appendingPathComponent("Done"), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: a.appendingPathComponent("In/" + f), to: a.appendingPathComponent("Done/" + f))
        }
        let r = try sync()
        XCTAssertEqual(r.outcome.moved, 2); XCTAssertEqual(r.outcome.copied, 0); XCTAssertEqual(r.plan.toDecide, 0)
        XCTAssertEqual(files(b), ["Done/film.mov", "Done/note.txt", "In/stays"])
        XCTAssertTrue(try compare().isIdle)
    }

    func testDifferingFilesLeftAsTheyAreAreNotAskedAgainUntilTheyChange() throws {
        try put(a, "x", "one"); try put(b, "x", "another")
        XCTAssertEqual(try compare().conflicts.count, 1)
        try SyncJob(task, store).leave([("x", "x")])
        XCTAssertEqual(try compare().toDecide, 0)
        try put(a, "x", "one more", date: 1_600_000_100)
        XCTAssertEqual(try compare().replaces.count, 1)
    }

    func testAnEmptySideIsNotAWishToRemoveEverything() throws {
        try put(a, "x", "x"); try sync()
        try remove(a, "x")
        XCTAssertThrowsError(try compare()) { XCTAssertTrue("\($0)".contains("is empty")) }
        task.direction = .mirrorA
        XCTAssertThrowsError(try SyncRun(a: a, b: b).plan(task.options, SyncFilter(), baseline: nil))
        XCTAssertEqual(files(b), ["x"])
    }

    func testADamagedStateStopsTheSync() throws {
        try put(a, "x", "x"); try sync()
        let dir = store.root.appendingPathComponent(task.id)
        let state = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: dir.path).first { $0.hasPrefix("state-") })
        try Data("damaged".utf8).write(to: dir.appendingPathComponent(state))
        XCTAssertThrowsError(try compare())
    }

    func testStateSurvivesTheDisk() throws {
        var s = SyncBaseline(volumes: ["x", "y"])
        s.learn(.init(path: "a", size: 1, modified: 2.5), .init(path: "a", size: 1, modified: 3))
        s.learn(.init(path: "tab\there\n", size: 1, modified: 2), .init(path: "other", size: 9, modified: 3), differs: true)
        XCTAssertEqual(try SyncBaseline(data: s.data()).entries, s.entries)
    }

    // MARK: Structure

    func testReproduceTheFoldersOfA() throws {
        for n in 1...2 { try put(a, "Show/Season 1/e\(n).mov", "ep \(n)", big: true); try put(b, "Show (2013)/episode \(n).mov", "ep \(n)", big: true) }
        try put(b, "Show (2013)/extra.mov", "extra", big: true); try put(b, "Show (2013)/.DS_Store", "finder")
        try FileManager.default.createDirectory(at: a.appendingPathComponent("Empty/Deep"), withIntermediateDirectories: true)
        // Folders only: the files keep their names.
        let r = try sync { $0.structure = .asA }
        XCTAssertEqual(r.outcome.moved, 3)
        XCTAssertEqual(files(b), ["Show/Season 1/episode 1.mov", "Show/Season 1/episode 2.mov", "Show/Season 1/extra.mov"])
        XCTAssertEqual(files(a), ["Show/Season 1/e1.mov", "Show/Season 1/e2.mov", "Show/Season 1/extra.mov"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathComponent("Empty/Deep").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("Show (2013)").path))
        XCTAssertTrue(try compare().isIdle)
        // Names too.
        try sync { $0.sameNames = true }
        XCTAssertEqual(files(a), files(b))
    }

    func testAOnlyReadSideIsNeverArranged() {
        task.direction = .aToB; task.structure = .asB
        XCTAssertEqual(task.problems.count, 1)
        task.structure = .asA
        XCTAssertEqual(task.problems, [])
    }

    /// One way, A's folders: what only B has is put where it belongs, and not copied to A.
    func testOneWayWithTheFoldersOfA() throws {
        try put(a, "Show/S1/e1.mov", "ep 1", big: true); try put(b, "Show old/e1.mov", "ep 1", big: true); try put(b, "Show old/mine.mov", "mine", big: true)
        try sync { $0.direction = .aToB; $0.structure = .asA }
        XCTAssertEqual(files(a), ["Show/S1/e1.mov"]); XCTAssertEqual(files(b), ["Show/S1/e1.mov", "Show/S1/mine.mov"])
    }

    func testMirror() throws {
        try put(a, "Keep/film.mov", "film", big: true); try put(a, "twice.mov", "film", big: true); try put(a, "doc.txt", "new"); try put(a, "x – y.txt", "dash")
        try put(b, "Old place/film.mov", "film", big: true); try put(b, "doc.txt", "older one"); try put(b, "only here.txt", "b"); try put(b, "x - y.txt", "hyphen!")
        try FileManager.default.createDirectory(at: b.appendingPathComponent("Nothing/In it"), withIntermediateDirectories: true)
        let before = files(a)
        let r = try sync { $0.direction = .mirrorA }
        XCTAssertEqual(files(b), before); XCTAssertEqual(files(a), before)
        XCTAssertEqual(text(b, "doc.txt"), "new"); XCTAssertEqual(text(b, "x – y.txt"), "dash")
        XCTAssertEqual(r.outcome.moved, 1)                          // the film was moved, not copied again
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("Nothing").path))
        XCTAssertEqual(Set(SyncArchive(side: .b, root: b).list().map(\.path)), ["doc.txt", "only here.txt", "x - y.txt"])
        XCTAssertTrue(try compare().isIdle)
    }

    // MARK: Filter

    func testRules() {
        let day = SyncFilter.day("2024-06-15")!
        var f = SyncFilter.Facts(path: "Films/Été/Le Film.MOV", size: 3_000_000_000, modified: day, created: day, now: day.addingTimeInterval(86400 * 10))
        f.tags = ["Red"]; f.permissions = 0o100644
        for (c, want) in [(SyncFilter.Condition(.extension, .is, "mkv, mov"), true), (.init(.extension, .isNot, ".mov"), false), (.init(.name, .contains, "film"), true),
                          (.init(.name, .matches, "le*"), true), (.init(.folder, .startsWith, "films/ete"), true), (.init(.size, .over, "2.9 GB"), true),
                          (.init(.size, .under, "3GB"), false), (.init(.modified, .after, "2024-06-15"), true), (.init(.modified, .before, "2024-06-15"), false),
                          (.init(.modified, .inLastDays, "11"), true), (.init(.created, .notInLastDays, "9"), true), (.init(.tag, .is, "red"), true),
                          (.init(.tag, .isNot, "blue"), true), (.init(.permissions, .is, "644"), true), (.init(.locked, .is, "no"), true)] {
            XCTAssertNil(c.problem); XCTAssertEqual(c.holds(f), want, "\(c)")
        }
        for c in [SyncFilter.Condition(.size, .over, "big"), .init(.size, .is, "3"), .init(.modified, .after, "2024-13-40"), .init(.name, .is, " "), .init(.permissions, .is, "9")] { XCTAssertNotNil(c.problem) }
        let yes = SyncFilter.Condition(.extension, .is, "mov"), no = SyncFilter.Condition(.extension, .is, "srt")
        XCTAssertFalse(SyncFilter.Group(.all, [yes, no]).accepts(f)); XCTAssertTrue(SyncFilter.Group(.any, [yes, no]).accepts(f))
        XCTAssertFalse(SyncFilter.Group(.none, [yes, no]).accepts(f)); XCTAssertTrue(SyncFilter.Group(.all, [yes], groups: [.init(.none, [no]), .init()]).accepts(f))
    }

    /// What a rule leaves out on one side is not "removed" on the other, nor missing.
    func testAFileThatLeavesTheFilterIsLeftAlone() throws {
        try put(a, "x.txt", "small"); try put(a, "y.txt", "y")
        try sync { $0.filter = SyncFilter(leaveOut: ["*.tmp"], rules: .init(.all, [.init(.size, .under, "100")])); $0.removed = .remove; $0.direction = .mirrorA }
        try put(a, "x.txt", String(repeating: "long", count: 100), date: 1_600_000_100)
        try put(b, "keep.tmp", "t")
        let p = try compare()
        XCTAssertTrue(p.isIdle); XCTAssertEqual(p.toDecide, 0)
        XCTAssertEqual(files(b), ["keep.tmp", "x.txt", "y.txt"])
    }

    // MARK: Archive

    func testArchiveKeepsAFewVersionsForSomeTime() {
        let now = Date()
        func e(_ p: String, _ days: Double) -> SyncArchive.Entry { .init(id: "\(p)\(days)", side: .a, path: p, why: .replaced, archived: now.addingTimeInterval(-days * 86400), size: 1) }
        let list = [e("x", 1), e("x", 2), e("X", 3), e("y", 91), e("z", 89)]
        XCTAssertEqual(SyncArchive.expired(list, versions: 2, days: 90, now: now).map(\.path).sorted(), ["X", "y"])
        XCTAssertTrue(SyncArchive.expired(list, versions: 0, days: 0, now: now).isEmpty)
    }

    func testPurgeTouchesOnlyTheArchivesOwnLayout() throws {
        let top = b.appendingPathComponent(SyncArchive.folderName)
        try put(top, "20200101-000000/removed/F/old.txt", "old"); try put(top, "mine/removed/x", "x"); try put(top, "20200101-000000/other/x", "x")
        XCTAssertEqual(SyncArchive(side: .b, root: b).purge(versions: 5, days: 90), 1)
        XCTAssertEqual((FileManager.default.enumerator(atPath: top.path)!.allObjects as! [String]).sorted(),
                       ["20200101-000000", "20200101-000000/other", "20200101-000000/other/x", "mine", "mine/removed", "mine/removed/x"])
    }

    func testRestore() throws {
        try put(a, "d/n.txt", "one"); try sync(); try put(a, "d/n.txt", "two!", date: 1_600_000_100); try sync()
        let run = try SyncRun(a: a, b: b), e = try XCTUnwrap(run.archive(.b).list().first)
        let desk = root.appendingPathComponent("Desk"); try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
        _ = try run.restore(e, to: .folder(desk)); XCTAssertEqual(text(desk, "n.txt"), "one")
        XCTAssertThrowsError(try run.restore(e, to: .folder(desk)))         // never over something there
        _ = try run.restore(e, to: .otherSide); XCTAssertEqual(text(a, "d/n.txt"), "one")
        _ = try run.restore(e, to: .whereItWas); XCTAssertEqual(text(b, "d/n.txt"), "one")
        XCTAssertEqual(run.archive(.b).list().map(\.size), [4]); XCTAssertEqual(run.archive(.a).list().map(\.size), [4])
        XCTAssertThrowsError(try run.restore(e, to: .whereItWas))
    }

    func testNothingIsReplacedOrRemovedThatChangedSinceTheComparison() throws {
        try put(a, "x", "1"); try put(a, "y", "1"); try sync()
        try put(a, "x", "22", date: 1_600_000_100); try remove(a, "y"); task.removed = .remove
        let job = try SyncJob(task, store), plan = try job.compare()
        XCTAssertEqual(plan.replaces.count + plan.removes.count, 2)
        try put(b, "x", "mine", date: 1_600_000_300); try put(b, "y", "mine", date: 1_600_000_300)
        XCTAssertEqual(try job.apply(plan, retryPause: 0).failures.count, 2)
        XCTAssertEqual(text(b, "x"), "mine"); XCTAssertEqual(text(b, "y"), "mine")
        XCTAssertEqual(files(b), ["x", "y"])                               // no partial left
    }

    // MARK: Decisions

    private func decide(_ title: String) throws -> SyncRun.Outcome {
        let job = try SyncJob(task, store)
        var d = job.document(try job.compare())
        d.items = try d.items.flatMap { i -> [SyncDocument.Item] in
            guard i.action.isQuestion else { return [i] }
            return try XCTUnwrap(i.choices(readOnly: task.direction.readOnly).first { $0.title == title }, title).items
        }
        let read = try SyncDocument(json: Data(d.json().utf8))             // what a script could send is as good
        let o = try job.apply(read.plan, retryPause: 0)
        XCTAssertEqual(o.failures.map(\.detail), [])
        return o
    }

    func testDecisions() throws {
        for (title, onA, onB) in [("Keep A", ["n.txt"], ["n.txt"]), ("Keep B", ["n.txt"], ["n.txt"]), ("Keep both", ["n (B).txt", "n.txt"], ["n (B).txt", "n.txt"])] {
            for s in [a, b] { try FileManager.default.removeItem(at: s) }
            task.id = UUID().uuidString; try store.save(task)               // no last sync
            try put(a, "n.txt", "from A"); try put(b, "n.txt", "from B..")
            _ = try decide(title)
            XCTAssertEqual(files(a), onA, title); XCTAssertEqual(files(b), onB, title)
            XCTAssertEqual(text(a, "n.txt"), title == "Keep B" ? "from B.." : "from A"); XCTAssertEqual(text(b, "n.txt"), text(a, "n.txt"))
            XCTAssertEqual(try compare().toDecide, 0, title)
        }
        try put(a, "z", "z"); try sync(); try remove(a, "z")
        XCTAssertEqual(try decide("Copy back to A").copied, 1); XCTAssertEqual(text(a, "z"), "z")
        try remove(b, "z")
        XCTAssertEqual(try decide("Remove on A").removed, 1); XCTAssertNil(text(a, "z"))
    }

    func testNoChoiceWritesOnASideThatIsOnlyRead() {
        for action in SyncDocument.Action.allCases {
            let i = SyncDocument.Item(action: action, a: "a", b: "b", sizeA: 1, sizeB: 1)
            let writesA: Set<SyncDocument.Action> = [.copyBToA, .renameOnA, .replaceOnA, .removeOnA, .folderOnA, .emptyFolderOnA]
            for c in i.choices(readOnly: .a).dropFirst() { XCTAssertTrue(c.items.allSatisfy { !writesA.contains($0.action) }, "\(action): \(c.title)") }
        }
    }

    // MARK: Unattended, check, store

    func testUnattendedStopsBeforeRemovingTooMuch() throws {
        for n in 1...4 { try put(a, "f\(n)", "file \(n)") }
        try sync()
        for n in 1...3 { try remove(a, "f\(n)") }
        task.removed = .remove; task.removeLimit = 2
        XCTAssertThrowsError(try SyncJob(task, store).unattended())
        XCTAssertEqual(files(b).count, 4)
        XCTAssertEqual(store.runs(task.id).first?.failed, 1)
        task.removeLimit = 3
        XCTAssertEqual(try SyncJob(task, store).unattended().outcome.removed, 3)
        XCTAssertEqual(store.runs(task.id).first?.summary, "3 removed")
    }

    func testCheckReadsEverything() throws {
        try put(a, "x", "one"); try put(a, "y", "y"); try sync()
        XCTAssertTrue(try SyncJob(task, store).check().isClean)
        try put(b, "x", "0ne")                                            // same size and date: only reading tells
        let c = try SyncJob(task, store).check()
        XCTAssertEqual(c.different, ["x"]); XCTAssertEqual(c.files, 2)
        XCTAssertEqual(store.runs(task.id).first?.kind, .check)
    }

    func testProgramsBeforeAndAfter() throws {
        let log = root.appendingPathComponent("log"), after = root.appendingPathComponent("after.sh")
        try "#!/bin/sh\necho \"$REPLICA_SYNC $REPLICA_SYNC_COPIED\" > '\(log.path)'\n".write(to: after, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: after.path)
        try put(a, "x", "x"); try sync { $0.after = after.path }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "Library 1\n")
        try put(a, "y", "y"); task.before = "/usr/bin/false"
        let job = try SyncJob(task, store)
        XCTAssertThrowsError(try job.apply(try job.compare()))
        XCTAssertEqual(files(b), ["x"])
    }

    // MARK: Plans left by a script

    private func plan(_ items: [[String: Any]], a x: String? = nil) throws -> SyncDocument {
        try SyncDocument(json: JSONSerialization.data(withJSONObject: ["version": 1, "a": x ?? a.path, "b": b.path, "items": items]))
    }

    func testAPlanLeftIsCarriedOutOnceAndOnlyItsLines() throws {
        for p in ["Film/new.mkv", "Film/old.avi", "Film/other.avi"] { try put(b, p, p) }
        let size = "Film/old.avi".utf8.count
        try store.propose(plan([["action": "remove-on-b", "b": "Film/old.avi", "sizeB": size, "why": "an older version"]]), task, note: "Tidying")
        let p = try XCTUnwrap(store.proposal(task))
        XCTAssertEqual(p.lines, 1); XCTAssertEqual(p.note, "Tidying"); XCTAssertEqual(p.document.task, task.id)
        XCTAssertEqual(p.document.items[0].modified, 1_600_000_000, "a date left out is filled in")
        XCTAssertEqual(files(b), ["Film/new.mkv", "Film/old.avi", "Film/other.avi"], "leaving a plan does nothing")
        let job = try SyncJob(task, store), o = try job.apply(p, p.document, retryPause: 0)
        XCTAssertEqual(o.removed, 1); XCTAssertEqual(o.copied, 0)
        XCTAssertEqual(files(b), ["Film/new.mkv", "Film/other.avi"]); XCTAssertEqual(files(a), [])
        XCTAssertEqual(SyncArchive(side: .b, root: b).list().map(\.path), ["Film/old.avi"])
        XCTAssertNil(store.proposal(task)); XCTAssertNil(store.proposalStamp(task.id))
        XCTAssertThrowsError(try job.apply(p, p.document, retryPause: 0), "it is done once")
    }

    func testAPlanThatDoesNotFitIsRefusedWhole() throws {
        try put(b, "x.mkv", "x"); try put(a, "y.mkv", "y")
        func refused(_ items: [[String: Any]], _ t: SyncTask? = nil, line: UInt = #line) -> [Int?] {
            do { try store.propose(plan(items), t ?? task); XCTFail("taken", line: line); return [] }
            catch let e as SyncDocument.Refused { return e.problems.map(\.item) } catch { return [] }
        }
        let good: [String: Any] = ["action": "remove-on-b", "b": "x.mkv", "sizeB": 1]
        XCTAssertEqual(refused([good, ["action": "remove-on-b", "b": "gone.mkv", "sizeB": 1], ["action": "remove-on-b", "b": "X.MKV ", "sizeB": 1]]), [1, 2])
        XCTAssertEqual(refused([["action": "remove-on-b", "b": "x.mkv", "sizeB": 2]]), [0], "another size")
        XCTAssertEqual(refused([["action": "remove-on-b", "b": "x.mkv", "sizeB": 1, "modified": 5]]), [0], "another date")
        var oneWay = task; oneWay.direction = .bToA
        XCTAssertEqual(refused([good, ["action": "copy-a-to-b", "a": "y.mkv", "b": "y.mkv", "sizeA": 1]], oneWay), [0, 1], "B is only read")
        XCTAssertEqual(refused([]), [])
        XCTAssertThrowsError(try store.propose(plan([good], a: "/elsewhere"), task))
        XCTAssertNil(store.proposalStamp(task.id), "nothing was left")
        // The same folder written another way.
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        XCTAssertEqual(try store.propose(plan([good], a: link.path), task).document.a, try SyncRun(a: a, b: b).a.path)
        // Of other folders than the sync has now.
        try store.propose(plan([good]), task)
        var moved = task; moved.a = root.path
        XCTAssertNil(store.proposal(moved)); XCTAssertNotNil(store.proposal(task))
    }

    func testAPlanLeftWaitsUntilAllOfItIsDone() throws {
        try put(b, "one.mkv", "1"); try put(b, "two.mkv", "2")
        let d = try plan(["one.mkv", "two.mkv"].map { ["action": "remove-on-b", "b": $0, "sizeB": 1] })
        let first = try store.propose(d, task)
        try put(b, "two.mkv", "changed since")
        var o = try SyncJob(task, store).apply(first, first.document, retryPause: 0)
        XCTAssertEqual(o.removed, 1); XCTAssertEqual(o.failures.map(\.path), ["two.mkv"]); XCTAssertEqual(text(b, "two.mkv"), "changed since")
        XCTAssertNotNil(store.proposal(task))
        try put(b, "two.mkv", "2")
        o = try SyncJob(task, store).apply(first, first.document, retryPause: 0)
        XCTAssertEqual(o.removed, 1); XCTAssertEqual(o.failures.count, 0); XCTAssertNil(store.proposal(task))
        // Replaced meanwhile: the one the person looked at is not carried out, and the new one stays.
        try put(b, "three.mkv", "3")
        let three = try plan([["action": "remove-on-b", "b": "three.mkv", "sizeB": 1]])
        let old = try store.propose(three, task), new = try store.propose(three, task)
        XCTAssertThrowsError(try SyncJob(task, store).apply(old, old.document, retryPause: 0))
        XCTAssertFalse(try store.withdraw(task.id, only: old.id)); XCTAssertEqual(store.proposal(task)?.id, new.id)
        XCTAssertEqual(text(b, "three.mkv"), "3")
        XCTAssertTrue(try store.withdraw(task.id)); XCTAssertFalse(try store.withdraw(task.id))
    }

    func testOneRunAtATime() throws {
        let job = try SyncJob(task, store)
        XCTAssertThrowsError(try SyncJob(task, store))
        withExtendedLifetime(job) {}
    }

    func testStore() throws {
        XCTAssertEqual(try store.task("library").id, task.id)
        XCTAssertThrowsError(try store.task("nothing"))
        var bad = task; bad.id = "../x"
        XCTAssertThrowsError(try store.save(bad)); XCTAssertThrowsError(try store.remove("../A"))
        // A task written by an older or terser hand gets the defaults.
        let t = try SyncStore.read(SyncTask.self, Data(#"{"name":"x","a":"/a","b":"/b","direction":"mirror-a","filter":{"leaveOut":["*.db"]}}"#.utf8))
        XCTAssertEqual(t.direction, .mirrorA); XCTAssertEqual(t.manner, SyncRun.Manner()); XCTAssertEqual(t.removed, .ask)
        for bad in [#"{"name":"x","dirction":"mirror-a"}"#, #"{"filter":{"rules":{"conditions":[{"field":"size","op":"over","value":"1","unit":"GB"}]}}}"#, #"{"direction":"both"}"#, "{"] {
            XCTAssertThrowsError(try SyncTask(json: Data(bad.utf8)), bad)
        }
        var full = task; full.schedule.times = [.init(every: .week, at: "02:00", weekdays: [2])]; full.filter.rules = .init(.any, [.init(.size, .over, "1 GB")])
        XCTAssertEqual(try SyncTask(json: Data(SyncStore.text(full).utf8)).schedule, full.schedule)
        try store.remove(task.id)
        XCTAssertTrue(store.tasks().isEmpty)
    }

    func testTagsGoWithTheFile() throws {
        try put(a, "x", "x")
        XCTAssertEqual(setxattr(a.appendingPathComponent("x").path, "com.example.note", "hi", 2, 0, 0), 0)
        chmod(a.appendingPathComponent("x").path, 0o640)
        try sync()
        XCTAssertEqual(getxattr(b.appendingPathComponent("x").path, "com.example.note", nil, 0, 0, 0), 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: b.appendingPathComponent("x").path)[.posixPermissions] as? Int, 0o640)
    }

    // MARK: Schedule

    func testSchedule() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Brussels")!
        func d(_ s: String) -> Date { let f = DateFormatter(); f.calendar = cal; f.timeZone = cal.timeZone; f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"; return f.date(from: s)! }
        typealias T = SyncSchedule.Time
        for (t, from, want) in [(T(every: .day, at: "02:00"), "2026-12-23 11:00", "2026-12-24 02:00"), (T(every: .day, at: "02:00"), "2026-12-23 02:00", "2026-12-24 02:00"),
                                (T(every: .week, at: "18:30", weekdays: [2, 6]), "2026-12-23 11:00", "2026-12-25 18:30"),
                                (T(every: .month, at: "01:00", day: 31), "2027-02-01 00:00", "2027-02-28 01:00"),
                                (T(every: .month, at: "01:00", weekdays: [1], nth: 1), "2026-12-23 11:00", "2027-01-03 01:00"),
                                (T(every: .month, at: "01:00", weekdays: [6], nth: -1), "2026-12-26 00:00", "2027-01-29 01:00"),
                                (T(every: .year, at: "00:00", day: 1, month: 3), "2026-12-23 11:00", "2027-03-01 00:00"),
                                (T(every: .minutes, minutes: 15), "2026-12-23 11:00", "2026-12-23 11:15")] {
            XCTAssertEqual(t.next(after: d(from), cal), d(want), "\(t)")
        }
        // The hour that does not exist in spring still runs, once.
        XCTAssertNotNil(T(every: .day, at: "02:30").next(after: d("2027-03-27 12:00"), cal))
        for t in [T(every: .day, at: "25:00"), T(every: .week, at: "02:00"), T(every: .month, at: "02:00"), T(every: .minutes, minutes: 0)] { XCTAssertNotNil(t.problem) }

        var s = SyncSchedule(); s.times = [T(every: .day, at: "02:00")]
        XCTAssertTrue(s.isDue(last: d("2026-12-22 02:00"), now: d("2026-12-23 09:00"), cal))
        XCTAssertFalse(s.isDue(last: d("2026-12-23 02:00"), now: d("2026-12-23 09:00"), cal))
        s.catchUp = false
        XCTAssertFalse(s.isDue(last: d("2026-12-22 02:00"), now: d("2026-12-23 09:00"), cal))
        XCTAssertTrue(s.isDue(last: d("2026-12-22 02:00"), now: d("2026-12-23 02:01"), cal))
        s.enabled = false
        XCTAssertFalse(s.isDue(last: d("2026-12-22 02:00"), now: d("2026-12-23 02:01"), cal))
    }
}
