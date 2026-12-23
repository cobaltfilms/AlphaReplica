import XCTest
@testable import ReplicaSync
import ReplicaEngine

final class SyncNamesTests: XCTestCase {
    func testWritingOnlyDifferences() {
        for (a, b) in [("5 %", "5%"), ("Show – One", "Show - One"), ("Maybe_Not", "Maybe Not"), ("L’été", "L'ete\u{301}"),
                       ("Film  (2010)", "Film (2010)"), ("The Show_Origins", "the show origins")] {
            XCTAssertEqual(SyncNames.key(a), SyncNames.key(b), "\(a) / \(b)")
        }
        for (a, b) in [("C", "C++"), ("1 01", "10 1"), ("S01E01", "S01E02"), ("Part II", "Part III")] {
            XCTAssertNotEqual(SyncNames.key(a), SyncNames.key(b), "\(a) / \(b)")
        }
        XCTAssertNotEqual(SyncNames.fileKey("a.mov"), SyncNames.fileKey("a.srt"))
    }

    func testResemblances() {
        for (a, b) in [("Un popolo", "Un populo"), ("Show", "Show (2013)"), ("Film (2008)", "Film (2009)")] {
            XCTAssertNotNil(SyncNames.resembles(a, b), "\(a) / \(b)")
        }
        // Remakes, episodes, languages, sizes and sequels are different things.
        for (a, b) in [("Show (1994)", "Show (2020)"), ("Show S01E01", "Show S01E02"), ("Film EN", "Film ES"),
                       ("Film 1080p", "Film 1088p"), ("Film Part II", "Film Part III"), ("Saison 1", "Saison 2")] {
            XCTAssertNil(SyncNames.resembles(a, b), "\(a) / \(b)")
        }
    }
}

final class SyncPlanTests: XCTestCase {
    static let big: UInt64 = 5_000_000
    /// path → contents; a file of contents "big…" is a big one, others are small.
    private func tree(_ files: [String: String], folders: [String] = []) -> SyncTree {
        SyncTree(files: files.sorted { $0.key < $1.key }.map { SyncFile(path: $0.key, size: Self.size($0.value)) }, folders: folders)
    }
    private static func size(_ c: String) -> UInt64 { c.isEmpty ? 0 : c.hasPrefix("big") ? big + UInt64(c.utf8.reduce(0) { $0 + Int($1) }) : 100 + UInt64(c.utf8.count) }

    private func plan(_ a: [String: String], _ b: [String: String], _ change: (inout SyncOptions) -> Void = { _ in }) -> SyncPlan {
        var o = SyncOptions(); change(&o)
        func nfc(_ d: [String: String]) -> [String: String] { Dictionary(uniqueKeysWithValues: d.map { ($0.key.precomposedStringWithCanonicalMapping, $0.value) }) }
        let ca = nfc(a), cb = nfc(b)
        return SyncPlan.make(a: tree(a), b: tree(b), options: o) { side, f in (side == .a ? ca : cb)[f.path].flatMap { $0 == "big?" ? nil : $0 } }
    }
    private func copies(_ p: SyncPlan) -> [String] { p.copies.map { "\($0.from.rawValue): \($0.file.path) > \($0.to)" } }

    /// Mac OS Extended takes "S01E06\u{FEFF} x" and "S01E06 x" for one name; other volumes hold both.
    func testNamesThatAVolumeTakesForOne() {
        XCTAssertEqual(SyncPath.seen("Été/a\u{FEFF}\u{200E}\u{202A}\u{206F}B.srt"), SyncPath.key("été/ab.srt"))
        for c in ["\u{200B}", "\u{00A0}", "\u{2060}", "\u{202F}"] { XCTAssertNotEqual(SyncPath.seen("a\(c)b"), "ab") }   // these count there too
        let odd = "Show/E6\u{FEFF} (x).srt", plain = "Show/E6 (x).srt"
        func plan(_ a: [String: String], _ b: [String: String], hfs: SyncSide? = .a, asA: Bool = false) -> SyncPlan {
            var ta = tree(a), tb = tree(b), o = SyncOptions()
            ta.ignoresInvisible = hfs == .a; tb.ignoresInvisible = hfs == .b
            if asA { o.namesFrom = .a }
            return SyncPlan.make(a: ta, b: tb, options: o) { side, f in (side == .a ? a : b)[f.path] }
        }
        for asA in [false, true] {
            // The same contents: there already. Not copied, not a question.
            for (a, b) in [(odd, plain), (plain, odd)] {
                let p = plan([a: "sub"], [a: "sub", b: "sub"], asA: asA)
                XCTAssertTrue(p.isIdle); XCTAssertEqual(p.toDecide, 0); XCTAssertEqual(p.same, 1)
                XCTAssertEqual(p.duplicates.map(\.file.path), [b]); XCTAssertEqual(p.duplicates.map(\.like), [a])
            }
            // Other contents: a person decides, nothing is copied to a name that is taken.
            let p = plan([odd: "sub"], [odd: "sub", plain: "another"], asA: asA)
            XCTAssertTrue(p.isIdle); XCTAssertEqual(p.held.map(\.file.path), [plain])
            // Both new: one goes, the other waits.
            let q = plan(["Show/z": "z"], ["Show/z": "z", odd: "sub", plain: "another"], asA: asA)
            XCTAssertEqual(q.copies.count, 1); XCTAssertEqual(q.held.count, 1)
            // A volume that holds both gets both.
            XCTAssertEqual(plan([odd: "sub"], [odd: "sub", plain: "sub"], hfs: nil, asA: asA).copies.map(\.to), [plain])
        }
        // Not renamed to what is the same name there.
        XCTAssertTrue(plan([odd: "big1"], [plain: "big1"], hfs: .b, asA: true).isIdle)
        XCTAssertEqual(plan([odd: "big1"], [plain: "big1"], hfs: nil, asA: true).moves.map(\.to), [odd])
        // "Copy to A" of a second copy takes another name when that one is taken.
        let line = SyncDocument(plan([odd: "sub"], [odd: "sub", plain: "sub"]), a: URL(fileURLWithPath: "/a"), b: URL(fileURLWithPath: "/b")).items[0]
        XCTAssertEqual(line.choices().first { $0.title == "Copy to A" }?.items.first?.a, "Show/E6 (x) (B).srt")
    }

    func testBothWays() {
        let p = plan(["x/1.mov": "big1", "x/both.mov": "big0"], ["x/both.mov": "big0", "y/2.mov": "big2"])
        XCTAssertEqual(copies(p), ["a: x/1.mov > x/1.mov", "b: y/2.mov > y/2.mov"])
        XCTAssertEqual(p.same, 1)
        XCTAssertEqual(copies(plan(["1": "big1"], ["2": "big2"]) { $0.only = .b }), ["b: 2 > 2"])
    }

    func testAccentsInTwoUnicodeFormsAndCaseAreOnePath() {
        let p = plan(["Été/a.mov": "big1", "B/b.mov": "big2"], ["E\u{301}te\u{301}/a.mov": "big1", "b/B.mov": "big2"])
        XCTAssertEqual(p.same, 2)
        XCTAssertTrue(p.copies.isEmpty && p.renamed.isEmpty)
    }

    /// `Show` is `Show (2013)` because the films in it are the same: the new episode goes there.
    func testNewFilesGoIntoTheFolderThatCorresponds() {
        let p = plan(["Show/Season 1/e1.mov": "big1", "Show/Season 1/e1.srt": "one", "Show/Season 2/e9.mov": "big9"],
                     ["Show (2013)/Season 1/e1.mov": "big1", "Show (2013)/Season 1/e1.srt": "one", "Show (2013)/extra.mov": "bigX"])
        XCTAssertEqual(copies(p), ["a: Show/Season 2/e9.mov > Show (2013)/Season 2/e9.mov", "b: Show (2013)/extra.mov > Show/extra.mov"])
        XCTAssertEqual(p.renamed.count, 2)
    }

    func testFlatOnOneSide() {
        let p = plan(["S/Season 1/e1.mov": "big1", "S/Season 1/e1.srt": "one", "S/Season 1/e2.mov": "big2"], ["S/e1.mov": "big1", "S/e1.srt": "one"])
        XCTAssertEqual(copies(p), ["a: S/Season 1/e2.mov > S/e2.mov"])
    }

    func testPunctuationAloneIsEnoughForAFolder() {
        XCTAssertEqual(copies(plan(["5 %/n.mov": "big1"], ["5%/o.mov": "big2"])), ["a: 5 %/n.mov > 5%/n.mov", "b: 5%/o.mov > 5 %/o.mov"])
        // Not when this side has both spellings.
        XCTAssertEqual(copies(plan(["5 %/n.mov": "big1", "5%/o.mov": "big2"], ["5%/o.mov": "big2"])), ["a: 5 %/n.mov > 5 %/n.mov"])
    }

    func testLookalikesAreHeldUnlessAsked() {
        let a = ["Il popolo/n.mov": "big1"], b = ["Il populo/o.mov": "big2"]
        let p = plan(a, b)
        XCTAssertTrue(p.copies.isEmpty)
        XCTAssertEqual(p.held.count, 2)
        XCTAssertEqual(plan(a, b) { $0.copySimilar = true }.copies.count, 2)
    }

    func testTwoVersionsAreNeverCopied() {
        let p = plan(["f/a.mov": "big1", "f/x – y.mov": "big3"], ["f/a.mov": "big22", "f/x - y.mov": "big44"]) { $0.copySimilar = true }
        XCTAssertTrue(p.copies.isEmpty)
        XCTAssertEqual(p.conflicts.count, 2)
    }

    /// The same small file in unrelated folders (a cover, a sidecar) is still missing from the other side.
    func testSmallFilesAlikeInUnrelatedFoldersAreCopied() {
        let p = plan(["One/cover.jpg": "same", "One/1.mov": "big1"], ["Two/cover.jpg": "same", "Two/2.mov": "big2"])
        XCTAssertEqual(p.copies.count, 4)
        XCTAssertTrue(p.renamed.isEmpty)
    }

    func testEmptyFilesAreNotTheSameFile() {
        XCTAssertEqual(plan(["a/x.lock": ""], ["b/y.lock": ""]).copies.count, 2)
    }

    func testSameSizeOtherContentsIsCopied() {
        let p = plan(["m/one.mov": "big12"], ["n/two.mov": "big21"])          // one size, two contents
        XCTAssertEqual(p.copies.count, 2)
    }

    func testSecondCopyOfABigFile() {
        let p = plan(["m/one.mov": "big1", "old/one.mov": "big1"], ["m/one.mov": "big1"])
        XCTAssertTrue(p.copies.isEmpty)
        XCTAssertEqual(p.duplicates.map(\.file.path), ["old/one.mov"])
    }

    /// Two files here, one place there: the second is held, and the one there keeps its counterpart.
    func testANameTakenByAnotherFileIsHeld() {
        let p = plan(["S/Season 1/e1.mov": "big1", "S/Season 1/cover.jpg": "new one", "S/cover.jpg": "old"], ["S/e1.mov": "big1", "S/cover.jpg": "old"])
        XCTAssertEqual(p.held.map(\.file.path), ["S/Season 1/cover.jpg"])
        XCTAssertTrue(p.copies.isEmpty && p.conflicts.isEmpty)
        // The same file twice here is a second copy, however small.
        let q = plan(["S/e1.mov": "big1", "S (2013)/n.pdf": "doc", "S/n.pdf": "doc"], ["S (2013)/e1.mov": "big1", "S (2013)/n.pdf": "doc"])
        XCTAssertEqual(q.duplicates.map(\.file.path), ["S/n.pdf"])
        XCTAssertTrue(q.held.isEmpty && q.copies.isEmpty)
    }

    func testUnreadableFilesAreHeld() {
        let p = plan(["m/one.mov": "big?"], ["n/two.mov": "big?"])
        XCTAssertTrue(p.copies.isEmpty)
        XCTAssertEqual(p.held.count, 2)
    }

    func testNamesFrom() {
        let a = ["Show/Season 1/e1.mov": "big1", "Show/n.mov": "big3"], b = ["Show (2013)/e1.mov": "big1", "Show (2013)/o.mov": "big2"]
        let p = plan(a, b) { $0.namesFrom = .a }
        XCTAssertEqual(p.moves.map(\.to), ["Show/Season 1/e1.mov", "Show/Season 1/o.mov"])
        XCTAssertEqual(p.moves.map(\.side), [.b, .b])
        XCTAssertTrue(p.renamed.isEmpty)
    }

    /// Replays the inventories of two real libraries, kept out of the repository:
    /// REPLICA_SYNC_LISTS=<A.tsv>:<B.tsv> (path, f|d, size). Equal sizes stand for equal contents.
    func testRealLists() throws {
        guard let lists = ProcessInfo.processInfo.environment["REPLICA_SYNC_LISTS"]?.split(separator: ":"), lists.count == 2 else { throw XCTSkip("set REPLICA_SYNC_LISTS") }
        let skipped = [".tonidodb", ".DS_Store", "._", "System_Backups/", ".Carbon Copy", "Icon"]
        let trees = try lists.map { list -> SyncTree in
            var files: [SyncFile] = [], folders: [String] = []
            for line in try String(contentsOfFile: String(list), encoding: .utf8).split(separator: "\n") {
                let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard c.count >= 3, !skipped.contains(where: { c[0].hasPrefix($0) || SyncPath.name(c[0]).hasPrefix($0) }) else { continue }
                if c[1] == "d" { folders.append(c[0]) } else { files.append(SyncFile(path: c[0], size: UInt64(c[2])!)) }
            }
            return SyncTree(files: files, folders: folders)
        }
        let (a, b) = (trees[0], trees[1])
        let began = Date()
        let p = SyncPlan.make(a: a, b: b) { _, f in "\(f.size)" }
        print("LIST a=\(a.files.count) b=\(b.files.count) same=\(p.same) renamed=\(p.renamed.count) dup=\(p.duplicates.count) conflicts=\(p.conflicts.count) held=\(p.held.count)",
              "a>b=\(p.copies.filter { $0.from == .a }.count) \(ByteCount.format(p.bytes(from: .a))) b>a=\(p.copies.filter { $0.from == .b }.count) \(ByteCount.format(p.bytes(from: .b))) in \(Date().timeIntervalSince(began)) s")
        for c in p.copies where c.elsewhere { print("INTO \(c.from.rawValue): \(c.file.path)  ==>  \(c.to)") }
        for c in p.conflicts { print("TWO \(c.a.path) | \(c.b.path) | \(c.why)") }
        for h in p.held { print("HELD \(h.side.rawValue): \(h.file.path) | \(h.like) | \(h.why)") }
        for d in p.duplicates { print("DUP \(d.side.rawValue): \(d.file.path) | \(d.like)") }
        for c in p.copies { print("COPY \(c.from.rawValue) \(c.file.size) \(c.file.path)") }
        // Every file has exactly one fate.
        XCTAssertEqual(2 * p.renamed.count + 2 * p.conflicts.count + p.duplicates.count + p.held.count + p.copies.count + 2 * p.same, a.files.count + b.files.count)

        // Carried out on paper, every way of doing it leaves nothing to do a second time.
        let ways: [(String, @Sendable (inout SyncOptions) -> Void)] = [
            ("keep", { _ in }), ("folders of A", { $0.foldersFrom = .a }), ("names of A", { $0.namesFrom = .a }), ("folders of B", { $0.foldersFrom = .b }), ("mirror of A", { $0.mirror = .a })]
        DispatchQueue.concurrentPerform(iterations: ways.count) { n in
            var o = SyncOptions(); ways[n].1(&o)
            let name = ways[n].0, began = Date()
            func plan(_ x: SyncTree, _ y: SyncTree) -> SyncPlan { SyncPlan.make(a: x, b: y, options: o) { _, f in "\(f.size)" } }
            let p = plan(a, b), (x, y) = Self.done(p, a, b)
            // A small file twice on one side is a second copy only while its folders are not arranged yet.
            let next = plan(x, y), (x2, y2) = Self.done(next, x, y), again = plan(x2, y2)
            print("PAPER \(name): moves=\(p.moves.count) copies=\(p.copies.count) replaces=\(p.replaces.count) removes=\(p.removes.count) folders=+\(p.newFolders.count)-\(p.oldFolders.count) ask=\(p.toDecide);",
                  "second run \(next.moves.count) moves, \(next.copies.count) copies; \(Int(Date().timeIntervalSince(began))) s")
            XCTAssertEqual(next.moves.count + next.replaces.count + next.removes.count, 0, name); XCTAssertLessThan(next.copies.count, 10, name)
            XCTAssertEqual(again.copies.count + again.moves.count + again.replaces.count + again.removes.count, 0, name)
            if o.mirror != nil { XCTAssertEqual(Set(x.files.map { SyncPath.key($0.path) }), Set(y.files.map { SyncPath.key($0.path) })) }
        }
    }

    /// The two trees once `p` is carried out.
    static func done(_ p: SyncPlan, _ a: SyncTree, _ b: SyncTree) -> (SyncTree, SyncTree) {
        var files: [SyncSide: [String: SyncFile]] = [:]
        for (s, t) in [(SyncSide.a, a), (.b, b)] { files[s] = Dictionary(uniqueKeysWithValues: t.files.map { ($0.disk, $0) }) }
        func put(_ s: SyncSide, _ to: String, _ f: SyncFile) {
            XCTAssertNil(files[s]![to], "\(to) is taken"); files[s]![to] = SyncFile(path: to, size: f.size, modified: f.modified)
        }
        for m in p.moves { XCTAssertNotNil(files[m.side]!.removeValue(forKey: m.file.disk), m.file.disk); put(m.side, m.to, m.file) }
        for r in p.replaces { XCTAssertNotNil(files[r.from.other]!.removeValue(forKey: r.target.disk)); put(r.from.other, r.target.disk, r.file) }
        for c in p.copies { XCTAssertNotNil(files[c.from]![c.file.disk], c.file.disk); put(c.from.other, c.to, c.file) }
        for r in p.removes { XCTAssertNotNil(files[r.side]!.removeValue(forKey: r.file.disk)) }
        func tree(_ s: SyncSide) -> SyncTree {
            SyncTree(files: files[s]!.values.sorted { $0.path < $1.path }, folders: p.newFolders.filter { $0.side == s }.map(\.path))
        }
        return (tree(.a), tree(.b))
    }
}

final class SyncRunTests: XCTestCase {
    /// However many folders are listed at once: the same tree, in the same order, and the count told.
    func testListingSeveralAtOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<40 {
            let d = root.appendingPathComponent("F\(i % 7)/S\(i % 5)/deep \(i)")
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            for n in 0..<(i % 4) { try Data("x".utf8).write(to: d.appendingPathComponent("\(n).txt")) }
        }
        final class Seen: @unchecked Sendable { let lock = NSLock(); var most = 0, folders = 0 }
        let one = try SyncTree.scan(root, SyncFilter(leaveOut: ["F3"]), atOnce: 1)
        XCTAssertEqual(one.files.map(\.path), one.files.map(\.path).sorted())
        XCTAssertFalse(one.files.isEmpty)
        for i in 0..<20 {
            let seen = Seen()
            let many = try SyncTree.scan(root, SyncFilter(leaveOut: ["F3"]), atOnce: 8, oneByOne: i % 2 == 0, listed: { n, _ in seen.lock.withLock { seen.most = max(n, seen.most); seen.folders += 1 } })
            XCTAssertEqual(many.files, one.files); XCTAssertEqual(many.folders, one.folders); XCTAssertEqual(many.leftOut, one.leftOut)
            XCTAssertEqual(seen.most, one.files.count); XCTAssertEqual(seen.folders, one.folders.count)
        }
        for x in [true, false] { XCTAssertThrowsError(try SyncTree.scan(root, SyncFilter(), atOnce: 8, oneByOne: x, cancelled: { true })) }
        // A folder that cannot be listed stops it all: what it holds would look missing.
        let shut = root.appendingPathComponent("F1/S1/deep 1")
        XCTAssertEqual(chmod(shut.path, 0), 0); defer { chmod(shut.path, 0o755) }
        // Twice: the first leaves no lock behind.
        for _ in 0..<2 { XCTAssertThrowsError(try SyncTree.scan(root, SyncFilter(), atOnce: 8, oneByOne: true)) }
        XCTAssertThrowsError(try SyncTree.scan(root, SyncFilter(), atOnce: 8, oneByOne: false))
    }

    private var root: URL!
    private var a: URL { root.appendingPathComponent("A") }
    private var b: URL { root.appendingPathComponent("B") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID())")
        for u in [a, b] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func put(_ side: URL, _ path: String, _ seed: UInt8, _ size: Int = 4 << 20) throws {
        let u = side.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) ^ seed }).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: u.path)
    }
    /// Every path (hidden ones too) with its contents' digest.
    private func contents(_ side: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        for case let p as String in FileManager.default.enumerator(atPath: side.path)! {
            let u = side.appendingPathComponent(p)
            var dir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &dir)
            out[p] = dir.boolValue ? "folder" : try SyncDigest.of(u, size: 0, full: true)
        }
        return out
    }

    func testCompareWritesNothingAndApplyCompletesBothSides() throws {
        try put(a, "Show/Season 1/e1.mov", 1); try put(a, "Show/Season 1/e2.mov", 2)
        try put(b, "Show (2013)/Season 1/e1.mov", 1); try put(b, "Other/o.mov", 3)
        try put(a, "v/two.mov", 4); try put(b, "v/two.mov", 5, 3 << 20)
        let before = (try contents(a), try contents(b))
        let run = try SyncRun(a: a, b: b)
        let plan = try run.plan()
        XCTAssertEqual(try contents(a), before.0); XCTAssertEqual(try contents(b), before.1)

        let o = try run.apply(plan, retryPause: 0)
        XCTAssertEqual(o.failures.map(\.detail), [])
        XCTAssertEqual(o.copied, 2)
        var wantB = before.1; wantB["Show (2013)/Season 1/e2.mov"] = before.0["Show/Season 1/e2.mov"]
        var wantA = before.0; wantA["Other"] = "folder"; wantA["Other/o.mov"] = before.1["Other/o.mov"]
        XCTAssertEqual(try contents(a), wantA)                     // nothing else, no partial left
        XCTAssertEqual(try contents(b), wantB)
        let date = try FileManager.default.attributesOfItem(atPath: a.appendingPathComponent("Other/o.mov").path)[.modificationDate] as? Date
        XCTAssertEqual(date, Date(timeIntervalSince1970: 1_600_000_000))
        let again = try run.plan()
        XCTAssertTrue(again.copies.isEmpty)
        XCTAssertEqual(again.conflicts.count, 1)
    }

    func testNeverReplacesWhatAppearedMeanwhile() throws {
        try put(a, "x.mov", 1); try put(a, "gone/y.mov", 2)
        let run = try SyncRun(a: a, b: b)
        let plan = try run.plan()
        try put(b, "x.mov", 9)
        try put(a, "gone/y.mov", 3, 1000)                          // changed since the comparison
        let mine = try contents(b)["x.mov"]
        let o = try run.apply(plan, retryPause: 0)
        XCTAssertEqual(o.failures.count, 2)
        XCTAssertEqual(try contents(b)["x.mov"], mine)
        XCTAssertNil(try contents(b)["gone/y.mov"])
    }

    func testNamesFromRenamesOnTheOtherSideOnly() throws {
        try put(a, "Show/Season 1/e1.mov", 1); try put(b, "Show (2013)/e1.mov", 1); try put(b, "Show (2013)/new.mov", 2)
        let before = try contents(a)
        let run = try SyncRun(a: a, b: b)
        var opt = SyncOptions(); opt.namesFrom = .a
        let o = try run.apply(try run.plan(opt), retryPause: 0)
        XCTAssertEqual(o.moved, 2); XCTAssertEqual(o.failures.count, 0)
        XCTAssertEqual(try contents(b)["Show/Season 1/e1.mov"], before["Show/Season 1/e1.mov"])
        XCTAssertNotNil(try contents(b)["Show/Season 1/new.mov"])  // the folder it was in has become that one
        XCTAssertNil(try contents(b)["Show (2013)"])
        XCTAssertEqual(try contents(a)["Show/Season 1/e1.mov"], before["Show/Season 1/e1.mov"])
    }

    func testRenameNeverReplaces() throws {
        try put(a, "1", 1, 10); try put(a, "2", 2, 10)
        let before = try contents(a)
        XCTAssertThrowsError(try VerifiedFileCopy.renameExclusive(a.appendingPathComponent("1"), a.appendingPathComponent("2")))
        XCTAssertEqual(try contents(a), before)
    }

    // MARK: Scripts

    /// A script reads the plan, takes a line out, settles another, and gives it back.
    func testAPlanEditedByAScriptIsCarriedOut() throws {
        try put(a, "1.mov", 1); try put(a, "2.mov", 2); try put(a, "v.mov", 3); try put(b, "v.mov", 4, 3 << 20)
        let run = try SyncRun(a: a, b: b)
        var d = SyncDocument(try run.plan(), a: run.a, b: run.b)
        XCTAssertEqual(d.items.map(\.action), [.copyAToB, .copyAToB, .twoVersions])
        d.items.remove(at: 1)
        d.items[1].action = .copyAToB; d.items[1].b = "v (A).mov"
        let read = try SyncDocument(json: Data(d.json().utf8))
        XCTAssertEqual(read.items, d.items)
        XCTAssertEqual(read.bytesAToB, 8 << 20)
        let o = try run.apply(run.remaining(read.plan).plan, retryPause: 0)
        XCTAssertEqual(o.copied, 2); XCTAssertEqual(o.failures.count, 0)
        XCTAssertEqual(Set(try contents(b).keys), ["1.mov", "v.mov", "v (A).mov"])
        // Given again, there is nothing left to do.
        let again = run.remaining(read.plan)
        XCTAssertEqual(again.done, 2); XCTAssertTrue(again.plan.copies.isEmpty)
    }

    func testAPlanIsReadStrictly() throws {
        func problems(_ s: String) -> [SyncDocument.Problem] {
            do { _ = try SyncDocument(json: Data(s.utf8)); return [] } catch { return (error as? SyncDocument.Refused)?.problems ?? [] }
        }
        func item(_ s: String) -> [SyncDocument.Problem] { problems(#"{"version":1,"a":"/a","b":"/b","items":[\#(s)]}"#) }
        XCTAssertEqual(item(#"{"action":"copy-a-to-b","a":"x","b":"y/x","sizeA":1}"#), [])
        for bad in [#"{"action":"delete","a":"x"}"#, #"{"action":"copy-a-to-b","a":"x","b":"../x","sizeA":1}"#,
                    #"{"action":"copy-a-to-b","a":"/x","b":"x","sizeA":1}"#, #"{"action":"copy-a-to-b","a":"x","b":"x"}"#,
                    #"{"action":"copy-a-to-b","a":"x","b":"x","sizeA":-1}"#, #"{"action":"copy-a-to-b","a":"x","b":"x","sizeA":1,"force":true}"#,
                    #"{"action":"copy-a-to-b","a":"x","b":"z","sizeA":1},{"action":"copy-a-to-b","a":"y","b":"Z","sizeA":1}"#] {
            XCTAssertEqual(item(bad).count, 1, bad)
        }
        XCTAssertEqual(problems(#"{"version":2,"a":"a","b":"/b","itemz":[]}"#).count, 4)
        XCTAssertEqual(problems("{").count, 1)
    }

    func testSchemaMatchesTheReader() throws {
        let top = try XCTUnwrap(SyncDocument.schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(top.keys), SyncDocument.keys)
        let items = (top["items"] as? [String: Any])?["items"] as? [String: Any]
        XCTAssertEqual(Set((items?["properties"] as? [String: Any] ?? [:]).keys), SyncDocument.itemKeys)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(SyncDocument.schema))
    }

    func testRefusals() throws {
        XCTAssertThrowsError(try SyncRun(a: a, b: a))
        XCTAssertThrowsError(try SyncRun(a: root, b: b))
        XCTAssertThrowsError(try SyncRun(a: a, b: root.appendingPathComponent("absent")))
    }

    func testSameSizeAtOnePathIsSeenOnlyWhenRead() throws {
        try put(a, "x.mov", 1); try put(b, "x.mov", 2)
        let run = try SyncRun(a: a, b: b)
        XCTAssertEqual(try run.plan().same, 1)
        var o = SyncOptions(); o.checkSame = true
        XCTAssertEqual(try run.plan(o).conflicts.count, 1)
    }
}
