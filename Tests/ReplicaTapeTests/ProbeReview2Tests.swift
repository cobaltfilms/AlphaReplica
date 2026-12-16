import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit
import CTapeProbe

// The second review of the drive probe (2026-12-08): the reviewer's probes (B, C, E, F, I, J, K, L,
// O) and the fixes, as tests. SPEC § 3.8. No real drive is asked: every probe here is a closure.

/// « Cannot open » (kIOReturnExclusiveAccess), as the IOKit probe answers for a drive somebody holds.
func cannotOpen(_ d: String) -> TapeProbeAnswer {
    var r = replica_probe_result()
    r.ioReturn = Int32(bitPattern: 0xE00002C5)
    return TapeProbeAnswer(drive: d, rc: Int32(REPLICA_PROBE_NO_INTERFACE), result: r, milliseconds: 1)
}

final class ProbeReview2Tests: ReviewCase {
    /// The fake drive, whose mounts are read-only when asked so (FakeLTFS's are always writable).
    func fakeHonouringReadOnly(_ name: String = "ltfs") throws -> (FakeLTFS, ReviewBox<Bool>) {
        let fake = try FakeLTFS(root.appendingPathComponent(name), volume: "ARCLTO8_202")
        let writable = ReviewBox(true), flag = fake.flag.path, ran = fake.ranLTFS
        fake.drv.mountStateOverride = { _ in
            guard FileManager.default.fileExists(atPath: flag) else { return nil }
            let last = ((try? String(contentsOf: ran, encoding: .utf8)) ?? "").split(separator: "\n").last ?? ""
            return last.contains("-o ro") ? true : !writable.value
        }
        return (fake, writable)
    }
    func kinds(_ fake: FakeLTFS) -> [String] {
        fake.lines(fake.ranLTFS).map { $0.contains("-o eject") ? "eject" : $0.contains("-o ro") ? "ro" : "rw" }
    }

    // MARK: 1. --raw (J)

    /// Finding 1 (J). `--raw` went to any mount of AlphaReplica's, a session's mount open for writing
    /// included, with no claim. Now: only an own mount, read-only, that nothing else of AlphaReplica
    /// uses, under an exclusive claim (a session of this process cannot start while it is out).
    func testJ_TheRawProbeOnlyGoesToAnIdleReadOnlyMountUnderAnExclusiveClaim() throws {
        let (fake, _) = try fakeHonouringReadOnly()
        let sent = ReviewBox(0)
        let claimDuring = ReviewBox<String?>(nil)
        let drv = fake.drv
        fake.drv.presenceProbe = { d in
            sent.mutate { $0 += 1 }
            // A session of this driver asking for the drive while the probe has it: refused.
            let g = DispatchGroup()
            DispatchQueue.global().async(group: g) {
                do { try drv.claim(drive: d); drv.release(drive: d); claimDuring.value = "claimed" } catch { claimDuring.value = "refused" }
            }
            g.wait()
            return cannotOpen(d)
        }
        guard case .notSent? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("nothing mounted") }
        XCTAssertEqual(sent.value, 0)

        // Our own read-only mount, nothing else on the drive: sent, under the exclusive claim.
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        XCTAssertEqual(fake.drv.probeOwnMount(drive: "1")?.outcome, .cannotOpen)
        XCTAssertEqual(sent.value, 1)
        XCTAssertEqual(claimDuring.value, "refused", "no session slips in while the raw probe is out")
        XCTAssertTrue(fake.drv.locks.isClaimed("1"), "the mount keeps its own claim afterwards")
        XCTAssertNoThrow(try fake.drv.claim(drive: "1"), "the window is closed")
        // A session (or a look, a job) holding the drive besides the mount: never.
        guard case .notSent(let why)? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("in a session") }
        XCTAssertTrue(why.contains("in use by this AlphaReplica"), why)
        fake.drv.release(drive: "1")
        // Another AlphaReplica process (the CLI beside the app) against the app's mount: the drive's
        // lock is the app's, so never.
        let other = LTFSDriver(ltfs: fake.drv.ltfs, mkltfs: nil, mounts: fake.drv.mounts, logs: fake.drv.logs)
        other.processList = fake.drv.processList; other.mountStateOverride = fake.drv.mountStateOverride
        other.deviceStateOverride = fake.drv.deviceStateOverride
        let otherSent = ReviewBox(0)
        other.presenceProbe = { d in otherSent.mutate { $0 += 1 }; return cannotOpen(d) }
        guard case .notSent(let why2)? = other.probeOwnMount(drive: "1", mountFirst: true)?.outcome else { return XCTFail("another process") }
        XCTAssertTrue(why2.contains("needs the drive to itself"), why2)
        XCTAssertEqual(otherSent.value, 0)
        try fake.drv.unmount(drive: "1")

        // A mount open for writing (a session's): never.
        _ = try fake.drv.mount(drive: "1", readOnly: false)
        guard case .notSent(let why3)? = fake.drv.probeOwnMount(drive: "1")?.outcome else { return XCTFail("writing") }
        XCTAssertTrue(why3.contains("open for writing"), why3)
        guard case .notSent? = other.probeOwnMount(drive: "1", mountFirst: true)?.outcome else { return XCTFail("writing, other process") }
        XCTAssertEqual(sent.value, 1)
        XCTAssertEqual(otherSent.value, 0)
        try fake.drv.unmount(drive: "1")
    }

    /// `replica tape probe --raw` with nothing mounted: a loaded cartridge is mounted read-only for it
    /// under the exclusive claim, probed, unmounted; one in the drive's mouth is never loaded.
    func testTheRawProbeMountsALoadedCartridgeItselfOnly() throws {
        let (fake, _) = try fakeHonouringReadOnly()
        let calls = ReviewBox(0)
        let ejectedPath = fake.ejected.path
        fake.drv.presenceProbe = { d in
            calls.mutate { $0 += 1 }
            if FileManager.default.fileExists(atPath: ejectedPath) { return TapeProbeAnswer(.inMouth, drive: d) }
            return calls.value == 1 ? TapeProbeAnswer(.loaded, drive: d) : cannotOpen(d)
        }
        XCTAssertEqual(fake.drv.probeOwnMount(drive: "1", mountFirst: true)?.outcome, .cannotOpen)
        XCTAssertEqual(kinds(fake), ["ro"], "one read-only mount")
        XCTAssertFalse(fake.isMounted, "unmounted after")
        XCTAssertFalse(fake.drv.locks.isClaimed("1"), "nothing held after")
        // In the mouth: not loaded, not mounted.
        FileManager.default.createFile(atPath: fake.ejected.path, contents: nil)
        guard case .notSent(let why)? = fake.drv.probeOwnMount(drive: "1", mountFirst: true)?.outcome else { return XCTFail() }
        XCTAssertTrue(why.contains("only a loaded cartridge"), why)
        XCTAssertEqual(kinds(fake), ["ro"])
        XCTAssertEqual(fake.loads, 0)
    }

    // MARK: 2. Listing the drives (L)

    /// Finding 2 (L). `ltfs -o device_list` opens every drive, and ran while ITDT flashed one. Now it
    /// is held back, with why, while a tape tool runs, an LTFS tool holds a drive, or a drive's lock
    /// is held (here or by another process: a firmware update holds every lock).
    func testL_ListingTheDrivesIsHeldBack() throws {
        let dir = root.appendingPathComponent("L")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ran = dir.appendingPathComponent("ran"), tool = dir.appendingPathComponent("ltfs")
        try "#!/bin/sh\necho \"$@\" >> '\(ran.path)'\necho 'Device Name = 0, Vender ID = IBM, Product ID = ULTRIUM-HH8, Serial Number = 0000000001, Product Name = [ULTRIUM-HH8]'\nexit 1\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let drv = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: dir.appendingPathComponent("Mounts"), logs: dir.appendingPathComponent("Logs"))
        let ps = ReviewBox("  77 /Applications/ITDT/itdt -f /dev/IBMtape0 ucode /tmp/fw.fmrz\n")
        drv.processList = { ps.value }
        func runs() -> Int { ((try? String(contentsOf: ran, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("device_list") }.count }

        XCTAssertThrowsError(try drv.drives()) { XCTAssertTrue("\($0)".contains("ITDT (pid 77)"), "\($0)") }
        let pre = drv.preflight().first { $0.title == "Drives" }
        XCTAssertEqual(pre?.state, .warning)
        XCTAssertTrue(pre?.detail.contains("ITDT") == true, pre?.detail ?? "-")
        // Canister mounted on drive 1.
        ps.value = "  901 /usr/local/canister/bin/ltfs /Volumes/LTO -o devname=1 -o volname=ARCLTO8_114 -f\n"
        XCTAssertThrowsError(try drv.drives()) { XCTAssertTrue("\($0)".contains("drive 1 is in use by Canister"), "\($0)") }
        // Another AlphaReplica process holds drive 0's lock (a firmware update, a session, a probe).
        ps.value = "  1 /sbin/launchd\n"
        let other = DriveLocks(folder: drv.mounts)
        try other.claim("0")
        XCTAssertThrowsError(try drv.drives()) { XCTAssertTrue("\($0)".contains("drive 0 is in use by AlphaReplica"), "\($0)") }
        other.release("0")
        // This driver's own claim (the app's firmware update takes every drive this way).
        try drv.claim(drive: "1")
        XCTAssertThrowsError(try drv.drives()) { XCTAssertTrue("\($0)".contains("drive 1 is in use by this AlphaReplica"), "\($0)") }
        drv.release(drive: "1")
        XCTAssertEqual(runs(), 0, "ltfs -o device_list never ran meanwhile")
        // Nothing in the way: listed.
        XCTAssertEqual(try drv.drives().map(\.id), ["0"])
        XCTAssertEqual(runs(), 1)
    }

    // MARK: 3. Eject on a drive that does not answer (O, B)

    /// Finding 3 (O). An eject on a drive that does not answer mounted all the same, loading a
    /// cartridge left in the mouth (and with the wrong --tape, left it loaded). Now refused: « Drive N
    /// does not answer: Mount it, then Eject », nothing run.
    func testO_AnEjectOnADriveThatDoesNotAnswerIsRefused() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        FileManager.default.createFile(atPath: fake.ejected.path, contents: nil)   // the drive's button
        fake.drv.presenceProbe = cannotOpen
        for (tape, identified) in [("ARCLTO8_777", false), ("ARCLTO8_202", true)] as [(String?, Bool)] + [(nil, false)] {
            XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: tape, identified: identified)) { e in
                XCTAssertTrue((e as? TapeError)?.isDoesNotAnswer == true, "\(e)")
                XCTAssertTrue("\(e)".hasPrefix("Drive 1 does not answer: Mount it, then Eject"), "\(e)")
            }
        }
        XCTAssertThrowsError(try TapeEject.ejectAndLook(driver: fake.drv, drive: "1", tape: nil))
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 0, "no ltfs ran")
        XCTAssertEqual(fake.loads, 0)
        XCTAssertTrue(fake.isInMouth, "the cartridge stays in the mouth")
    }

    /// The decision's way out: Mount (the operator loads it on purpose), then Eject. A tape this
    /// driver itself mounted and unmounted a moment ago is known loaded: its eject is unaffected by a
    /// probe that does not answer. Forgotten once the drive says empty or « in the mouth », and in time.
    func testAnEjectAfterOurOwnMountGoesOn() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let answer = ReviewBox<TapeProbeAnswer?>(nil)
        fake.drv.presenceProbe = { d in answer.value ?? cannotOpen(d) }
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        try fake.drv.unmount(drive: "1")
        XCTAssertTrue(fake.drv.knownLoaded("1"))
        XCTAssertFalse(fake.drv.knownLoaded("1", now: Date().addingTimeInterval(LTFSDriver.loadedMemory + 1)), "only for a while")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        XCTAssertTrue(fake.isInMouth, "ejected")
        XCTAssertEqual(fake.loads, 0)
        XCTAssertFalse(fake.drv.knownLoaded("1"), "the ejecting mount had the eject option")
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: nil, identified: false)) { XCTAssertTrue(($0 as? TapeError)?.isDoesNotAnswer == true, "\($0)") }
        XCTAssertEqual(fake.loads, 0, "the cartridge in the mouth was not pulled back in")

        // Mounted and unmounted again (loads it, as the operator's Mount does), then the drive says
        // « empty » once (taken out): an eject is refused again.
        try? FileManager.default.removeItem(at: fake.ejected)
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        try fake.drv.unmount(drive: "1")
        XCTAssertTrue(fake.drv.knownLoaded("1"))
        answer.value = TapeProbeAnswer(.empty, drive: "1")
        XCTAssertEqual(fake.drv.presence(of: "1"), .empty)
        answer.value = nil
        XCTAssertFalse(fake.drv.knownLoaded("1"))
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: nil, identified: false)) { XCTAssertTrue(($0 as? TapeError)?.isDoesNotAnswer == true) }
    }

    // MARK: 4. tapeTools by the program (I)

    /// Finding 4 (I). `tapeTools` matched « /ltfs » anywhere in a line: an editor on a file in a
    /// folder named ltfs, or grep, held every drive. Now by the program each line runs (argv[0]),
    /// an ltfs's drive read from its parsed options.
    func testI_TapeToolsAreFoundByTheProgramNotBySubstrings() {
        let every = "every", none = "none"
        let lines: [(String, String, String?)] = [   // what, line, held: "every" / "none" / a drive by AlphaReplica or Canister
            ("our mount", "/Applications/AlphaReplica.app/Contents/Resources/ltfs/bin/ltfs /Users/cobalt/Library/Application Support/AlphaReplica/Mounts/LTFS_0 -o devname=0 -o ro -f -o config_file=/Users/cobalt/Library/Application Support/AlphaReplica/LTFS/ltfs.conf", "0"),
            ("our device_list", "/Applications/AlphaReplica.app/Contents/Resources/ltfs/bin/ltfs -o device_list -o config_file=/Users/cobalt/Library/Application Support/AlphaReplica/LTFS/ltfs.conf", every),
            ("device_list in a combined -o", "/usr/local/bin/ltfs -o ro,device_list", every),
            ("our mkltfs", "/Applications/AlphaReplica.app/Contents/Resources/ltfs/bin/mkltfs --config=/Users/cobalt/Library/Application Support/AlphaReplica/LTFS/ltfs.conf --device=0 --tape-serial=000001 --volume-name=X", "0"),
            ("our ltfsck", "/Applications/AlphaReplica.app/Contents/Resources/ltfs/bin/ltfsck 1", "1"),
            ("Canister mount", "/usr/local/canister/bin/ltfs /Users/archive/Library/Application Support/Canister/.MountIndexData/48840563 -o devname=0 -o volname=ARCLTO8_114 -o daemon_timeout=600 -f", "0"),
            ("Canister catalogfs", "/Applications/Canister.app/Contents/Frameworks/SFHLTOKit.framework/Resources/catalogfs -f -r -ovolname=LTO Archive /x /y", none),
            ("an ltfs whose drive is in its config", "/usr/local/bin/ltfs /Volumes/TAPE -f", every),
            ("itdt scan", "/Users/cobalt/ITDT/itdt scan", every),
            ("itdt in a folder with a space", "/Users/cobalt/My Tools/itdt scan", every),
            ("itdt under sudo", "sudo /Applications/ITDT/itdt -f tape0 ucode /tmp/fw.fmrz", every),
            ("ltfs under sudo -u", "sudo -u cobalt /usr/local/bin/ltfs -o device_list", every),
            ("tail of our log", "tail -f /Users/cobalt/Library/Logs/AlphaReplica/ltfs-drive0.log", none),
            ("an editor on a file in a folder named ltfs", "vim /Users/cobalt/notes/ltfs todo.txt", none),
            ("an editor by its path", "/usr/bin/vim /tmp/ltfs -o devname=0", none),
            ("an editor on a relative path", "/usr/bin/vim notes/ltfs", none),
            ("pgrep", "pgrep -lf ltfs", none),
            ("grep with a pattern", "grep /ltfs /var/log/x.log", none),
            ("grep for an itdt line", "grep /itdt/itdt /var/log/x.log", none),
            ("replica drive scan", "/Users/cobalt/AlphaReplica-test/replica drive scan", none),
            ("ltfs version", "/usr/local/bin/ltfs --version", none),
            ("ltfs help", "/usr/local/bin/ltfs -h", none),
            ("our mount, -h in it", "/x/ltfs /Users/c/Library/Application Support/AlphaReplica/Mounts/LTFS_0 -o devname=0 -o volname=A -h", "0"),
            ("an ltfsck with no drive named", "/x/ltfsck -f", every),
            ("mkltfs help", "/x/mkltfs --help", none),
            ("LTFS ordered copy", "python3 /usr/local/bin/ltfs_ordered_copy /a /b", none),
            ("IBM tapeutil", "/usr/local/bin/tapeutil -f /dev/rmt0 inquiry", every),
            ("HPE L&TT", "/Applications/HPE/ltt/hpe_ltt", every),
            ("Quantum xTalk", "java -jar /opt/xTalk/xTalk.jar", every),
            ("java naming xtalk in a note", "vim /tmp/java-xtalk-notes.txt", none),
        ]
        for (what, cmd, held) in lines {
            let ps = "  4242 \(cmd)\n"
            let tools = LTFSDriver.tapeTools(processList: ps)
            let busy = LTFSDriver.busyDrives(processList: ps)
            switch held {
            case every?:
                XCTAssertEqual(tools.count, 1, what)
                XCTAssertTrue(busy.isEmpty, what)
            case none?:
                XCTAssertTrue(tools.isEmpty, "\(what): \(tools.map(\.owner))")
                XCTAssertTrue(busy.isEmpty, "\(what): \(busy)")
            case let drive?:
                XCTAssertTrue(tools.isEmpty, "\(what): \(tools.map(\.owner))")
                XCTAssertEqual(Array(busy.keys), [drive], what)
            case nil: break
            }
        }
        // The mount point and owner of a path with spaces, as before.
        let b = LTFSDriver.busyDrives(processList: "  9 /usr/local/canister/bin/ltfs /Users/archive/Library/Application Support/Canister/.MountIndexData/48840563 -o devname=0 -o volname=ARCLTO8_114 -f\n")["0"]
        XCTAssertEqual(b?.owner, "Canister")
        XCTAssertEqual(b?.tape, "ARCLTO8_114")
        XCTAssertEqual(b?.mountPoint, "/Users/archive/Library/Application Support/Canister/.MountIndexData/48840563")
        XCTAssertEqual(LTFSDriver.program(of: "sudo /Applications/ITDT/itdt -f tape0", isExecutable: { _ in false })?.name, "itdt")
        XCTAssertEqual(LTFSDriver.program(of: "/usr/bin/vim notes/ltfs", isExecutable: { $0 == "/usr/bin/vim" })?.name, "vim")
    }

    // MARK: 5. The own-claim exception of prepareForJob (C)

    /// Finding 5 (C). Any claim of this driver on the drive (a look, a session) made a drive that
    /// does not answer fall back on what is remembered. Now only the browse-mount takeover's flag does.
    func testC_OnlyTheTakeoverFlagLetsTheRememberedNameDecide() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
        try fake.drv.claim(drive: "1")                    // a claim of this driver, not a takeover
        defer { fake.drv.release(drive: "1") }
        XCTAssertEqual(fake.drv.probe(drive: "1")?.heldHere, true)
        for tape in ["ARCLTO8_999", "ARCLTO8_202"] {
            XCTAssertThrowsError(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: tape)) { XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)") }
        }
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_202", generation: 8, capacity: 0, origin: "replica")
        let dest = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        fake.drv.forgetEjected(in: "1")                   // as after the drive's button: nothing remembered
        XCTAssertThrowsError(try TapeRestore.restore(paths: [], tape: "ARCLTO8_999", drive: "1", driver: fake.drv, catalog: cat, destination: dest)) {
            XCTAssertTrue(($0 as? TapeError)?.isNotReady == true, "\($0)")
        }
        XCTAssertEqual(fake.loads, 0, "the cartridge in the mouth was not loaded")
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 1, "only the eject's own mount")

        // The takeover's flag: what AlphaReplica remembers decides, as before.
        fake.drv.ejected.remember("1", tape: "ARCLTO8_202")
        XCTAssertThrowsError(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: "ARCLTO8_999", tookOver: true)) {
            XCTAssertTrue("\($0)".contains("holds ARCLTO8_202, ejected"), "\($0)")
        }
        XCTAssertEqual(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: "ARCLTO8_202", tookOver: true), true)
        let s = TapeSession(driver: fake.drv, catalog: cat)
        XCTAssertTrue(s.tookOver.isEmpty, "a session passes it only when its caller took a browse mount over")
    }

    // MARK: 6. .ejected.json keyed by serial (E)

    /// Finding 6 (E). Entries were keyed by drive number even with the serial known: after a
    /// renumbering, remembering a tape on drive 0 erased the other drive's entry. Now by serial.
    func testE_TheEjectedRecordIsKeyedBySerial() throws {
        let folder = root.appendingPathComponent("E")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let serials = ReviewBox(["0": "SN-A", "1": "SN-B"])
        let s = EjectedTapes(folder: folder, serial: { serials.value[$0] })
        s.remember("0", tape: "TAPE_A")
        serials.value = ["0": "SN-B", "1": "SN-A"]                  // the drives renumbered
        XCTAssertNil(s.entry("0"))
        XCTAssertEqual(s.entry("1")?.tape, "TAPE_A")
        s.remember("0", tape: "TAPE_B")
        XCTAssertEqual(s.entry("0")?.tape, "TAPE_B")
        XCTAssertEqual(s.entry("1")?.tape, "TAPE_A", "the other drive's entry is kept")
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(".ejected.json"))) as? [String: Any]
        XCTAssertEqual(Set((file ?? [:]).keys), ["serial:SN-A", "serial:SN-B"])
        s.forget("1")
        XCTAssertNil(s.entry("1"))
        XCTAssertEqual(s.entry("0")?.tape, "TAPE_B")
        serials.value = ["0": "SN-C"]                               // another drive plugged in as 0
        XCTAssertNil(s.entry("0"))

        // No serial known: by number.
        let f2 = root.appendingPathComponent("E2")
        try FileManager.default.createDirectory(at: f2, withIntermediateDirectories: true)
        let n = EjectedTapes(folder: f2)
        n.remember("0", tape: "T0")
        n.remember("1", tape: "T1")
        XCTAssertEqual(n.entry("0")?.tape, "T0")
        XCTAssertEqual(n.entry("1")?.tape, "T1")
        let keys = try JSONSerialization.jsonObject(with: Data(contentsOf: f2.appendingPathComponent(".ejected.json"))) as? [String: Any]
        XCTAssertEqual(Set((keys ?? [:]).keys), ["0", "1"])

        // A file written before (keyed by number, with a serial): still read, and replaced by the
        // serial's key when that drive ejects again.
        let f3 = root.appendingPathComponent("E3")
        try FileManager.default.createDirectory(at: f3, withIntermediateDirectories: true)
        try Data(#"{"0":{"tape":"OLD","at":"2026-12-08T00:00:00Z","serial":"SN-A"}}"#.utf8).write(to: f3.appendingPathComponent(".ejected.json"))
        let o = EjectedTapes(folder: f3, serial: { ["0": "SN-B", "1": "SN-A"][$0] })
        XCTAssertNil(o.entry("0"), "another drive's serial under that number")
        XCTAssertEqual(o.entry("1")?.tape, "OLD", "found by its serial")
        o.remember("1", tape: "NEW")
        let k3 = try JSONSerialization.jsonObject(with: Data(contentsOf: f3.appendingPathComponent(".ejected.json"))) as? [String: Any]
        XCTAssertEqual(Set((k3 ?? [:]).keys), ["serial:SN-A"])
        XCTAssertEqual(o.entry("1")?.tape, "NEW")
    }

    // MARK: 7. 401/403 are not for good (F)

    /// Finding 7 (F). 401 and 403 were refused for good, with no way to send again. Now « not
    /// authorised »: held until the settings change or the next launch; 400/404/409/410/422 stay
    /// for good, and any refused report can be sent again by hand.
    func testF_UnauthorisedIsNotForGoodAndRefusalsCanBeSentAgain() {
        for code in [400, 404, 409, 410, 422] {
            let r = CockpitBridge.Refusal(code: code, message: "x")
            XCTAssertTrue(r.isPermanent, "\(code)"); XCTAssertFalse(r.isUnauthorised, "\(code)")
            XCTAssertEqual(CompositionLedger.Failure(r), .permanent)
        }
        for code in [401, 403] {
            let r = CockpitBridge.Refusal(code: code, message: "x")
            XCTAssertFalse(r.isPermanent, "\(code)"); XCTAssertTrue(r.isUnauthorised, "\(code)")
            XCTAssertEqual(CompositionLedger.Failure(r), .unauthorised)
        }
        for code in [408, 429, 500, 503] { XCTAssertEqual(CompositionLedger.Failure(CockpitBridge.Refusal(code: code, message: "")), .transient, "\(code)") }
        XCTAssertEqual(CompositionLedger.Failure(URLError(.timedOut)), .transient)

        let comp = CockpitBridge.Composition(id: "41", name: "Composition #41", author: nil, created: nil, generation: 8, tape: nil,
                                             items: [.init(name: "PEX", path: "/RAID/PEX", bytes: 10, pathOnTape: nil)])
        let items = [CompositionLedger.Item(id: "/RAID/PEX\u{1}PEX", name: "PEX")]
        let url = root.appendingPathComponent("F/cockpit-compositions.json")
        let said = ReviewBox<[String]>([])
        let l = CompositionLedger(url: url)
        l.onProblem = { w in said.mutate { $0.append(w) } }
        l.begin(comp, items: items)
        l.jobEnded("41", .init(tapes: ["A"], sealed: [[items[0].id]], items: [items[0].id], duplicate: false))
        let now = Date()
        XCTAssertNotNil(l.reportIfDue("41", active: 0, listed: [], now: now))
        l.failed("41", "Cockpit answered 401: token expired", as: .unauthorised, now: now)
        XCTAssertTrue(l.due(now: now.addingTimeInterval(1e7)).isEmpty, "held until the settings change")
        XCTAssertEqual(l.unauthorised.map(\.id), ["41"])
        XCTAssertTrue(l.refused.isEmpty, "not refused for good")
        XCTAssertEqual(l.toSend.map(\.id), ["41"])
        XCTAssertTrue(said.value.last?.contains("check the planner token in Settings") == true, "\(said.value)")
        l.failed("41", "Cockpit answered 401: token expired", as: .unauthorised, now: now)
        XCTAssertEqual(said.value.count, 1, "said once")
        l.settingsChanged(now: now)
        XCTAssertEqual(l.due(now: now).map(\.id), ["41"], "sent again once the token changed")
        // Not authorised again, then AlphaReplica restarts: sent again at launch.
        l.failed("41", "Cockpit answered 403: forbidden", as: .unauthorised, now: now)
        XCTAssertTrue(l.due(now: now).isEmpty)
        let relaunched = CompositionLedger(url: url)
        XCTAssertEqual(relaunched.due().map(\.id), ["41"])
        // Refused for good, then « Send again »: due now, counted afresh, after a restart too.
        relaunched.failed("41", "composition 41 is closed", as: .permanent)
        XCTAssertEqual(relaunched.refused.map(\.id), ["41"])
        XCTAssertTrue(relaunched.due(now: Date().addingTimeInterval(1e7)).isEmpty)
        XCTAssertTrue(CompositionLedger(url: url).refused.count == 1, "kept as refused across a launch")
        XCTAssertTrue(relaunched.sendAgain("41"))
        XCTAssertEqual(relaunched.due().map(\.id), ["41"])
        XCTAssertEqual(relaunched.pending.first?.attempts, 0)
        XCTAssertTrue(relaunched.refused.isEmpty)
        XCTAssertFalse(relaunched.sendAgain("nope"))
    }

    // MARK: 8. The probe log (K)

    /// Finding 8 (K). Trimming cut the log mid-line and could lose a line another process appended
    /// meanwhile. Now trimmed at a line's end, in place, under the lock every append takes.
    func testK_TheProbeLogIsTrimmedAtALineUnderTheLock() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        try FileManager.default.createDirectory(at: fake.drv.logs, withIntermediateDirectories: true)
        let line = "2026-12-08T00:00:00Z pid 1 drive 1, rc 0, status GOOD (0x00), → loaded, 3 ms\n"
        try Data(String(repeating: line, count: 16000).utf8).write(to: fake.drv.probeLog("1"))
        _ = fake.drv.probe(drive: "1")
        let text = try String(contentsOf: fake.drv.probeLog("1"), encoding: .utf8)
        XCTAssertLessThanOrEqual(text.utf8.count, (512 << 10) + 200)
        XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T.* ms$"#, options: .regularExpression) != nil }, "whole lines only")
        XCTAssertTrue(text.hasSuffix("→ loaded, 0 ms\n"), String(text.suffix(80)))

        // Four writers (as the app and `replica`, each its own open file) appending while trimming.
        let log = root.appendingPathComponent("shared.log")
        let g = DispatchGroup()
        for w in 0..<4 {
            DispatchQueue.global().async(group: g) {
                for i in 0..<400 { LTFSDriver.appendTrimmed("w\(w) \(i) \(String(repeating: "x", count: 40))\n", to: log, limit: 8192, keep: 4096) }
            }
        }
        g.wait()
        let shared = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(shared.hasSuffix("\n"))
        let lines = shared.split(separator: "\n")
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.allSatisfy { $0.range(of: #"^w[0-3] [0-9]+ x{40}$"#, options: .regularExpression) != nil }, "no torn line")
        XCTAssertLessThanOrEqual(shared.utf8.count, 8192 + 60)
        // Each writer's lines stay in order, none lost inside what is kept: they are consecutive.
        for w in 0..<4 {
            let mine = lines.filter { $0.hasPrefix("w\(w) ") }.compactMap { Int($0.split(separator: " ")[1]) }
            XCTAssertEqual(mine, mine.isEmpty ? [] : Array(mine.first!...mine.last!), "writer \(w)")
        }
    }
}
