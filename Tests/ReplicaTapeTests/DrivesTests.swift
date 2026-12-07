import XCTest
@testable import ReplicaTape
import ReplicaEngine

/// SPEC § 3.8 step 3: a simulated library with several drives, one lock per drive, the scheduler.
final class DrivesTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-drives-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    var library: URL { root.appendingPathComponent("library") }

    func libraryWithTapes(_ names: [String], drives: Int = 2) throws -> FolderTapeDriver {
        for n in names { try FileManager.default.createDirectory(at: library.appendingPathComponent(n), withIntermediateDirectories: true) }
        return FolderTapeDriver(library: library, driveCount: drives)
    }

    // MARK: decision table (docs/bridge.md § 10)

    func testDecisionTable() throws {
        let s = TapeDriveScheduler(drives: ["0", "1", "2"])
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .look(drives: ["0", "1", "2"]), "nothing known yet: look first")

        s.saw("0", holds: .tape("ARCLTO8_116"))
        s.saw("1", holds: .empty)
        s.saw("2", holds: .tape("ARCLTO8_117"))
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .use(drive: "2"), "the tape is already in an idle drive")
        XCTAssertEqual(s.decide(tape: "ARCLTO8_118"), .insert(drive: "1"), "an empty drive is proposed")

        try s.take("2", for: "job-a")
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .insert(drive: "1"), "a drive in use is not available, even holding the tape")
        s.saw("1", holds: .blank)
        XCTAssertEqual(s.decide(tape: "ARCLTO8_119"), .replace(drive: "0", holds: "ARCLTO8_116", canEject: true))
        XCTAssertEqual(s.decide(tape: "ARCLTO8_119", blankAllowed: true), .use(drive: "1"), "a write to a new tape takes a blank one")
        s.heldByOther("0", DriveHolder(owner: "Canister", tape: "ARCLTO8_114"))
        XCTAssertEqual(s.decide(tape: "ARCLTO8_119"), .replace(drive: "1", holds: nil, canEject: false), "a blank tape cannot be ejected through LTFS")

        try s.take("1", for: "job-b")
        guard case .waitForDrive(let who) = s.decide(tape: "ARCLTO8_119") else { return XCTFail("every drive is taken") }
        XCTAssertEqual(who["0"], "Canister (ARCLTO8_114 mounted)")
        XCTAssertEqual(who["1"], "job job-b")
        XCTAssertEqual(who["2"], "job job-a")
        XCTAssertThrowsError(try s.take("0", for: "job-c"), "a drive another program holds is never taken")
        XCTAssertThrowsError(try s.take("1", for: "job-c"), "one job per drive")
        s.giveBack("2")
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .look(drives: ["2"]), "a drive given back is looked at again: the job may have changed its tape")
        s.giveBack("2", holds: .tape("ARCLTO8_117"))
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .use(drive: "2"), "unless the job says what it left there")
    }

    func testWhenToLookAgain() {
        let s = TapeDriveScheduler(drives: ["0", "1", "2"])
        let t0 = Date()
        XCTAssertEqual(s.drivesToLook(now: t0), ["0", "1", "2"])
        s.saw("0", holds: .empty, at: t0)
        s.saw("1", holds: .tape("ARCLTO8_116"), at: t0)
        s.heldByOther("2", DriveHolder(owner: "Canister"))
        XCTAssertEqual(s.drivesToLook(now: t0 + 5), [])
        XCTAssertEqual(s.drivesToLook(now: t0 + 15), ["0"], "an empty drive every 15 s (nothing is mounted to find it empty)")
        XCTAssertEqual(s.drivesToLook(now: t0 + 300), ["0", "1"], "a drive holding another tape every 5 minutes")
        s.lookSoon("1")
        XCTAssertEqual(s.drivesToLook(now: t0 + 5), ["1"], "or when asked (Check, the planner's recheck, an eject)")
        XCTAssertFalse(s.drivesToLook(now: t0 + 1000).contains("2"), "never a drive another program holds")
    }

    /// A drive another program holds is never opened, not even to read a name.
    func testADriveHeldByAnotherProgramIsNeverOpened() throws {
        let d = try libraryWithTapes(["ARCLTO8_116"])
        d.load("ARCLTO8_116", in: "0")
        d.holdByOtherProgram("1", owner: "Canister", tape: "ARCLTO8_114")
        let s = TapeDriveScheduler(drives: try d.drives().map(\.id))
        s.look(with: d)
        XCTAssertEqual(s.drive("0")?.holds, .tape("ARCLTO8_116"))
        XCTAssertEqual(s.drive("1")?.heldBy?.owner, "Canister")
        XCTAssertEqual(s.drive("1")?.holds, .unknown)
        XCTAssertNil(d.opens["1"], "drive 1 was not opened")
        XCTAssertThrowsError(try d.tapeInfo(in: "1"))
        XCTAssertThrowsError(try d.mount(drive: "1", readOnly: true))
        XCTAssertNil(d.opens["1"])
        XCTAssertTrue(d.preflight().contains { $0.title == "Drive 1" && $0.state == .warning })
        d.holdByOtherProgram("1", owner: nil)
        s.look(with: d)
        XCTAssertNil(s.drive("1")?.heldBy, "the next ordinary look sees the drive given back, and reads it at once")
        XCTAssertEqual(s.drive("1")?.holds, .blank, "a drive never loaded holds a blank tape")
    }

    /// A job waits for its tape; it is put in drive 1 while drive 0 was proposed: found there.
    func testATapeInsertedWhileAJobWaitsIsFoundInWhicheverDrive() throws {
        let d = try libraryWithTapes(["ARCLTO8_117"])
        d.unload("0"); d.unload("1")
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.emptyEvery = 0
        var decisions: [TapeDriveScheduler.Decision] = []
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { d.load("ARCLTO8_117", in: "1") }
        let drive = try s.waitForTape("ARCLTO8_117", job: "restore-1", driver: d, timeout: 10, pause: 0.05) { decisions.append($0) }
        XCTAssertEqual(drive, "1")
        XCTAssertEqual(decisions.first, .insert(drive: "0"))
        XCTAssertEqual(s.drive("1")?.usedBy, "restore-1")
        XCTAssertThrowsError(try s.waitForTape("ARCLTO8_999", job: "x", driver: d, timeout: 0.2, pause: 0.05))
    }

    /// The tape decides: a job runs when its tape turns up, jobs for one tape in the order they were created.
    func testJobsStartAsTheirTapesArrive() throws {
        let s = TapeDriveScheduler(drives: ["0", "1"])
        let t0 = Date()
        s.enqueue(.init(id: "a", tape: "ARCLTO8_116", created: t0))
        s.enqueue(.init(id: "b", tape: "ARCLTO8_117", created: t0 + 1))
        s.enqueue(.init(id: "c", tape: "ARCLTO8_117", created: t0 + 2))
        s.saw("0", holds: .empty); s.saw("1", holds: .empty)
        XCTAssertTrue(s.start().isEmpty)
        s.saw("1", holds: .tape("ARCLTO8_117"))
        let first = s.start()
        XCTAssertEqual(first.map(\.job.id), ["b"], "b was asked after a, but its tape came first")
        XCTAssertEqual(first.first?.drive, "1")
        XCTAssertTrue(s.start().isEmpty, "c waits for the drive b uses")
        s.giveBack("1", holds: .tape("ARCLTO8_117"))
        XCTAssertEqual(s.start().map(\.job.id), ["c"], "the tape stays in: the next job for it runs")
        XCTAssertEqual(s.waiting.map(\.id), ["a"])
    }

    // MARK: locks

    /// Two driver objects (as the app and replica are) never take one drive at once.
    func testTwoDriverInstancesCannotTakeOneDrive() throws {
        let a = try libraryWithTapes(["ARCLTO8_116"]), b = FolderTapeDriver(library: library, driveCount: 2)
        a.load("ARCLTO8_116", in: "0")
        XCTAssertEqual(b.slot("0"), .tape("ARCLTO8_116"), "what a drive holds is the library's, seen by every driver")
        _ = try a.mount(drive: "0", readOnly: false)
        XCTAssertThrowsError(try b.claim(drive: "0")) { XCTAssertTrue("\($0)".contains("in use by AlphaReplica"), "\($0)") }
        XCTAssertThrowsError(try b.tapeInfo(in: "0"))
        let h = try XCTUnwrap(b.holder(of: "0"))
        XCTAssertTrue(h.isAlphaReplica)
        XCTAssertEqual(h.pid, getpid())
        XCTAssertNil(a.holder(of: "0"), "the holder itself is not held off")
        XCTAssertNoThrow(try b.claim(drive: "1"), "the other drive is free")
        b.release(drive: "1")

        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let src = root.appendingPathComponent("RAID/F")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1000).write(to: src.appendingPathComponent("a.bin"))
        let session = TapeSession(driver: b, catalog: cat)
        session.holdFullSpeed = false
        XCTAssertThrowsError(try session.write(units: [.init(name: "F", source: src, pathOnTape: "F", bytes: 1000)], to: "ARCLTO8_116",
                                               drive: "0", generation: 8, formatIfBlank: false, options: CopyOptions()))
        try a.unmount(drive: "0")
        XCTAssertNil(b.holder(of: "0"))
        XCTAssertTrue(try session.write(units: [.init(name: "F", source: src, pathOnTape: "F", bytes: 1000)], to: "ARCLTO8_116",
                                        drive: "0", generation: 8, formatIfBlank: false, options: CopyOptions()).isComplete)
        XCTAssertNil(a.holder(of: "0"), "the session gave the drive back")
    }

    /// Claims nest: a session's claim survives its own looks and mounts.
    func testClaimsNest() throws {
        let d = try libraryWithTapes(["ARCLTO8_116"])
        d.load("ARCLTO8_116", in: "0")
        let other = FolderTapeDriver(library: library, driveCount: 2)
        try d.claim(drive: "0")
        _ = try d.tapeInfo(in: "0")
        _ = try d.mount(drive: "0", readOnly: true)
        try d.unmount(drive: "0")
        XCTAssertNotNil(other.holder(of: "0"), "still held by the session's claim")
        d.release(drive: "0")
        XCTAssertNil(other.holder(of: "0"))
    }

    /// The lock is a plain flock: another process holding it keeps every AlphaReplica driver out.
    func testAnotherProcessHoldingTheLock() throws {
        let lockf = URL(fileURLWithPath: "/usr/bin/lockf")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: lockf.path), "no lockf tool")
        let d = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Mounts"), withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = lockf
        p.arguments = ["-k", d.locks.url("1").path, "/bin/sleep", "3"]
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        let deadline = Date().addingTimeInterval(5)
        while d.holder(of: "1") == nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertNotNil(d.holder(of: "1"))
        XCTAssertThrowsError(try d.claim(drive: "1"))
        XCTAssertNoThrow(try d.claim(drive: "0"))
        d.release(drive: "0")
    }

    func testTwoLTFSDriversCannotTakeOneDrive() throws {
        let mounts = root.appendingPathComponent("Mounts")
        let a = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: mounts, logs: root.appendingPathComponent("Logs"))
        let b = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: mounts, logs: root.appendingPathComponent("Logs"))
        try a.claim(drive: "0")
        XCTAssertThrowsError(try b.claim(drive: "0"))
        XCTAssertEqual(b.holder(of: "0")?.pid, getpid())
        a.release(drive: "0")
        XCTAssertNoThrow(try b.claim(drive: "0"))
        b.release(drive: "0")
    }

    // MARK: LTFS

    func testEveryBusyDriveFromTheProcessList() {
        let ps = """
         68942 /usr/local/canister/bin/ltfs /Users/archive/Library/Application Support/Canister/.MountIndexData/48840563 -o devname=0 -o sync_type=time@5 -o volname=ARCLTO8_114 -o daemon_timeout=600 -f
         80032 /Applications/AlphaReplica.app/Contents/Helpers/LTFS/bin/ltfs /Users/x/Library/Application Support/AlphaReplica/Mounts/LTFS_1 -o devname=1 -o sync_type=time@30 -o daemon_timeout=600 -f
           501 /bin/zsh
        """
        let b = LTFSDriver.busyDrives(processList: ps)
        XCTAssertEqual(b.keys.sorted(), ["0", "1"])
        XCTAssertEqual(b["0"]?.owner, "Canister")
        XCTAssertEqual(b["1"]?.owner, "AlphaReplica")
        XCTAssertEqual(LTFSDriver.busy(drive: "1", processList: ps)?.pid, 80032)
    }

    func testEjectMountOption() {
        XCTAssertEqual(LTFSDriver.mountArguments(mountPoint: "/m/LTFS_1", drive: "1", readOnly: true, eject: true),
                       ["/m/LTFS_1", "-o", "devname=1", "-o", "sync_type=time@30", "-o", "daemon_timeout=600", "-o", "ro", "-o", "eject", "-f"])
    }

    // MARK: simulated speed and failure

    func testASimulatedDriveFailsAfterSoManyBytesAndTheOtherDoesNot() throws {
        let d = try libraryWithTapes(["ARCLTO8_116", "ARCLTO8_117"])
        d.load("ARCLTO8_116", in: "0"); d.load("ARCLTO8_117", in: "1")
        d.simulate(drive: "1", failAfterBytes: 60_000)
        let src = root.appendingPathComponent("RAID/F")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for i in 0..<4 { try Data(repeating: UInt8(i), count: 40_000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        var o = CopyOptions(); o.bufferSize = 1 << 16
        func write(_ tape: String, _ drive: String) throws -> TapeSession.Result {
            let s = TapeSession(driver: d, catalog: cat)
            s.holdFullSpeed = false
            return try s.write(units: [.init(name: "F", source: src, pathOnTape: "F", bytes: 160_000)], to: tape, drive: drive,
                               generation: 8, formatIfBlank: false, options: o)
        }
        XCTAssertTrue(try write("ARCLTO8_116", "0").isComplete)
        let bad = try write("ARCLTO8_117", "1")
        XCTAssertEqual(bad.failedUnits.map(\.unit), ["F"])
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_117").isEmpty, "nothing of the failed unit in the catalogue")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_116").count, 4)
    }

    func testASimulatedDriveKeepsItsSpeed() throws {
        let d = try libraryWithTapes(["ARCLTO8_116"])
        d.load("ARCLTO8_116", in: "0")
        d.simulate(drive: "0", bytesPerSecond: 400_000)
        let src = root.appendingPathComponent("RAID/F")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for i in 0..<4 { try Data(repeating: UInt8(i), count: 50_000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let s = TapeSession(driver: d, catalog: cat)
        s.holdFullSpeed = false
        let start = Date()
        XCTAssertTrue(try s.write(units: [.init(name: "F", source: src, pathOnTape: "F", bytes: 200_000)], to: "ARCLTO8_116", drive: "0",
                                  generation: 8, formatIfBlank: false, options: CopyOptions()).isComplete)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.4, "200 KB at 400 KB/s")
    }
}
