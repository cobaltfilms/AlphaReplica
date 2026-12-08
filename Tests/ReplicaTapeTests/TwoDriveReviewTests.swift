import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaEngine
import ReplicaMHL

// The review of the two-drive tape code (2026-12-07): the reviewer's probes (D1–D6, D8, D11, L1, L2,
// S1, M1, E1) and the reproductions of its findings, as tests. SPEC § 3.8, "Review of the two-drive code".

final class ReviewBox<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; f(&v) }
}

/// A simulated library whose drives can be made to misbehave: a tape that "leaves" (its mount checks
/// fail from then on), an index sync, a mount or an unmount that fails. Every call is logged.
final class MisbehavingDriver: TapeDriver {
    let inner: FolderTapeDriver
    let calls = ReviewBox<[String]>([])
    let gone = ReviewBox<Set<String>>([])
    let failSync = ReviewBox<Set<String>>([])
    let failUnmount = ReviewBox<Set<String>>([])
    let failMount = ReviewBox<Set<String>>([])
    /// Called before each chunk read (path, offset) and after each file written (path, destination).
    var onChunk: ((String, UInt64) -> Void)?
    var onFile: ((String, Int) -> Void)?
    init(_ inner: FolderTapeDriver) { self.inner = inner }
    func log(_ s: String) { calls.mutate { $0.append(s) } }

    var name: String { inner.name }
    func drives() throws -> [TapeDrive] { try inner.drives() }
    func tapeInfo(in drive: String) throws -> TapeInfo? { log("info \(drive)"); return try inner.tapeInfo(in: drive) }
    func format(drive: String, _ format: TapeFormat) throws { log("format \(drive) \(format.name)"); try inner.format(drive: drive, format) }
    func mount(drive: String, readOnly: Bool) throws -> URL {
        log("mount \(drive) \(readOnly ? "ro" : "rw")")
        if failMount.value.contains(drive) { throw TapeError("test: drive \(drive) could not be mounted") }
        return try inner.mount(drive: drive, readOnly: readOnly)
    }
    func unmount(drive: String) throws {
        log("unmount \(drive)")
        if failUnmount.value.contains(drive) { throw TapeError("test: drive \(drive) could not be unmounted") }
        try inner.unmount(drive: drive)
    }
    func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {
        if gone.value.contains(drive) { throw TapeError.mountGone(drive, tape, "test: LTFS is not mounted there any more") }
        try inner.verifyMount(drive: drive, root: root, tape: tape, writable: writable)
    }
    func syncIndex(drive: String) throws {
        log("sync \(drive)")
        if failSync.value.contains(drive) { throw TapeError("test: setxattr ltfs.sync failed: Input/output error") }
    }
    func preflight() -> [PreflightCheck] { [] }
    func holder(of drive: String) -> DriveHolder? { inner.holder(of: drive) }
    func claim(drive: String) throws { try inner.claim(drive: drive) }
    func release(drive: String) { inner.release(drive: drive) }
    var canEjectBlank: Bool { inner.canEjectBlank }
    func copyHooks(for drives: [String]) -> CopyTestHooks? {
        var h = inner.copyHooks(for: drives) ?? CopyTestHooks()
        let before = h.beforeChunk, after = h.afterFileWritten
        h.beforeChunk = { [weak self] p, o in try before?(p, o); self?.onChunk?(p, o) }
        h.afterFileWritten = { [weak self] p, d, u in after?(p, d, u); self?.onFile?(p, d) }
        return h
    }
}

class ReviewCase: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-review-two-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let e = FileManager.default.enumerator(atPath: root.path) {
            while let p = e.nextObject() as? String { chmod(root.appendingPathComponent(p).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func film(_ name: String, files: Int, size: Int = 60_000) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(size + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 5)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }
    func bytes(_ u: URL) -> UInt64 {
        var t: UInt64 = 0
        let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let f = e?.nextObject() as? URL { if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true { t += UInt64(v.fileSize ?? 0) } }
        return t
    }
    func unit(_ name: String, files: Int, size: Int = 60_000) throws -> TapeSession.Unit {
        let u = try film(name, files: files, size: size)
        return TapeSession.Unit(name: name, source: u, pathOnTape: name, bytes: bytes(u))
    }
    var library: URL { root.appendingPathComponent("library") }
    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite")) }
    var options: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }
    func session(_ d: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: d, catalog: cat); s.holdFullSpeed = false; s.mountRetryPause = 0.01; return s
    }
    /// Two formatted tapes A (drive 0) and B (drive 1).
    func twoTapes(_ a: String = "ARCLTO8_201", _ b: String = "ARCLTO8_202") throws -> FolderTapeDriver {
        let d = FolderTapeDriver(library: library, driveCount: 2)
        d.load(nil, in: "0"); d.load(nil, in: "1")
        try d.format(drive: "0", name: a, serial: "000201")
        try d.format(drive: "1", name: b, serial: "000202")
        return d
    }
    func tree(_ u: URL) -> [String] {
        var out: [String] = []
        let e = FileManager.default.enumerator(atPath: u.path)
        while let p = e?.nextObject() as? String { out.append(p) }
        return out.sorted()
    }
    func exists(_ relative: String) -> Bool { FileManager.default.fileExists(atPath: library.appendingPathComponent(relative).path) }
    let targets = [TapeSession.Target(tape: "ARCLTO8_201", drive: "0"), .init(tape: "ARCLTO8_202", drive: "1")]
}

/// `writeDuplicate` against `write`'s guarantees, per tape.
final class DuplicateReviewTests: ReviewCase {
    /// D1. Tape B leaves its drive in the middle of the first item (the watch sees it, the gate drops
    /// it): A is written whole, read back and sealed; B fails both items, nothing of it catalogued,
    /// no own index, no LTFS index asked of it, nothing of the next item created on it.
    func testD1_TapeBLeavesMidItem() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let units = [try unit("FilmOne", files: 6, size: 200_000), try unit("FilmTwo", files: 2, size: 100_000)]
        lib.simulate(drive: "0", bytesPerSecond: 400_000)   // slow enough for the per-second watch
        let onB = ReviewBox(0)
        d.onFile = { _, dest in if dest == 1 { onB.mutate { $0 += 1 }; if onB.value == 2 { d.gone.mutate { $0.insert("1") } } } }
        let r = try session(d, cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)
        XCTAssertEqual(r.results[0].sealedUnits, ["FilmOne", "FilmTwo"])
        XCTAssertNil(r.results[0].stopped)
        XCTAssertTrue(r.results[1].sealedUnits.isEmpty)
        XCTAssertEqual(Set(r.results[1].failedUnits.map(\.unit)), ["FilmOne", "FilmTwo"])
        XCTAssertNotNil(r.results[1].stopped)
        XCTAssertEqual(r.sealedOnAll, [])
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201").count, 8)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_202").count, 0)
        XCTAssertFalse(exists("ARCLTO8_202/AlphaReplica/ARCLTO8_202.jsonl"), "B's own index is not written after a stop")
        XCTAssertTrue(exists("ARCLTO8_201/AlphaReplica/ARCLTO8_201.jsonl"))
        XCTAssertFalse(d.calls.value.contains("sync 1"), "no LTFS index asked of the tape that left")
        XCTAssertTrue(d.calls.value.contains("sync 0"))
        XCTAssertTrue(d.calls.value.contains("unmount 0") && d.calls.value.contains("unmount 1"))
        XCTAssertFalse(tree(library.appendingPathComponent("ARCLTO8_202")).contains { $0.hasPrefix("FilmTwo") })
        XCTAssertTrue(try MHLVerifier.verify(root: library.appendingPathComponent("ARCLTO8_201/FilmOne")).isClean)
        XCTAssertFalse(exists("ARCLTO8_202/FilmOne/ascmhl"), "no seal on B")
    }

    /// D2. Tape A (the first destination) leaves instead: the same, the other way round.
    func testD2_TapeALeavesMidItem() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let units = [try unit("FilmOne", files: 6, size: 200_000), try unit("FilmTwo", files: 2, size: 100_000)]
        lib.simulate(drive: "1", bytesPerSecond: 400_000)
        let n = ReviewBox(0)
        d.onFile = { _, dest in if dest == 0 { n.mutate { $0 += 1 }; if n.value == 2 { d.gone.mutate { $0.insert("0") } } } }
        let r = try session(d, cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)
        XCTAssertEqual(r.results[1].sealedUnits, ["FilmOne", "FilmTwo"])
        XCTAssertTrue(r.results[0].sealedUnits.isEmpty)
        XCTAssertNotNil(r.results[0].stopped)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201").count, 0)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_202").count, 8)
    }

    /// D3. Both tapes leave mid-item: nothing sealed, both stopped, no index asked, nothing catalogued.
    func testD3_BothLeave() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let units = [try unit("FilmOne", files: 6, size: 200_000), try unit("FilmTwo", files: 2, size: 100_000)]
        lib.simulate(drive: "1", bytesPerSecond: 400_000)
        let n = ReviewBox(0)
        d.onFile = { _, dest in if dest == 0 { n.mutate { $0 += 1 }; if n.value == 2 { d.gone.mutate { $0.formUnion(["0", "1"]) } } } }
        let r = try session(d, cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)
        XCTAssertTrue(r.results.allSatisfy { $0.sealedUnits.isEmpty && $0.stopped != nil })
        XCTAssertTrue(r.results.allSatisfy { Set($0.failedUnits.map(\.unit)) == ["FilmOne", "FilmTwo"] })
        XCTAssertFalse(d.calls.value.contains { $0.hasPrefix("sync") })
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201").count + (try cat.files(onTape: "ARCLTO8_202").count), 0)
    }

    /// D4. LTFS does not write B's index after the write pass: B stops (nothing sealed or catalogued,
    /// no own index), A is read back and sealed.
    func testD4_IndexSyncFailsOnB() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        d.failSync.value = ["1"]
        let cat = try catalogue()
        let r = try session(d, cat).writeDuplicate(units: [try unit("FilmOne", files: 3), try unit("FilmTwo", files: 2)], targets: targets, generation: 8, options: options)
        XCTAssertEqual(r.results[0].sealedUnits, ["FilmOne", "FilmTwo"])
        XCTAssertTrue(r.results[1].sealedUnits.isEmpty)
        XCTAssertTrue(r.results[1].stopped?.contains("did not write the index") == true)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_202").count, 0)
        XCTAssertFalse(exists("ARCLTO8_202/AlphaReplica/ARCLTO8_202.jsonl"))
        XCTAssertFalse(exists("ARCLTO8_202/FilmOne/ascmhl"), "no seal on B")
    }

    /// D5. The final unmount of A fails: said in A's warnings and counted unresolved (the CLI exits 1
    /// on it), and B is still unmounted.
    func testD5_AFailedUnmountIsUnresolved() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        d.failUnmount.value = ["0"]
        let cat = try catalogue()
        let r = try session(d, cat).writeDuplicate(units: [try unit("FilmOne", files: 2)], targets: targets, generation: 8, options: options)
        XCTAssertTrue(r.results[0].warnings.contains { $0.contains("could not be unmounted") })
        XCTAssertTrue(r.results[0].unresolved.contains { $0.contains("could not be unmounted") })
        XCTAssertTrue(d.calls.value.contains("unmount 1"))
        XCTAssertTrue(r.isComplete, "every item is sealed")
        XCTAssertFalse(r.isClean, "but A is not as reported: LTFS's last index is not on it")
        XCTAssertTrue(r.results[1].isClean)
    }

    /// D6. The second mount fails: only the drive this session mounted is unmounted (the one whose
    /// mount threw may be another process's mount), as `write` does.
    func testD6_ASecondMountThatFailsIsNotUnmounted() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        d.failMount.value = ["1"]
        let cat = try catalogue()
        XCTAssertThrowsError(try session(d, cat).writeDuplicate(units: [try unit("FilmOne", files: 2)], targets: targets, generation: 8, options: options))
        XCTAssertEqual(d.calls.value.filter { $0.hasPrefix("mount") || $0.hasPrefix("unmount") }, ["mount 0 rw", "mount 1 rw", "unmount 0"])
    }

    /// D8. Cancel in the middle of the write pass: nothing sealed, both unmounted, and the items say
    /// « Run the session again » (`TapeSession.stoppedWhy`), not a bare "stopped" nor the engine's
    /// « resume the job ».
    func testD8_CancelSaysRunTheSessionAgain() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        lib.simulate(drive: "0", bytesPerSecond: 400_000)
        let s = session(d, cat)
        let n = ReviewBox(0)
        d.onFile = { _, dest in if dest == 0 { n.mutate { $0 += 1 }; if n.value == 2 { s.cancel() } } }
        let r = try s.writeDuplicate(units: [try unit("FilmOne", files: 6, size: 200_000), try unit("FilmTwo", files: 2)], targets: targets, generation: 8, options: options)
        XCTAssertTrue(r.results.allSatisfy { $0.sealedUnits.isEmpty })
        XCTAssertTrue(d.calls.value.contains("unmount 0") && d.calls.value.contains("unmount 1"))
        for res in r.results {
            XCTAssertEqual(Set(res.failedUnits.map(\.unit)), ["FilmOne", "FilmTwo"])
            XCTAssertTrue(res.failedUnits.allSatisfy { $0.why == TapeSession.stoppedWhy }, "\(res.failedUnits.map(\.why))")
        }
    }

    /// D11. Tape B leaves during the read-back of the second item: FilmOne stays sealed on both,
    /// FilmTwo on A only; B's own index is not written; B's catalogue rows are FilmOne's only.
    func testD11_TapeBLeavesDuringTheReadBackOfItemTwo() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let units = [try unit("FilmOne", files: 2, size: 100_000), try unit("FilmTwo", files: 6, size: 200_000)]
        let r = try session(d, cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options) { e in
            if case .status(let t) = e, t.hasPrefix("Reading back FilmTwo") { d.gone.mutate { $0.insert("1") } }
        }
        XCTAssertEqual(r.results[0].sealedUnits, ["FilmOne", "FilmTwo"])
        XCTAssertEqual(r.results[1].sealedUnits, ["FilmOne"])
        XCTAssertEqual(r.sealedOnAll, ["FilmOne"])
        XCTAssertNotNil(r.results[1].stopped)
        XCTAssertFalse(exists("ARCLTO8_202/AlphaReplica/ARCLTO8_202.jsonl"))
        XCTAssertFalse(exists("ARCLTO8_202/FilmTwo/ascmhl"), "no seal of FilmTwo on B")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_202").count, 2)
    }

    /// Two blank tapes, the second too small once formatted: refused, and the error says that both
    /// were formatted (they are new, empty volumes now) and why the room is counted whole.
    func testABlankTooSmallOnceFormattedSaysWhichTapesWereFormatted() throws {
        let lib = FolderTapeDriver(library: library, driveCount: 2)
        lib.load(nil, in: "0"); lib.load(nil, in: "1")
        lib.capacity = { $0 == "ARCLTO8_302" ? 200_000 : 12_000_000_000_000 }
        let cat = try catalogue()
        let t = [TapeSession.Target(tape: "ARCLTO8_301", drive: "0", formatIfBlank: true), .init(tape: "ARCLTO8_302", drive: "1", formatIfBlank: true)]
        XCTAssertThrowsError(try session(lib, cat).writeDuplicate(units: [try unit("FilmOne", files: 6, size: 100_000)], targets: t, generation: 8, options: options)) {
            XCTAssertTrue("\($0)".contains("ARCLTO8_301 and ARCLTO8_302 were formatted"), "\($0)")
            XCTAssertTrue("\($0)".contains("counted whole"), "\($0)")
        }
        XCTAssertFalse(tree(library.appendingPathComponent("ARCLTO8_301")).contains { $0.hasPrefix("FilmOne") })
    }

    /// Items more than a new tape of the generation holds: refused before any blank is formatted.
    func testItemsBeyondANewTapesRoomFormatNothing() throws {
        let lib = FolderTapeDriver(library: library, driveCount: 2)
        lib.load(nil, in: "0"); lib.load(nil, in: "1")
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        var big = try unit("FilmOne", files: 1)
        big.bytes = 13_000_000_000_000   // more than an LTO-8 holds
        let t = [TapeSession.Target(tape: "ARCLTO8_301", drive: "0", formatIfBlank: true), .init(tape: "ARCLTO8_302", drive: "1", formatIfBlank: true)]
        XCTAssertThrowsError(try session(d, cat).writeDuplicate(units: [big], targets: t, generation: 8, options: options)) {
            XCTAssertTrue("\($0)".contains("Nothing was formatted"), "\($0)")
        }
        XCTAssertFalse(d.calls.value.contains { $0.hasPrefix("format") })
        XCTAssertEqual(lib.slot("0"), .blank)
        XCTAssertEqual(lib.slot("1"), .blank)
        XCTAssertTrue(try cat.tapes().isEmpty)
    }

    /// Two generations in one duplicate (by name) are refused unless asked for.
    func testMixedGenerationsAreRefusedUnlessAsked() throws {
        let lib = try twoTapes("ARCLTO8_201", "ARCLTO9_202")
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let t = [TapeSession.Target(tape: "ARCLTO8_201", drive: "0"), .init(tape: "ARCLTO9_202", drive: "1")]
        XCTAssertThrowsError(try session(d, cat).writeDuplicate(units: [try unit("FilmOne", files: 1)], targets: t, generation: nil, options: options)) {
            XCTAssertTrue("\($0)".contains("one generation"), "\($0)")
        }
        XCTAssertFalse(d.calls.value.contains { $0.hasPrefix("mount") })
        let r = try session(d, cat).writeDuplicate(units: [try unit("FilmTwo", files: 1)], targets: t, generation: nil, options: options, mixedGenerations: true)
        XCTAssertEqual(r.sealedOnAll, ["FilmTwo"])
        XCTAssertEqual(try cat.tape("ARCLTO9_202")?.generation, 9)
        XCTAssertEqual(try cat.tape("ARCLTO8_201")?.generation, 8)
    }
}

/// Two `write` sessions at once on one driver and one catalogue (Spread).
final class SpreadReviewTests: ReviewCase {
    /// S1. Session A's tape leaves mid-item: B is untouched (sealed, catalogued, its drive unmounted by
    /// B only), and exports run meanwhile stay consistent.
    func testS1_TwoSessionsOneFails() throws {
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        let cat = try catalogue()
        let a = [try unit("A1", files: 5, size: 200_000), try unit("A2", files: 2)]
        let b = [try unit("B1", files: 5, size: 200_000), try unit("B2", files: 2)]
        lib.simulate(drive: "0", bytesPerSecond: 400_000)
        lib.simulate(drive: "1", bytesPerSecond: 400_000)
        let n = ReviewBox(0)
        d.onFile = { _, _ in n.mutate { $0 += 1 }; if n.value == 4 { d.gone.mutate { $0.insert("0") } } }
        let export = root.appendingPathComponent("export")
        let results = ReviewBox<[String: TapeSession.Result]>([:])
        let errors = ReviewBox<[String]>([])
        let stopExport = ReviewBox(false), exportErrors = ReviewBox<[String]>([])
        let exporter = Thread {
            while !stopExport.value {
                do { _ = try CatalogExport.exportAll(catalog: cat, to: export) } catch { exportErrors.mutate { $0.append("\(error)") } }
                usleep(20_000)
            }
        }
        exporter.start()
        let g = DispatchGroup()
        for (tape, drive, units) in [("ARCLTO8_201", "0", a), ("ARCLTO8_202", "1", b)] {
            g.enter()
            Thread {
                do { let r = try self.session(d, cat).write(units: units, to: tape, drive: drive, generation: 8, formatIfBlank: false, options: self.options); results.mutate { $0[tape] = r } }
                catch { errors.mutate { $0.append("\(tape): \(error)") } }
                g.leave()
            }.start()
        }
        g.wait()
        stopExport.value = true
        Thread.sleep(forTimeInterval: 0.2)
        _ = try CatalogExport.exportAll(catalog: cat, to: export)
        XCTAssertTrue(errors.value.isEmpty, "\(errors.value)")
        let rb = try XCTUnwrap(results.value["ARCLTO8_202"]), ra = try XCTUnwrap(results.value["ARCLTO8_201"])
        XCTAssertEqual(rb.sealedUnits, ["B1", "B2"]); XCTAssertNil(rb.stopped)
        XCTAssertNotNil(ra.stopped)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_202").count, 7)
        XCTAssertEqual(d.calls.value.filter { $0 == "unmount 0" }.count, 1)
        XCTAssertEqual(d.calls.value.filter { $0 == "unmount 1" }.count, 1)
        let jsonl = try String(contentsOf: export.appendingPathComponent("tapes/ARCLTO8_202.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(jsonl.count, 7)
        XCTAssertTrue(exportErrors.value.isEmpty, "\(exportErrors.value.prefix(2))")
    }

    /// `checkSpread` counts sizes rounded up as `spread` does: what `spread` plans passes it, and an
    /// outside assignment gets no less margin.
    func testCheckSpreadRoundsAsSpreadDoes() {
        let GB: UInt64 = 1_000_000_000
        let units = [TapePlanner.Unit(id: "x", bytes: 600 * GB + 1)]
        let tapes = [TapePlanner.Tape(name: "A", free: 605 * GB), .init(name: "B", free: 11_000 * GB)]
        XCTAssertEqual(TapePlanner.spread(units: units, tapes: [tapes[0]]).tooBig, ["x"], "spread: 610 GB counted, 605 GB of room")
        XCTAssertTrue(TapePlanner.checkSpread(["A": ["x"], "B": []], units: units, tapes: tapes).contains { $0.contains("A has room") && $0.contains("planning margin") })
        XCTAssertEqual(TapePlanner.checkSpread(["B": ["x"]], units: units, tapes: tapes), [])
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<500 {
            let us = (0..<Int.random(in: 1...8, using: &rng)).map { TapePlanner.Unit(id: "u\($0)", bytes: UInt64.random(in: 1...(9_000 * GB), using: &rng)) }
            let ts = [TapePlanner.Tape(name: "A", free: UInt64.random(in: 0...(12_000 * GB), using: &rng)), .init(name: "B", free: UInt64.random(in: 0...(12_000 * GB), using: &rng))]
            let p = TapePlanner.spread(units: us, tapes: ts)
            XCTAssertEqual(TapePlanner.checkSpread(Dictionary(uniqueKeysWithValues: p.assignments.map { ($0.tape, $0.units) }),
                                                   units: us.filter { !p.tooBig.contains($0.id) }, tapes: ts), [])
        }
    }
}

/// A fake LTFS drive "1": `ltfs` "mounts" by creating a flag file and stays running while it is
/// there; `umount` removes the flag; a mount with `-o eject` takes the tape out at its unmount (the
/// next `ltfs` finds no medium) unless `keepsTape`. statfs and lstat are answered from the flag (the
/// driver's test seams); the volume name is an extended attribute on the mount point, as LTFS gives it.
final class FakeLTFS {
    let dir: URL
    let drv: LTFSDriver
    let flag: URL, ranLTFS: URL, ranUmount: URL, ejected: URL, keepsTape: URL, failUmount: URL, removed: URL, ranLoad: URL
    /// The ltfs on the mount point belongs to another living process (pid 4242) when true.
    let foreign = ReviewBox(false)
    var mp: URL { drv.mountPoint("1") }

    init(_ dir: URL, volume: String) throws {
        self.dir = dir
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        flag = dir.appendingPathComponent("mounted-1"); ranLTFS = dir.appendingPathComponent("ran-ltfs"); ranUmount = dir.appendingPathComponent("ran-umount")
        ejected = dir.appendingPathComponent("ejected"); keepsTape = dir.appendingPathComponent("keeps-tape")
        failUmount = dir.appendingPathComponent("fail-umount")
        func tool(_ name: String, _ body: String) throws -> URL {
            let u = dir.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: u, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
            return u
        }
        removed = dir.appendingPathComponent("removed"); ranLoad = dir.appendingPathComponent("ran-load")
        // A cartridge taken out: no medium. One in the drive's mouth: loaded back, as LTFS does.
        let ltfs = try tool("ltfs", """
        if [ -f '\(removed.path)' ]; then echo 'LTFS12016E No medium present.'; exit 1; fi
        if [ -f '\(ejected.path)' ]; then rm -f '\(ejected.path)'; echo load >> '\(ranLoad.path)'; fi
        echo "$@" >> '\(ranLTFS.path)'
        touch '\(flag.path)'
        while [ -f '\(flag.path)' ]; do sleep 0.05; done
        case "$*" in *"-o eject"*) [ -f '\(keepsTape.path)' ] || touch '\(ejected.path)';; esac
        exit 0
        """)
        drv = LTFSDriver(ltfs: ltfs, mkltfs: nil, mounts: dir.appendingPathComponent("Application Support/AlphaReplica/Mounts"), logs: dir.appendingPathComponent("Logs"))
        drv.umountTool = try tool("umount", """
        echo "$@" >> '\(ranUmount.path)'
        if [ -f '\(failUmount.path)' ]; then rm -f '\(failUmount.path)'; exit 1; fi
        rm -f '\(flag.path)'
        sleep 0.2
        """)
        let flagPath = flag.path
        drv.mountStateOverride = { _ in fm.fileExists(atPath: flagPath) ? false : nil }
        drv.deviceStateOverride = { _ in fm.fileExists(atPath: flagPath) ? .mounted : .folder }
        let mpPath = drv.mountPoint("1").path, foreign = self.foreign
        drv.processList = { fm.fileExists(atPath: flagPath) ? "  \(foreign.value ? 777 : 555) \(ltfs.path) \(mpPath) -o devname=1 -o sync_type=time@30 -o daemon_timeout=600 -f\n" : "  1 /sbin/launchd\n" }
        drv.parentOf = { $0 == 777 ? 4242 : $0 == 555 ? getpid() : nil }
        drv.ltfsExitTimeout = 5
        // TEST UNIT READY, as the drive would answer it: never loads anything.
        let ejectedPath = ejected.path, removedPath = removed.path
        drv.presenceProbe = { d in TapeProbeAnswer(fm.fileExists(atPath: removedPath) ? .empty : fm.fileExists(atPath: ejectedPath) ? .inMouth : .loaded, drive: d) }
        try fm.createDirectory(at: mp, withIntermediateDirectories: true)
        let name = Array(volume.utf8)
        XCTAssertEqual(setxattr(mp.path, "ltfs.volumeName", name, name.count, 0, 0), 0)
    }
    var isMounted: Bool { FileManager.default.fileExists(atPath: flag.path) }
    /// Ejected: the cartridge is in the drive's mouth (or taken out).
    var isEjected: Bool { FileManager.default.fileExists(atPath: ejected.path) || FileManager.default.fileExists(atPath: removed.path) }
    var isInMouth: Bool { FileManager.default.fileExists(atPath: ejected.path) }
    /// How many times an ltfs loaded the cartridge back from the drive's mouth.
    var loads: Int { lines(ranLoad).count }
    /// The operator takes the ejected cartridge out.
    func takeOut() { try? FileManager.default.removeItem(at: ejected); FileManager.default.createFile(atPath: removed.path, contents: nil) }
    func lines(_ u: URL) -> [String] { ((try? String(contentsOf: u, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    /// Another AlphaReplica that takes no drive lock (0.2.8) mounts the tape on the same mount point.
    func otherProcessMounts() { foreign.value = true; FileManager.default.createFile(atPath: flag.path, contents: nil) }
    /// The drive keeps its cartridge though LTFS was asked to eject it.
    func keepTape() { FileManager.default.createFile(atPath: keepsTape.path, contents: nil) }
    /// The next umount fails (a file still open on the tape).
    func failNextUmount() { FileManager.default.createFile(atPath: failUmount.path, contents: nil) }
}

/// Drive 0 is a simulated folder tape, drive 1 the fake LTFS drive.
final class HybridDriver: TapeDriver {
    let folder: FolderTapeDriver, fake: FakeLTFS
    let calls = ReviewBox<[String]>([])
    var afterLookAt1: (() -> Void)?
    init(folder: FolderTapeDriver, fake: FakeLTFS) { self.folder = folder; self.fake = fake }
    func d(_ drive: String) -> TapeDriver { drive == "1" ? fake.drv : folder }
    var name: String { "hybrid" }
    func drives() throws -> [TapeDrive] { [] }
    func tapeInfo(in drive: String) throws -> TapeInfo? {
        var i = try d(drive).tapeInfo(in: drive)
        // The fake's free space is the test Mac's disk (its statfs): give the "tape" room.
        if drive == "1" { i?.free = 1_000_000_000_000; i?.total = 1_000_000_000_000; afterLookAt1?(); afterLookAt1 = nil }
        return i
    }
    func format(drive: String, _ format: TapeFormat) throws { try d(drive).format(drive: drive, format) }
    func mount(drive: String, readOnly: Bool) throws -> URL { calls.mutate { $0.append("mount \(drive)") }; return try d(drive).mount(drive: drive, readOnly: readOnly) }
    func unmount(drive: String) throws { calls.mutate { $0.append("unmount \(drive)") }; try d(drive).unmount(drive: drive) }
    func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws { try d(drive).verifyMount(drive: drive, root: root, tape: tape, writable: writable) }
    func preflight() -> [PreflightCheck] { [] }
    func holder(of drive: String) -> DriveHolder? { d(drive).holder(of: drive) }
    func claim(drive: String) throws { try d(drive).claim(drive: drive) }
    func release(drive: String) { d(drive).release(drive: drive) }
}

final class LTFSReviewTests: ReviewCase {
    /// L1. writeDuplicate: the tape in drive 1 is identified, then another AlphaReplica that takes no
    /// lock (0.2.8) mounts it. The session's mount of drive 1 is refused, and that other process's
    /// mount is left alone (before the fix the `defer` unmounted it).
    func testL1_ADuplicateNeverUnmountsAMountItsOwnMountWasRefusedFor() throws {
        let lib = FolderTapeDriver(library: library, driveCount: 1)
        lib.load(nil, in: "0")
        try lib.format(drive: "0", name: "ARCLTO8_201", serial: "000201")
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let h = HybridDriver(folder: lib, fake: fake)
        h.afterLookAt1 = { fake.otherProcessMounts() }
        let cat = try catalogue()
        XCTAssertThrowsError(try session(h, cat).writeDuplicate(units: [try unit("FilmOne", files: 1)], targets: targets, generation: 8, options: options)) {
            XCTAssertTrue("\($0)".contains("another process"), "\($0)")
        }
        XCTAssertEqual(fake.lines(fake.ranUmount).count, 1, "only the look's own unmount")
        XCTAssertTrue(fake.isMounted, "the other session's tape stays mounted")
        XCTAssertEqual(h.calls.value.filter { $0.hasPrefix("unmount") }, ["unmount 0"])
    }

    /// L1b. The same moment in `write` (one tape): the mount is refused and nothing is unmounted.
    func testL1b_AWriteLeavesTheOtherProcessesMountAlone() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        final class One: TapeDriver {
            let fake: FakeLTFS; var first = true
            init(_ f: FakeLTFS) { fake = f }
            var name: String { "one" }
            func drives() throws -> [TapeDrive] { [] }
            func tapeInfo(in drive: String) throws -> TapeInfo? { let i = try fake.drv.tapeInfo(in: drive); if first { first = false; fake.otherProcessMounts() }; return i }
            func format(drive: String, _ format: TapeFormat) throws {}
            func mount(drive: String, readOnly: Bool) throws -> URL { try fake.drv.mount(drive: drive, readOnly: readOnly) }
            func unmount(drive: String) throws { try fake.drv.unmount(drive: drive) }
            func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws { try fake.drv.verifyMount(drive: drive, root: root, tape: tape, writable: writable) }
            func preflight() -> [PreflightCheck] { [] }
            func claim(drive: String) throws { try fake.drv.claim(drive: drive) }
            func release(drive: String) { fake.drv.release(drive: drive) }
        }
        let cat = try catalogue()
        XCTAssertThrowsError(try session(One(fake), cat).write(units: [try unit("FilmOne", files: 1)], to: "ARCLTO8_202", drive: "1", generation: 8, formatIfBlank: false, options: options))
        XCTAssertEqual(fake.lines(fake.ranUmount).count, 1, "only the look's own unmount")
        XCTAssertTrue(fake.isMounted)
    }
}

final class TapeFormatSerialTests: XCTestCase {
    /// The default serial comes from the name, as a session's: two tapes formatted the same day differ.
    func testTheDefaultSerialFollowsTheName() {
        XCTAssertEqual(TapeFormat.serial(forName: "ARCLTO8_117"), "TO8117")
        XCTAssertNotEqual(TapeFormat.serial(forName: "ARCLTO8_117"), TapeFormat.serial(forName: "ARCLTO8_118"))
        XCTAssertTrue(TapeFormat.isValidSerial(TapeFormat.serial(forName: "Été_7")), TapeFormat.serial(forName: "Été_7"))
        XCTAssertEqual(TapeFormat.serial(forName: "A1"), "A10000")
        XCTAssertEqual(TapeSession.serial(for: "ARCLTO8_117"), TapeFormat.serial(forName: "ARCLTO8_117"))
    }
}
