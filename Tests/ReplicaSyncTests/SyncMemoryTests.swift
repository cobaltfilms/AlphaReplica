import XCTest
@testable import ReplicaSync
import ReplicaEngine

/// The folders of a network volume, remembered between comparisons: never another tree than a full listing gives.
final class SyncMemoryTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("syncmemory-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private var tick = 1_600_000_000.0
    private func put(_ path: String, _ text: String) throws {
        let u = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let new = !FileManager.default.fileExists(atPath: u.path)
        if new { try Data(text.utf8).write(to: u); return }
        let h = try FileHandle(forWritingTo: u); try h.truncate(atOffset: 0); try h.write(contentsOf: Data(text.utf8)); try h.close()
    }
    /// Folders changed just now get an older date of their own, as if some time had gone by.
    private func age() throws {
        for case let u as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])! + [root!] where u.hasDirectoryPath || u == root {
            let d = try FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as! Date
            if d.timeIntervalSince1970 > 1_700_000_000 { tick += 1; try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tick)], ofItemAtPath: u.path) }
        }
    }
    private func scan(_ m: SyncMemory?, _ f: SyncFilter = SyncFilter()) throws -> SyncTree { try SyncTree.scan(root, f, memory: m) }
    /// As the next comparison finds it on the disk of this Mac.
    private func next(_ m: SyncMemory, now: Date = Date(), relist: Bool = false) throws -> SyncMemory { try XCTUnwrap(SyncMemory(data: m.data(), now: now, relist: relist)) }
    private func same(_ x: SyncTree, _ y: SyncTree, line: UInt = #line) {
        XCTAssertEqual(x.files.map(\.disk), y.files.map(\.disk), line: line); XCTAssertEqual(x.files.map(\.size), y.files.map(\.size), line: line)
        for (p, q) in zip(x.files, y.files) { XCTAssertEqual(p.modified!.timeIntervalSince1970, q.modified!.timeIntervalSince1970, accuracy: 0.0001, line: line) }
        XCTAssertEqual(x.folders, y.folders, line: line); XCTAssertEqual(x.leftOut, y.leftOut, line: line)
    }

    func testOnlyWhatChangedIsListedAgain() throws {
        for i in 0..<30 { for n in 0..<3 { try put("F\(i % 3)/S\(i)/\(n).txt", "\(i) \(n)") } }
        try age()
        var m = SyncMemory()
        same(try scan(m), try scan(nil)); XCTAssertEqual(m.asked, 34); XCTAssertEqual(m.count, 34)
        m = try next(m)
        same(try scan(m), try scan(nil)); XCTAssertEqual([m.asked, m.recalled], [0, 34])
        // Written in place: the folder's date says nothing, the file's own size and date do.
        try put("F1/S4/1.txt", "longer than it was"); try age()
        m = try next(m)
        let t = try scan(m)
        same(t, try scan(nil)); XCTAssertEqual(m.asked, 0); XCTAssertEqual(t.files.first { $0.path == "F1/S4/1.txt" }?.size, 18)
        // One added, one removed, one folder renamed.
        try put("F0/S3/new.txt", "x"); try FileManager.default.removeItem(at: root.appendingPathComponent("F2/S5/0.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("F1/S7"), to: root.appendingPathComponent("F1/moved")); try age()
        m = try next(m)
        same(try scan(m), try scan(nil)); XCTAssertEqual(m.asked, 4); XCTAssertEqual(m.count, 34)
        // A filter set later sees everything; what it leaves out is not asked about.
        m = try next(m)
        let f = SyncFilter(leaveOut: ["F2", "2.txt"], rules: .init(.all, [.init(.size, .under, "10")]))
        same(try scan(m, f), try scan(nil, f)); XCTAssertEqual(m.asked, 0)
    }

    /// Any changes, in any order: always what a full listing gives.
    func testSameAsAFullListingWhateverHappens() throws {
        var g = SystemRandomNumberGenerator(), m = SyncMemory(), recalled = 0
        func some(_ n: Int) -> Int { Int.random(in: 0..<n, using: &g) }
        for i in 0..<40 { try put("a\(i % 4)/b\(i % 7)/é\(i).txt", "\(i)") }
        for round in 0..<40 {
            for _ in 0..<some(4) {
                let p = "a\(some(4))/b\(some(7))", u = root.appendingPathComponent(p), all = (try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []
                switch some(6) {
                case 0: try put(p + "/n\(some(50)).txt", String(repeating: "x", count: some(30)))
                case 1: if let x = all.randomElement() { try FileManager.default.removeItem(at: u.appendingPathComponent(x)) }
                case 2: try? FileManager.default.moveItem(at: u, to: root.appendingPathComponent("a\(some(4))/moved\(round)"))
                case 3: if let x = all.randomElement(), x.hasSuffix(".txt") { try? put(p + "/" + x, String(repeating: "y", count: some(40))) }
                case 4: if let x = all.randomElement(), x.hasSuffix(".txt") {     // a file becomes a folder of the same name
                    try FileManager.default.removeItem(at: u.appendingPathComponent(x)); try put(p + "/" + x + "/in.txt", "z") }
                default: try? FileManager.default.createDirectory(at: u.appendingPathComponent("empty\(some(9))"), withIntermediateDirectories: true)
                }
            }
            if some(3) > 0 { try age() }
            m = try next(m)
            same(try scan(m), try scan(nil))
            recalled += m.recalled
        }
        XCTAssertGreaterThan(recalled, 300); XCTAssertTrue(m.isTrusted)
    }

    func testNotReliedOn() throws {
        try put("d/one.txt", "1")
        var m = SyncMemory()
        _ = try scan(m)
        m = try next(m); _ = try scan(m)
        XCTAssertEqual([m.asked, m.recalled], [2, 0], "a folder changed a moment ago is listed again")
        try age(); m = SyncMemory(); _ = try scan(m)
        m = try next(m, now: Date().addingTimeInterval(15 * 86400)); _ = try scan(m)
        XCTAssertEqual(m.asked, 2, "after two weeks everything is listed again")
        // A volume that does not date its folders: found out when all is listed, and never relied on again.
        m = SyncMemory(); _ = try scan(m)
        let d = root.appendingPathComponent("d").path, date = try FileManager.default.attributesOfItem(atPath: d)[.modificationDate]!
        try put("d/two.txt", "2"); try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: d)
        m = try next(m, relist: true); same(try scan(m), try scan(nil)); XCTAssertFalse(m.isTrusted)
        m = try next(m); same(try scan(m), try scan(nil)); XCTAssertEqual([m.asked, m.recalled], [2, 0])
        // Damaged: as if there was none.
        var data = m.data(); XCTAssertNotNil(SyncMemory(data: data))
        data[data.count / 2] ^= 1; XCTAssertNil(SyncMemory(data: data)); XCTAssertNil(SyncMemory(data: Data())); XCTAssertNil(SyncMemory(data: data.prefix(20)))
        XCTAssertNotEqual(PathBytes("\u{e9}"), PathBytes("e\u{301}"))
    }

    /// Stopped half way: what was listed is not listed again.
    func testAStopLosesNothing() throws {
        for i in 0..<60 { try put("F\(i)/x.txt", "x") }
        try age()
        final class Count: @unchecked Sendable { let l = NSLock(); var n = 0; func up() -> Int { l.withLock { n += 1; return n } }; var now: Int { l.withLock { n } } }
        let c = Count()
        var m = SyncMemory()
        XCTAssertThrowsError(try SyncTree.scan(root, SyncFilter(), memory: m, cancelled: { c.now >= 30 }, listed: { _, _ in _ = c.up() }))
        XCTAssertGreaterThanOrEqual(m.count, 30); XCTAssertLessThan(m.count, 61)
        let had = m.count
        m = try next(m)
        same(try scan(m), try scan(nil)); XCTAssertEqual(m.recalled, had); XCTAssertEqual(m.asked, 61 - had)
    }

    /// Through a saved sync: kept beside its state; a check lists everything again.
    func testInASavedSync() throws {
        for s in ["A", "B"] { for i in 0..<5 { try put("\(s)/F\(i)/x.txt", "x") } }
        try put("A/F1/only.txt", "1"); try age()
        let store = SyncStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("syncmemory-store-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: store.root) }
        let t = SyncTask(name: "L", a: root.path + "/A", b: root.path + "/B")
        try store.save(t)
        func files() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: store.root.path + "/" + t.id).filter { $0.hasPrefix("tree-") }.count }
        do { let j = try SyncJob(t, store); _ = try j.compare() }
        XCTAssertEqual(try files(), 0, "disks of this Mac need none")
        for _ in 0..<2 {
            let j = try SyncJob(t, store); j.remembersAll = true
            XCTAssertEqual(try j.compare().copies.map(\.to), ["F1/only.txt"])
        }
        XCTAssertEqual(try files(), 2)
        let j = try SyncJob(t, store); j.remembersAll = true
        let o = try j.apply(try j.compare(), retryPause: 0); XCTAssertEqual(o.copied, 1)
        XCTAssertTrue(try j.compare().isIdle); XCTAssertTrue(try j.check().isClean)
    }

    func testBigOneIsQuick() throws {
        let m = SyncMemory(), old = Int64(1_600_000_000) * 1_000_000_000
        for f in 0..<12_600 { m.learn("Folder \(f)", date: old, items: (0..<10).map { .init(name: "A file of some length \($0).mkv", kind: .file, size: 1, modified: 2, created: 3) }, listed: true) }
        m.finish(whole: true)
        let start = Date(), d = m.data(), back = try XCTUnwrap(SyncMemory(data: d))
        XCTAssertEqual(back.count, 12_600); XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        print("memory of 126000 files: \(d.count) bytes, \(Date().timeIntervalSince(start)) s")
    }
}
private func + (e: FileManager.DirectoryEnumerator, more: [URL]) -> [Any] { e.allObjects + more }
