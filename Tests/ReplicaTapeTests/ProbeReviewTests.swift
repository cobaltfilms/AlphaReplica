import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaEngine
import CTapeProbe

// The review of the non-loading drive probe and of ejected cartridges (2026-12-08): the reviewer's
// reproductions (B, C, D, E, F, G, H) and the fixes, as tests. SPEC § 3.8. No real drive is asked:
// the IOKit probe is only ever sent to drive 250, which no Mac has.

/// The IOKit probe's answer for a drive that is not there (NO_DEVICE), as drive `d`.
func noSuchDrive(_ d: String) -> TapeProbeAnswer {
    var a = TapePresence.probeIOKit(drive: "250")
    a.drive = d
    return a
}

final class ProbeAnswerTests: ReviewCase {
    /// Finding 1 (B). The probe answers « cannot open » (another program holds the drive) or « no
    /// such drive »: before, that was nil and a look mounted the drive — loading a cartridge someone
    /// ejected by the drive's button. Now it is « not ready »: nothing mounted, nothing loaded.
    func testB_AProbeThatCannotOpenTheDriveNeverMounts() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.drv.presenceProbe = noSuchDrive                     // the production probe, finding nothing
        FileManager.default.createFile(atPath: fake.ejected.path, contents: nil)   // ejected by the button
        XCTAssertNil(fake.drv.ejectedTape(in: "1"), "AlphaReplica did not eject it: nothing remembered")
        guard case .notReady? = fake.drv.presence(of: "1") else { return XCTFail("not ready, never nil") }
        let s = TapeDriveScheduler(drives: ["1"])
        s.emptyEvery = 0
        for _ in 0..<3 { s.look(with: fake.drv) }
        XCTAssertEqual(s.drive("1")?.holds, .unknown)
        XCTAssertTrue(s.drive("1")?.problem?.contains("did not say what it holds") == true, s.drive("1")?.problem ?? "-")
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 0, "no ltfs ran")
        XCTAssertEqual(fake.loads, 0)
        XCTAssertTrue(fake.isInMouth)
        XCTAssertThrowsError(try TapeLook.info(driver: fake.drv, drive: "1", mayLoad: false)) { XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)") }
        XCTAssertThrowsError(try TapeLook.reload(driver: fake.drv, drive: "1"), "Reload does not load a drive that does not answer either")
        XCTAssertEqual(fake.loads, 0)

        // « Cannot open »: what IOCreatePlugInInterfaceForService answers while another process has the drive.
        var r = replica_probe_result()
        r.ioReturn = Int32(bitPattern: 0xE00002C5)
        let busy = TapeProbeAnswer(drive: "1", rc: Int32(REPLICA_PROBE_NO_INTERFACE), result: r, milliseconds: 3)
        XCTAssertEqual(busy.outcome, .cannotOpen)
        guard case .notReady(let why) = busy.presence else { return XCTFail() }
        XCTAssertTrue(why.contains("could not be opened") && why.contains("kIOReturnExclusiveAccess"), why)
        fake.drv.presenceProbe = { _ in busy }
        XCTAssertThrowsError(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: "ARCLTO8_202")) { XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)") }
        XCTAssertEqual(fake.loads, 0)
        XCTAssertFalse([REPLICA_PROBE_OK, REPLICA_PROBE_NO_DEVICE, REPLICA_PROBE_NO_INTERFACE, REPLICA_PROBE_FAILED].contains(-3), "BUSY is gone")
    }

    /// The hardening: sense read where its format puts it, statuses named, 3A/04 not « empty ».
    func testSenseFormatsAndStatuses() {
        func parse(_ bytes: [UInt8]) -> replica_probe_result {
            var r = replica_probe_result(); replica_parse_sense(bytes, Int32(bytes.count), &r); return r
        }
        var fixed = [UInt8](repeating: 0, count: 18); fixed[0] = 0x70; fixed[2] = 0x02; fixed[12] = 0x3A; fixed[13] = 0x00
        let f = parse(fixed)
        XCTAssertEqual([f.responseCode, f.senseKey, f.asc, f.ascq], [0x70, 2, 0x3A, 0])
        let d = parse([0x72, 0x02, 0x04, 0x02, 0, 0, 0, 0])
        XCTAssertEqual([d.responseCode, d.senseKey, d.asc, d.ascq], [0x72, 2, 0x04, 0x02], "descriptor format: bytes 1-3")
        let none = parse([0x00, 0x02, 0x3A, 0x00])
        XCTAssertEqual(none.responseCode, 0, "no sense data")
        XCTAssertEqual(parse([0x70, 0, 2]).responseCode, 0, "too short for fixed format")

        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: 0x3A, ascq: 0), .empty)
        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: 0x3A, ascq: 1), .empty)
        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: 0x3A, ascq: 2), .empty)
        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x72, senseKey: 2, asc: 0x3A, ascq: 4), .inMouth, "medium auxiliary memory accessible: a cartridge is there")
        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: 0x3A, ascq: 3), .inMouth)
        XCTAssertEqual(TapePresence.from(status: 2, responseCode: 0x73, senseKey: 2, asc: 0x04, ascq: 2), .inMouth)
        guard case .notReady = TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: 0x3A, ascq: 5) else { return XCTFail("an unknown 3A qualifier is not « empty »") }
        guard case .notReady(let busy) = TapePresence.from(status: 0x08, responseCode: 0, senseKey: 0, asc: 0, ascq: 0) else { return XCTFail() }
        XCTAssertTrue(busy.contains("BUSY"), busy)
        guard case .notReady(let conflict) = TapePresence.from(status: 0x18, responseCode: 0, senseKey: 0, asc: 0, ascq: 0) else { return XCTFail() }
        XCTAssertTrue(conflict.contains("RESERVATION CONFLICT"), conflict)
        XCTAssertFalse(conflict.contains("sense"), "not « sense 0/00/00 »")
        guard case .notReady(let noSense) = TapePresence.from(status: 2, responseCode: 0, senseKey: 0, asc: 0, ascq: 0) else { return XCTFail() }
        XCTAssertTrue(noSense.contains("without sense data"), noSense)

        var r = replica_probe_result(); r.good = 0; r.status = 2; r.tries = 1
        replica_parse_sense(fixed, Int32(fixed.count), &r)
        let a = TapeProbeAnswer(drive: "0", rc: 0, result: r, milliseconds: 7)
        XCTAssertEqual(a.presence, .empty)
        XCTAssertEqual(a.line, "drive 0, rc 0, status CHECK CONDITION (0x02), sense 2/3A/00 (fixed), → empty, 7 ms")
    }

    /// 3A/04 keeps the name AlphaReplica remembers; 3A/00 forgets it.
    func testAnAuxiliaryMemoryAnswerKeepsTheRememberedName() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let sense = ReviewBox<(UInt8, UInt8)>((0x3A, 0x04))
        fake.drv.presenceProbe = { d in TapeProbeAnswer(TapePresence.from(status: 2, responseCode: 0x70, senseKey: 2, asc: sense.value.0, ascq: sense.value.1), drive: d) }
        fake.drv.ejected.remember("1", tape: "ARCLTO8_202")
        XCTAssertEqual(fake.drv.presence(of: "1"), .inMouth)
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
        sense.value = (0x3A, 0x00)
        XCTAssertEqual(fake.drv.presence(of: "1"), .empty)
        XCTAssertNil(fake.drv.ejectedTape(in: "1"))
    }

    /// Finding 2. One line per probe sent in the drive's probe log (rc, status, sense, state, ms);
    /// a probe held back is written once per reason.
    func testEachProbeIsLogged() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        var r = replica_probe_result(); r.status = 2; r.tries = 2
        replica_parse_sense([0x70, 0, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x04, 0x02], 14, &r)
        fake.drv.presenceProbe = { d in TapeProbeAnswer(drive: d, rc: 0, result: r, milliseconds: 12) }
        XCTAssertEqual(fake.drv.presence(of: "1"), .inMouth)
        _ = fake.drv.presence(of: "1")
        let log = try String(contentsOf: fake.drv.probeLog("1"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(log.count, 2)
        XCTAssertTrue(log[0].contains("drive 1, rc 0, status CHECK CONDITION (0x02), sense 2/04/02 (fixed), 2 tries, → in the drive's mouth"), String(log[0]))
        XCTAssertTrue(log[0].hasSuffix("12 ms"))
        // Held back (another process's ltfs on the drive): said once, nothing sent.
        let sent = ReviewBox(0)
        fake.drv.presenceProbe = { d in sent.mutate { $0 += 1 }; return TapeProbeAnswer(.loaded, drive: d) }
        fake.drv.processList = { "  901 /usr/local/canister/bin/ltfs /Volumes/LTO -o devname=1 -f\n" }
        for _ in 0..<3 { guard case .notReady(let why)? = fake.drv.presence(of: "1") else { return XCTFail() }; XCTAssertTrue(why.contains("Canister"), why) }
        XCTAssertEqual(sent.value, 0)
        let after = try String(contentsOf: fake.drv.probeLog("1"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(after.count, 3, "the held-back probe written once")
        XCTAssertTrue(after[2].contains("not sent (in use by Canister)"), String(after[2]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.drv.logFile("1").path), "the ltfs log is not touched")
    }

    /// Finding 5. A tape tool that may open any drive (ITDT, an LTFS listing the drives): no drive
    /// is probed, looked at or mounted meanwhile, and every drive shows held by it.
    func testTapeToolsHoldEveryDrive() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let sent = ReviewBox(0)
        fake.drv.presenceProbe = { d in sent.mutate { $0 += 1 }; return TapeProbeAnswer(.loaded, drive: d) }
        for (ps, owner) in [("  77 /Applications/ITDT/itdt -f tape0 ucode /tmp/fw.fmrz\n", "ITDT"),
                            ("  78 /usr/local/canister/bin/ltfs -o device_list\n", "an LTFS tool listing the drives"),
                            ("  79 java -jar /opt/xTalk/xTalk.jar\n", "Quantum xTalk")] {
            fake.drv.processList = { ps }
            guard case .notReady(let why)? = fake.drv.presence(of: "1") else { return XCTFail(ps) }
            XCTAssertTrue(why.contains(owner), why)
            XCTAssertEqual(fake.drv.holder(of: "1")?.owner, owner)
            XCTAssertEqual(fake.drv.holder(of: "0")?.owner, owner, "every drive")
            XCTAssertThrowsError(try fake.drv.mount(drive: "1", readOnly: true)) { XCTAssertTrue("\($0)".contains(owner), "\($0)") }
        }
        XCTAssertEqual(sent.value, 0)
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 0)
        // Not a tape tool: ltfs -V (a version), a log being read.
        XCTAssertTrue(LTFSDriver.tapeTools(processList: "  5 /usr/local/bin/ltfs -V\n  6 tail -f /x/ltfs-drive1.log\n  7 /usr/local/bin/ltfs /mnt -o devname=0 -f\n").isEmpty)
        XCTAssertEqual(LTFSDriver.tapeTools(processList: "  8 itdt scan\n").map(\.owner), ["ITDT"])
    }

    /// Step 0's raw probe: only to a drive AlphaReplica itself has mounted (read-only since the
    /// second review: `ProbeReview2Tests`), never to another program's, never while a tape tool runs.
    func testTheRawProbeOnlyGoesToOurOwnMount() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let sent = ReviewBox(0)
        var r = replica_probe_result(); r.ioReturn = Int32(bitPattern: 0xE00002C5)
        fake.drv.presenceProbe = { d in sent.mutate { $0 += 1 }; return TapeProbeAnswer(drive: d, rc: Int32(REPLICA_PROBE_NO_INTERFACE), result: r, milliseconds: 1) }
        guard case .notSent? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("not mounted") }
        let flag = fake.flag.path
        fake.drv.mountStateOverride = { _ in FileManager.default.fileExists(atPath: flag) ? true : nil }   // read-only (the second review)
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        XCTAssertEqual(fake.drv.probeOwnMount(drive: "1")?.outcome, .cannotOpen)
        XCTAssertEqual(sent.value, 1)
        guard case .notSent? = fake.drv.probe(drive: "1")?.outcome else { return XCTFail("the ordinary probe never goes to a mounted drive") }
        try fake.drv.unmount(drive: "1")
        // Canister's ltfs on the drive (its own mount point): never.
        fake.drv.processList = { "  901 /usr/local/canister/bin/ltfs /Volumes/LTO -o devname=1 -f\n" }
        fake.drv.mountStateOverride = { _ in true }
        guard case .notSent? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("never another program's mount") }
        fake.drv.processList = { "  77 /Applications/ITDT/itdt scan\n" }
        guard case .notSent? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("never while a tape tool runs") }
        XCTAssertEqual(sent.value, 1)
    }

    /// Hardening (H). The probe's claim is checked and taken in one step: a claim of this driver
    /// held before means nothing is sent; one asked while the probe runs is refused, not nested.
    func testH_TheProbeClaimIsAtomic() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.claim(drive: "1")
        guard let a = fake.drv.probe(drive: "1"), case .notSent = a.outcome, a.heldHere else { return XCTFail() }
        fake.drv.release(drive: "1")
        let inside = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        fake.drv.presenceProbe = { d in inside.signal(); goOn.wait(); return TapeProbeAnswer(.loaded, drive: d) }
        let done = DispatchSemaphore(value: 0)
        Thread { _ = fake.drv.presence(of: "1"); done.signal() }.start()
        inside.wait()
        XCTAssertThrowsError(try onAnotherThread { Result { try fake.drv.claim(drive: "1") } }.get(), "a session does not slip in while the probe has the drive")
        goOn.signal(); done.wait()
        XCTAssertNoThrow(try fake.drv.claim(drive: "1"))
        fake.drv.release(drive: "1")
    }
}

final class EjectedJobReviewTests: ReviewCase {
    func dest(_ n: String) throws -> URL {
        let d = root.appendingPathComponent(n); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }

    /// Finding 4 (C). The drive answers « not ready » after AlphaReplica ejected ARCLTO8_202: a
    /// restore for another tape used to go through, load the ejected cartridge and fail, leaving
    /// it loaded and still remembered ejected. Now refused for now, nothing loaded.
    func testC_ANotReadyDriveRefusesTheJob() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        let runs = fake.lines(fake.ranLTFS).count
        fake.drv.presenceProbe = { d in TapeProbeAnswer(.notReady("the drive did not answer TEST UNIT READY"), drive: d) }
        let cat = try catalogue()
        for tape in ["ARCLTO8_999", "ARCLTO8_202"] {
            XCTAssertThrowsError(try TapeRestore.restore(paths: [], tape: tape, drive: "1", driver: fake.drv, catalog: cat, destination: try dest("out"), eject: true)) {
                XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)")
            }
        }
        XCTAssertThrowsError(try session(fake.drv, cat).write(units: [try unit("FilmOne", files: 1)], to: "ARCLTO8_300", drive: "1", generation: 8, formatIfBlank: true, options: options)) {
            XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)")
        }
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, runs, "no ltfs ran")
        XCTAssertEqual(fake.loads, 0)
        XCTAssertTrue(fake.isInMouth)
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
    }

    /// Findings 4 and 6 (D). A job for the remembered tape no longer forgets it before anything is
    /// loaded: one that fails before its mount leaves the drive « ejected », and no later look
    /// loads it (no probe here: only the memory protects the drive). A mount that loads it — and
    /// finds another volume — updates the memory.
    func testD_AJobThatFailsBeforeItsMountKeepsTheEjectedName() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.drv.presenceProbe = nil
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        XCTAssertTrue(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: "ARCLTO8_202"), "it will load it")
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202", "not forgotten before the load")
        // The job then fails before its mount: another AlphaReplica process holds the drive's lock.
        let other = LTFSDriver(ltfs: fake.drv.ltfs, mkltfs: nil, mounts: fake.drv.mounts, logs: fake.drv.logs)
        try other.claim(drive: "1")
        XCTAssertThrowsError(try TapeRestore.restore(paths: [], tape: "ARCLTO8_202", drive: "1", driver: fake.drv, catalog: try catalogue(), destination: try dest("out")))
        other.release(drive: "1")
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
        let s = TapeDriveScheduler(drives: ["1"])
        s.look(with: fake.drv)
        XCTAssertEqual(s.drive("1")?.holds, .ejected("ARCLTO8_202"))
        XCTAssertEqual(fake.loads, 0)
        // Remembered under another name: the job loads it, reads ARCLTO8_202 and refuses — and the
        // memory follows the drive (loaded now).
        fake.drv.ejected.remember("1", tape: "ARCLTO8_201")
        XCTAssertThrowsError(try TapeRestore.restore(paths: [], tape: "ARCLTO8_201", drive: "1", driver: fake.drv, catalog: try catalogue(), destination: try dest("out2"))) {
            XCTAssertTrue("\($0)".contains("ARCLTO8_202"), "\($0)")
        }
        XCTAssertEqual(fake.loads, 1)
        XCTAssertNil(fake.drv.ejectedTape(in: "1"), "loaded: no longer remembered ejected")
    }

    /// The simulated library: a job for the ejected tape forgets it only once loaded.
    func testTheSimulatedDriveForgetsOnlyOnLoad() throws {
        let lib = try twoTapes()
        try lib.eject(drive: "1", tape: "ARCLTO8_202")
        lib.holdByOtherProgram("1", owner: "Canister")
        XCTAssertThrowsError(try TapeLook.prepareForJob(driver: lib, drive: "1", tape: "ARCLTO8_202"), "held: not ready")
        lib.holdByOtherProgram("1", owner: nil)
        XCTAssertTrue(try TapeLook.prepareForJob(driver: lib, drive: "1", tape: "ARCLTO8_202"))
        XCTAssertEqual(lib.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
        XCTAssertEqual(try lib.loadedTape(in: "1"), "ARCLTO8_202")
        XCTAssertNil(lib.ejectedTape(in: "1"))
    }

    /// Finding 8. Formatting a cartridge in the drive's mouth: refused (« Reload it first ») without
    /// loading it — the CLI's `tape format` and the app's Format alike.
    func testFormatNeverLoadsACartridgeInTheMouth() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        let runs = fake.lines(fake.ranLTFS).count
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_300", serial: "000300"), drive: "1", driver: fake.drv, catalog: nil,
                                                       generation: 8, confirmed: "ARCLTO8_202")) {
            XCTAssertTrue("\($0)".contains("ejected in the drive's mouth: Reload it first"), "\($0)")
        }
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, runs)
        XCTAssertEqual(fake.loads, 0)
        let lib = try twoTapes()
        try lib.eject(drive: "0", tape: nil)
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_300", serial: "000300"), drive: "0", driver: lib, catalog: nil,
                                                       generation: 8, confirmed: "ARCLTO8_201")) { XCTAssertTrue("\($0)".contains("Reload it first"), "\($0)") }
        XCTAssertEqual(lib.loads["0"] ?? 0, 0)
    }

    /// Finding 3. What `replica tapes --loaded` shows: a cartridge in the mouth is named from memory, never loaded.
    func testALookThatNamesTapesNeverLoads() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        let runs = fake.lines(fake.ranLTFS).count
        XCTAssertEqual(try TapeLook.seen(driver: fake.drv, drive: "1").get(), .inMouth("ARCLTO8_202"))
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, runs)
        XCTAssertEqual(fake.loads, 0)
        fake.takeOut()
        XCTAssertEqual(try TapeLook.seen(driver: fake.drv, drive: "1").get(), .empty)
        fake.drv.presenceProbe = noSuchDrive
        guard case .notReady = try TapeLook.seen(driver: fake.drv, drive: "1").get() else { return XCTFail() }
    }

    /// Hardening. `tape eject --tape WRONG` on a cartridge already in the mouth: never « ✓ WRONG ejected ».
    func testAnEjectForAnotherNameOnACartridgeInTheMouthIsRefused() throws {
        let lib = try twoTapes()
        try lib.eject(drive: "0", tape: "ARCLTO8_201")
        XCTAssertThrowsError(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: "WRONG")) { XCTAssertTrue("\($0)".contains("ARCLTO8_201, already ejected"), "\($0)") }
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: "ARCLTO8_201"), .inMouth)
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: nil), .inMouth)
        lib.forgetEjected(in: "0")                                    // as if ejected by the drive's button
        XCTAssertThrowsError(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: "WRONG")) { XCTAssertTrue("\($0)".contains("its name is unknown"), "\($0)") }
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: "WRONG", identified: false)) { XCTAssertTrue("\($0)".contains("not WRONG"), "\($0)") }
        XCTAssertEqual(fake.loads, 0)
    }

    /// Hardening. A restore whose mount cannot be unmounted says so and names the mount (kept, the
    /// card offers Unmount); the tape is not ejected then.
    func testARestoreThatCannotUnmountSaysSo() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_202", generation: 8, capacity: 0, origin: "replica")
        fake.failNextUmount()
        let r = try TapeRestore.restore(paths: [], tape: "ARCLTO8_202", drive: "1", driver: fake.drv, catalog: cat, destination: try dest("out"), eject: true, identified: true)
        XCTAssertEqual(r.stillMounted?.path, fake.mp.path)
        XCTAssertNil(r.ejected, "not ejected while still mounted")
        XCTAssertTrue(fake.isMounted)
        XCTAssertNoThrow(try fake.drv.unmount(drive: "1"), "Unmount on the card works")
        // A restore that fails (the tape left mid-way), and whose unmount fails too: both said.
        let lib = try twoTapes()
        let d = MisbehavingDriver(lib)
        try cat.upsertTape("ARCLTO8_201", generation: 8, capacity: 0, origin: "replica")
        d.gone.value = ["0"]; d.failUnmount.value = ["0"]
        XCTAssertThrowsError(try TapeRestore.restore(paths: [], tape: "ARCLTO8_201", drive: "0", driver: d, catalog: cat, destination: try dest("out3"), identified: true)) { e in
            guard let s = e as? TapeRestore.StillMounted else { return XCTFail("\(e)") }
            XCTAssertTrue(s.description.contains("no longer mounted") && s.description.contains("could not be unmounted"), s.description)
            XCTAssertEqual(s.drive, "0")
        }
    }
}

final class EjectedRecordTests: ReviewCase {
    var folder: URL { root.appendingPathComponent("Mounts") }

    /// Finding 7 (E). A corrupt record is set aside, never read as empty and written over.
    func testACorruptRecordIsSetAside() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(".ejected.json")
        try Data("{ truncated".utf8).write(to: url)
        let e = EjectedTapes(folder: folder)
        XCTAssertNil(e.entry("1"))
        XCTAssertNotNil(e.problem)
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".ejected.json.unreadable-") }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(aside[0]), encoding: .utf8), "{ truncated")
        e.remember("0", tape: "OTHER")
        XCTAssertEqual(e.entry("0")?.tape, "OTHER")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(aside[0]), encoding: .utf8), "{ truncated", "the copy set aside stays")
        // An older record without the serial key still reads.
        try Data(#"{"1":{"at":"2026-12-07T23:56:34Z","tape":"ARCLTO8_202"}}"#.utf8).write(to: url)
        XCTAssertEqual(EjectedTapes(folder: folder).entry("1")?.tape, "ARCLTO8_202")
    }

    /// Finding 7 (E). Two processes (two objects, each with its own in-process lock) writing at once
    /// never lose each other's entries: the read-modify-write holds a file lock.
    func testTwoWritersKeepEachOthersEntries() {
        let a = EjectedTapes(folder: folder), b = EjectedTapes(folder: folder)
        var lost = 0
        for i in 0..<200 {
            a.forget("0"); a.forget("1")
            let g = DispatchGroup()
            DispatchQueue.global().async(group: g) { a.remember("0", tape: "A\(i)") }
            DispatchQueue.global().async(group: g) { b.remember("1", tape: "B\(i)") }
            g.wait()
            if a.entry("0") == nil || a.entry("1") == nil { lost += 1 }
        }
        XCTAssertEqual(lost, 0)
    }

    /// Finding 7. Entries carry the drive's serial: renumbered drives keep their own entry, and an
    /// entry of another drive under the same number is ignored.
    func testEntriesFollowTheDrivesSerial() {
        let serials = ReviewBox<[String: String]>(["0": "SN-A", "1": "SN-B"])
        let e = EjectedTapes(folder: folder, serial: { serials.value[$0] })
        e.remember("0", tape: "ARCLTO8_201")
        XCTAssertEqual(e.entry("0")?.serial, "SN-A")
        serials.value = ["0": "SN-B", "1": "SN-A"]                // the drives were renumbered
        XCTAssertNil(e.entry("0"), "drive 0 is another drive now")
        XCTAssertEqual(e.entry("1")?.tape, "ARCLTO8_201", "its drive, under its new number")
        e.forget("1")
        XCTAssertNil(e.entry("1"))
        serials.value = [:]                                         // serials not known: by number, as before
        e.remember("0", tape: "X")
        XCTAssertEqual(e.entry("0")?.tape, "X")
    }
}
