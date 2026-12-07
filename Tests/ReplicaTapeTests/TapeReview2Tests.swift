import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine

/// The second review of SPEC § 3.8 steps 1–3 (2026-12-07): a mount check that fails once, bytes on
/// the Mac's disk, the catalogue's Unicode migration, the drive list, the scheduler, rows and formats
/// kept for later, and the smaller points. Several tests are the reviewer's scenarios.
final class TapeReview2Tests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-review2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let e = FileManager.default.enumerator(atPath: root.path) {
            while let p = e.nextObject() as? String { chmod(root.appendingPathComponent(p).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    var library: URL { root.appendingPathComponent("library") }
    var smallBuffers: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }

    func row(_ tape: String, _ path: String, size: UInt64 = 10, modified: Date? = nil, xxh64: String? = nil, xxh128: String? = nil) -> TapeCatalog.FileRow {
        TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: modified, xxh64: xxh64, xxh128: xxh128)
    }

    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite")) }

    func source(_ name: String, files: Int, size: Int = 40_000) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(size + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 5)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func session(_ d: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: d, catalog: cat); s.holdFullSpeed = false; s.mountRetryPause = 0.01; return s
    }

    /// A simulated drive whose mount check fails `failures` times in a row from the first chunk of the
    /// first file written (as a statfs on LTFS may fail once: it is a live drive operation), then
    /// answers as the library does.
    final class FlakyMount: TapeDriver {
        let inner: FolderTapeDriver
        let failures: Int
        private let state = Locked((armed: true, left: 0, failed: 0))
        var failedChecks: Int { state.value.failed }
        init(_ inner: FolderTapeDriver, failures: Int) { self.inner = inner; self.failures = failures }
        var name: String { inner.name }
        func drives() throws -> [TapeDrive] { try inner.drives() }
        func tapeInfo(in drive: String) throws -> TapeInfo? { try inner.tapeInfo(in: drive) }
        func format(drive: String, _ format: TapeFormat) throws { try inner.format(drive: drive, format) }
        func mount(drive: String, readOnly: Bool) throws -> URL { try inner.mount(drive: drive, readOnly: readOnly) }
        func unmount(drive: String) throws { try inner.unmount(drive: drive) }
        func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {
            var fail = false
            state.mutate { if $0.left > 0 { $0.left -= 1; $0.failed += 1; fail = true } }
            if fail { throw TapeError.mountGone(drive, tape, "LTFS is not mounted there any more") }
            try inner.verifyMount(drive: drive, root: root, tape: tape, writable: writable)
        }
        func preflight() -> [PreflightCheck] { [] }
        func claim(drive: String) throws { try inner.claim(drive: drive) }
        func release(drive: String) { inner.release(drive: drive) }
        func copyHooks(for drives: [String]) -> CopyTestHooks? {
            var h = CopyTestHooks()
            h.beforeChunk = { [state, failures] _, _ in state.mutate { if $0.armed { $0.armed = false; $0.left = failures } } }
            return h
        }
    }

    func twoItems() throws -> [TapeSession.Unit] {
        [TapeSession.Unit(name: "A", source: try source("A", files: 2), pathOnTape: "A", bytes: 80_001),
         TapeSession.Unit(name: "B", source: try source("B", files: 2), pathOnTape: "B", bytes: 80_001)]
    }

    // MARK: N1. a mount check that fails stops the session

    /// The reviewer's scenario: the check while A is written fails, the next per-item check says
    /// fine. The session stops with the mount's own reason: B is not written (no folder, no
    /// `.replica-partial` on tape), A does not fail with a message about the source, no tape index.
    func testAMountCheckThatFailsStopsTheSession() throws {
        let cat = try catalogue()
        let inner = FolderTapeDriver(library: library)
        inner.load(nil)
        let d = FlakyMount(inner, failures: 3)   // every try of one check
        let r = try session(d, cat).write(units: try twoItems(), to: "ARCLTO8_401", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertNotNil(r.stopped)
        XCTAssertTrue(r.stopped?.contains("no longer mounted") == true, r.stopped ?? "")
        XCTAssertTrue(r.sealedUnits.isEmpty)
        XCTAssertEqual(Set(r.failedUnits.map(\.unit)), ["A", "B"])
        for f in r.failedUnits {
            XCTAssertTrue(f.why.contains("no longer mounted"), "\(f.unit): \(f.why)")
            XCTAssertFalse(f.why.contains("from the source"), "\(f.unit): \(f.why)")
        }
        let tape = library.appendingPathComponent("ARCLTO8_401")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.appendingPathComponent("B").path), "B was not written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.appendingPathComponent("AlphaReplica").path), "no index written")
        XCTAssertEqual(try cat.tape("ARCLTO8_401")?.fileCount, 0)
    }

    /// One failed check is tried again at once: a check that fails once and then answers does not stop
    /// a session (statfs on LTFS is a drive operation that may fail once).
    func testOneFailedCheckIsTriedAgain() throws {
        let cat = try catalogue()
        let inner = FolderTapeDriver(library: library)
        inner.load(nil)
        let d = FlakyMount(inner, failures: 1)
        let r = try session(d, cat).write(units: try twoItems(), to: "ARCLTO8_402", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertEqual(d.failedChecks, 1)
        XCTAssertNil(r.stopped)
        XCTAssertEqual(r.sealedUnits.sorted(), ["A", "B"])
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
    }

    // MARK: bytes on the Mac's disk after a vanished mount

    func ltfsDriver(_ d: URL, marker: URL) throws -> LTFSDriver {
        let tool = d.appendingPathComponent("ltfs")
        try "#!/bin/sh\ntouch '\(marker.path)'\necho '103 LTFS12016E No medium present.'\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
    }

    /// Bytes a write left in the bare mount point: the mount is refused and says what is there; nothing
    /// is deleted, and ltfs is not started.
    func testNothingIsMountedOverFilesLeftInTheMountPoint() throws {
        let marker = root.appendingPathComponent("ltfs-ran")
        let drv = try ltfsDriver(root, marker: marker)
        let mp = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp.appendingPathComponent("A/MASTER"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 300_000).write(to: mp.appendingPathComponent("A/MASTER/reel0.mov.replica-partial"))
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 10)) { e in
            XCTAssertTrue("\(e)".contains("A/MASTER/reel0.mov.replica-partial"), "\(e)")
            XCTAssertTrue("\(e)".contains("Nothing was deleted"), "\(e)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "ltfs was not started")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("A/MASTER/reel0.mov.replica-partial").path))
        XCTAssertNotNil(drv.bareMountPointProblem(drive: "0"))
        XCTAssertFalse(drv.locks.isClaimed("0"), "the claim is given back")
    }

    /// AlphaReplica's own empty leftovers (folders, empty `.replica-partial`, Finder's .DS_Store) are
    /// removed and the mount goes on; a user file among them stops it.
    func testOwnEmptyLeftoversAreRemoved() throws {
        let mp = root.appendingPathComponent("LTFS_1")
        try FileManager.default.createDirectory(at: mp.appendingPathComponent("B/MASTER"), withIntermediateDirectories: true)
        try Data().write(to: mp.appendingPathComponent("B/MASTER/reel0.mov.replica-partial"))
        try Data([1]).write(to: mp.appendingPathComponent(".DS_Store"))
        XCTAssertNil(LTFSDriver.clearBareMountPoint(mp))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mp.path), [])

        try FileManager.default.createDirectory(at: mp.appendingPathComponent("C"), withIntermediateDirectories: true)
        try Data().write(to: mp.appendingPathComponent("C/notes.txt"))
        XCTAssertNotNil(LTFSDriver.clearBareMountPoint(mp))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp.appendingPathComponent("C/notes.txt").path), "an empty file of somebody's is kept")
        XCTAssertNil(LTFSDriver.clearBareMountPoint(root.appendingPathComponent("absent")))

        // Through the driver: the mount goes on to ltfs once only own leftovers were there.
        let marker = root.appendingPathComponent("ltfs-ran")
        let drv = try ltfsDriver(root, marker: marker)
        let mp0 = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp0.appendingPathComponent("D"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 10)) { XCTAssertTrue("\($0)".contains("LTFS12016E"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "ltfs ran")
    }

    /// The quick check never takes a bare folder for the tape: its device is its parent's.
    func testQuickCheckSeesABareMountPoint() throws {
        let drv = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        let mp = root.appendingPathComponent("Mounts/LTFS_0")
        try FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true)
        try drv.claim(drive: "0")
        defer { drv.release(drive: "0") }
        XCTAssertThrowsError(try drv.verifyMountQuickly(drive: "0", root: mp, tape: "ARCLTO8_403")) {
            XCTAssertTrue("\($0)".contains("not mounted there"), "\($0)")
        }
        drv.release(drive: "0")
        XCTAssertThrowsError(try drv.verifyMountQuickly(drive: "0", root: mp, tape: "ARCLTO8_403")) {
            XCTAssertTrue("\($0)".contains("no longer holds the drive"), "\($0)")
        }
        try drv.claim(drive: "0")
    }

    // MARK: smaller points

    /// The forms LTFS 2.4's mkltfs and ltfsck accept (their getopt_long tables), as `ps` prints them.
    func testBusyDrivesReadMkltfsAndLtfsckAsTheyParse() {
        let ps = """
          201 /opt/vendor/bin/ltfsck 1
          202 /opt/vendor/bin/ltfsck -f 0
          203 /usr/local/bin/mkltfs --device 2 --volume-name=TEST_01
          204 /usr/local/bin/mkltfs -fd 3
          205 /usr/local/bin/mkltfs --device=4
          206 /usr/local/bin/mkltfs -d 5
          207 /usr/local/bin/mkltfs -d6
          208 /opt/vendor/bin/ltfsck -g 3 7
          209 /Applications/AlphaReplica.app/Contents/Helpers/LTFS/bin/ltfsck --config=/Users/x/Library/Application Support/AlphaReplica/LTFS/ltfs.conf 8
          210 ltfsck -o capture_index 9
          211 /usr/bin/grep ltfsck
          212 /usr/bin/grep mkltfs -d 10
        """
        let b = LTFSDriver.busyDrives(processList: ps)
        XCTAssertEqual(b.keys.sorted(), ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"])
        XCTAssertEqual(b["2"]?.tape, "TEST_01")
        XCTAssertEqual(b["8"]?.owner, "AlphaReplica")
        XCTAssertEqual(b["1"]?.pid, 201)
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "ltfsck", ["-g", "3"]), nil, "a generation is not a drive")
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "ltfsck", ["--traverse", "forward", "1"]), "1")
        XCTAssertEqual(LTFSDriver.deviceArgument(of: "mkltfs", ["--config=/x", "--volume-name=TEST_01"]), nil)
    }

    /// A mount is a leftover when its ltfs was started by this process or by one that is gone
    /// (launchd adopted it); never when another living process started it.
    func testWhoOwnsAnLTFSMount() {
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 1, me: 400), .leftover)
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 400, me: 400), .leftover)
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: 500, parent: 450, me: 400), .otherProcess(450))
        XCTAssertEqual(LTFSDriver.mountOwner(ltfsPID: nil, parent: nil, me: 400), .unknown)
        XCTAssertEqual(LTFSDriver.parentPID(getpid()), getppid())
        XCTAssertNil(LTFSDriver.parentPID(Int32.max))
    }

    /// A tape LTFS mounted read-only gets its own reason.
    func testReadOnlyReasons() {
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14019I Medium is write protected. Mounting read-only.")?.contains("write-protected") == true)
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14074I Data partition has no space to write index.")?.contains("full") == true)
        XCTAssertTrue(LTFSDriver.readOnlyReason(log: "LTFS14078I Medium is Read-Only in this device.")?.contains("only reads") == true)
        XCTAssertNil(LTFSDriver.readOnlyReason(log: "LTFS11031I Volume mounted successfully."))
    }
}
