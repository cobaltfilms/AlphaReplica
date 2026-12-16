import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit
import ReplicaEngine
import ReplicaMHL

// The verification review of the two-drive code (2026-12-08): the reviewer's probes (X1, H1–H3,
// N1, N2, W1–W3, C1, R1–R5) and the reproductions of its findings, as tests. SPEC § 3.8.

/// Runs `f` on a thread of its own and waits for it (the app's next look runs in another task).
func onAnotherThread<T>(_ f: @escaping () -> T) -> T {
    let out = ReviewBox<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    Thread { out.value = f(); done.signal() }.start()
    done.wait()
    return out.value!
}

final class ExclusiveClaimVerificationTests: ReviewCase {
    /// X1 (finding A). An eject whose unmount fails used to leave the exclusive mark on the drive (it
    /// was cleared only when the claims reached 0, and the ejecting mount kept its own): every look
    /// from another thread was then « in use by this AlphaReplica ». The window now closes when the
    /// eject returns, and the mount left behind is a leftover the next look unmounts (the tape then
    /// comes out: the mount carried the eject option).
    func testX1_AnEjectWhoseUnmountFailedLeavesTheDriveRecoverable() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.failNextUmount()
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)) {
            XCTAssertTrue("\($0)".contains("Check the drive"), "\($0)")
        }
        XCTAssertTrue(fake.isMounted, "the ejecting mount is still there")
        XCTAssertFalse(fake.drv.locks.isExclusive("1"), "the exclusive window closed with the eject")
        XCTAssertFalse(fake.drv.locks.isClaimed("1"), "the mount left behind holds no claim: it is a leftover")
        // A claim from another thread (the app's next Check) is no longer refused.
        let claim = onAnotherThread { Result { try fake.drv.claim(drive: "1") } }
        XCTAssertNoThrow(try claim.get())
        onAnotherThread { fake.drv.release(drive: "1") }
        // Check: the leftover is read and unmounted; the tape comes out.
        let look = onAnotherThread { Result { try fake.drv.tapeInfo(in: "1") } }
        let info = try look.get()
        XCTAssertEqual(info?.name, "ARCLTO8_202")
        XCTAssertEqual(info?.unmountedLeftover, true)
        XCTAssertFalse(fake.isMounted)
        XCTAssertTrue(fake.isEjected, "the leftover's unmount took the tape out (eject option)")
        XCTAssertNil(fake.drv.holder(of: "1"))
    }

    /// The window is the token's: closed by its release though a claim nested inside it still holds
    /// the drive; that claim then nests from any thread.
    func testTheExclusiveWindowClosesWithItsToken() throws {
        let lib = FolderTapeDriver(library: library, driveCount: 1)
        let x = try lib.claimExclusively(drive: "0")
        try lib.claim(drive: "0")   // its own thread nests (the eject's mount)
        XCTAssertEqual(onAnotherThread { (try? lib.claim(drive: "0")) != nil }, false, "refused while the window is open")
        lib.releaseExclusive(x)
        XCTAssertEqual(onAnotherThread { (try? lib.claim(drive: "0")) != nil }, true, "the window closed: a claim nests from any thread")
        lib.release(drive: "0"); lib.release(drive: "0")
        XCTAssertFalse(lib.locks.isClaimed("0"))
        lib.releaseExclusive(x)   // a second release of the token does nothing
        XCTAssertFalse(lib.locks.isClaimed("0"))
    }
}

final class HandoverVerificationTests: ReviewCase {
    /// H1 (finding B). takeOverBrowseMount on a drive whose mount point holds another living
    /// process's ltfs: the claim it takes first used to let `unmount` through. Every unmount now
    /// refuses another living process's mount.
    func testH1_TakingOverNeverUnmountsAnotherProcessesMount() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.otherProcessMounts()
        XCTAssertThrowsError(try fake.drv.unmount(drive: "1"))
        XCTAssertThrowsError(try fake.drv.takeOverBrowseMount(drive: "1")) { XCTAssertTrue("\($0)".contains("another process"), "\($0)") }
        XCTAssertEqual(fake.lines(fake.ranUmount).count, 0, "umount never ran")
        XCTAssertTrue(fake.isMounted, "the other process's tape stays mounted")
        XCTAssertFalse(fake.drv.locks.isClaimed("1"), "the handover gave its claim back")
    }

    /// H2. The ordinary handover: our own browse mount, unmounted under the job's claim, which stays.
    func testH2_TheOrdinaryHandoverKeepsTheDrive() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        try fake.drv.takeOverBrowseMount(drive: "1")
        XCTAssertFalse(fake.isMounted)
        let second = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: fake.dir.appendingPathComponent("Application Support/AlphaReplica/Mounts"), logs: fake.dir.appendingPathComponent("Logs"))
        XCTAssertThrowsError(try second.claim(drive: "1"), "kept apart from another driver")
        fake.drv.release(drive: "1")
        XCTAssertNil(fake.drv.holder(of: "1"))
    }

    /// H3. The browse mount cannot be unmounted: the handover fails and gives its claim back; the
    /// mount is still this driver's, and a later unmount works.
    func testH3_AFailedHandoverLeavesTheBrowseMountOurs() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        _ = try fake.drv.mount(drive: "1", readOnly: true)
        fake.failNextUmount()
        XCTAssertThrowsError(try fake.drv.takeOverBrowseMount(drive: "1"))
        XCTAssertTrue(fake.isMounted)
        XCTAssertNoThrow(try fake.drv.unmount(drive: "1"))
        XCTAssertFalse(fake.isMounted)
        XCTAssertNil(fake.drv.holder(of: "1"))
    }
}

final class SealCheckVerificationTests: ReviewCase {
    /// W1. Single `write`: the tape leaves at the start of the second item's read-back. The read-back
    /// reads no source chunk (the watch is never asked), so the engine used to write that item's seal
    /// on whatever was mounted there; a fresh full check right before the seal now refuses it.
    func testW1_NoSealAfterTheTapeLeftDuringTheReadBack() throws {
        let d = MisbehavingDriver(try twoTapes())
        let cat = try catalogue()
        let units = [try unit("FilmOne", files: 2, size: 100_000), try unit("FilmTwo", files: 6, size: 200_000)]
        let r = try session(d, cat).write(units: units, to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options) { e in
            if case .status(let t) = e, t.hasPrefix("Reading back FilmTwo") { d.gone.mutate { $0.insert("0") } }
        }
        XCTAssertEqual(r.sealedUnits, ["FilmOne"])
        XCTAssertNotNil(r.stopped)
        XCTAssertEqual(r.failedUnits.first?.why, r.stopped)
        XCTAssertFalse(exists("ARCLTO8_201/FilmTwo/ascmhl"), "no seal written after the tape left")
        XCTAssertTrue(exists("ARCLTO8_201/FilmOne/ascmhl"))
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_201").count, 2)
    }

    /// W2. The same in the middle of the read-back of a single item.
    func testW2_NoSealWhenTheTapeLeavesMidReadBack() throws {
        let d = MisbehavingDriver(try twoTapes())
        let cat = try catalogue()
        let r = try session(d, cat).write(units: [try unit("FilmOne", files: 6, size: 300_000)], to: "ARCLTO8_201", drive: "0", generation: 8,
                                          formatIfBlank: false, options: options) { e in
            if case .unit(_, .progress(let p)) = e, p.phase == .verifying, p.filesDone >= 2 { d.gone.mutate { $0.insert("0") } }
        }
        XCTAssertTrue(r.sealedUnits.isEmpty)
        XCTAssertNotNil(r.stopped)
        XCTAssertFalse(exists("ARCLTO8_201/FilmOne/ascmhl"))
    }

    /// W3 (finding F). Duplicate: tape B leaves during the read-back. No seal on B, A sealed, and B's
    /// item fails with the watch's own reason (it used to be the engine's ": io — …").
    func testW3_ADuplicateTapeThatLeavesDuringTheReadBackStopsWithItsReason() throws {
        let d = MisbehavingDriver(try twoTapes())
        let cat = try catalogue()
        let r = try session(d, cat).writeDuplicate(units: [try unit("FilmOne", files: 6, size: 300_000)], targets: targets, generation: 8, options: options) { e in
            if case .unit(_, .progress(let p)) = e, p.phase == .verifying, p.filesDone >= 2 { d.gone.mutate { $0.insert("1") } }
        }
        XCTAssertEqual(r.results[0].sealedUnits, ["FilmOne"])
        XCTAssertEqual(r.results[1].sealedUnits, [])
        XCTAssertNotNil(r.results[1].stopped)
        let why = try XCTUnwrap(r.results[1].failedUnits.first?.why)
        XCTAssertFalse(why.hasPrefix(":"), why)
        XCTAssertFalse(why.contains("io —"), why)
        XCTAssertTrue(why.contains("not mounted there any more"), why)
        XCTAssertFalse(exists("ARCLTO8_202/FilmOne/ascmhl"))
    }

    /// The check before a seal is the full one: a tape that leaves right before the seal (after the
    /// last read) is caught though the watch saw nothing.
    func testTheLastCheckIsRightBeforeTheSeal() throws {
        let d = MisbehavingDriver(try twoTapes())
        var seals = 0
        let cat = try catalogue()
        let r = try session(d, cat).write(units: [try unit("FilmOne", files: 2)], to: "ARCLTO8_201", drive: "0", generation: 8,
                                          formatIfBlank: false, options: options) { e in
            // The second pass's: the read-back is over, its seal is next.
            if case .unit(_, .phase(.sealing)) = e { seals += 1; if seals == 2 { d.gone.mutate { $0.insert("0") } } }
        }
        XCTAssertTrue(r.sealedUnits.isEmpty)
        XCTAssertNotNil(r.stopped)
        XCTAssertFalse(exists("ARCLTO8_201/FilmOne/ascmhl"))
    }
}

final class SameNameVerificationTests: ReviewCase {
    /// N1 (finding D). Two items of one name (two projects' MASTER folders, different tape paths):
    /// a session refuses them before touching the drive — by name, the result could not tell them apart.
    func testN1_ASessionRefusesTwoItemsOfOneName() throws {
        let lib = try twoTapes()
        let cat = try catalogue()
        let a = try film("ProjA_MASTER", files: 2), b = try film("ProjB_MASTER", files: 1)
        let ua = TapeSession.Unit(name: "MASTER", source: a, pathOnTape: "ProjA/MASTER", bytes: bytes(a))
        let ub = TapeSession.Unit(name: "master", source: b, pathOnTape: "ProjB/MASTER", bytes: bytes(b))
        XCTAssertThrowsError(try session(lib, cat).write(units: [ua, ub], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)) {
            XCTAssertTrue("\($0)".contains("two items of one name"), "\($0)")
        }
        XCTAssertThrowsError(try session(lib, cat).writeDuplicate(units: [ua, ub], targets: targets, generation: 8, options: options))
        XCTAssertFalse(exists("ARCLTO8_201/ProjA"), "nothing written")
    }

    /// N2. Two folders of one name dropped by hand share a tape path: the second's files used to land
    /// in the first's sealed folder. Refused.
    func testN2_TwoItemsOfOneTapePathAreRefused() throws {
        let lib = try twoTapes()
        let cat = try catalogue()
        let a = try film("ProjA/MASTER", files: 2), b = try film("ProjB/MASTER", files: 3, size: 70_000)
        let ua = TapeSession.Unit(name: "A", source: a, pathOnTape: "MASTER", bytes: bytes(a))
        let ub = TapeSession.Unit(name: "B", source: b, pathOnTape: "Master", bytes: bytes(b))
        XCTAssertThrowsError(try session(lib, cat).write(units: [ua, ub], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)) {
            XCTAssertTrue("\($0)".contains("where “A” lands already"), "\($0)")
        }
        XCTAssertFalse(exists("ARCLTO8_201/MASTER"))
    }

    /// What the app checks before adding an item: names and tape paths, whatever the case and the
    /// Unicode form, and a tape path inside another one.
    func testTheListRefusesASecondItemOfOneNameOrPlace() {
        let u = { (n: String, p: String) in TapeSession.Unit(name: n, source: URL(fileURLWithPath: "/RAID/\(n)"), pathOnTape: p, bytes: 1) }
        let list = [u("Scène", "Projets/Scène")]
        XCTAssertNotNil(TapeItems.conflict(u("SCE\u{300}NE", "Other"), with: list), "the same name in NFD and upper case")
        XCTAssertNotNil(TapeItems.conflict(u("Other", "projets/sce\u{300}ne"), with: list), "the same tape path")
        XCTAssertNotNil(TapeItems.conflict(u("Inner", "Projets/Scène/Inner"), with: list), "inside the first item's folder")
        XCTAssertNotNil(TapeItems.conflict(u("Outer", "Projets"), with: list), "around the first item's folder")
        XCTAssertNil(TapeItems.conflict(u("Scènes", "Projets/Scènes"), with: list), "a different name and a sibling path")
        XCTAssertEqual(TapeItems.conflicts(in: list + [u("Other", "Projets/Scène")]).count, 1)
    }
}

final class CompositionReportVerificationTests: ReviewCase {
    typealias Outcome = CockpitBridge.Archived.JobOutcome
    typealias Item = CompositionLedger.Item
    let comp = CockpitBridge.Composition(id: "41", name: "Composition #41", author: nil, created: Date(timeIntervalSince1970: 1_796_055_600), generation: 8, tape: nil,
                                         items: [.init(name: "PEX", path: "/RAID/PEX", bytes: 10, pathOnTape: nil),
                                                 .init(name: "Court", path: "/RAID/Court", bytes: 10, pathOnTape: nil)])
    let items = [Item(id: "/RAID/PEX\u{1}PEX", name: "PEX"), Item(id: "/RAID/Court\u{1}Court", name: "Court")]
    var ledgerURL: URL { root.appendingPathComponent("Application Support/cockpit-compositions.json") }

    /// C1 (finding D). Two items of one name, one sealed and one failed: by id, the failed one is
    /// reported (by name it vanished: "names are the identity").
    func testC1_TwoItemsOfOneNameAreToldApartById() {
        let two = [Item(id: "a", name: "MASTER"), Item(id: "b", name: "MASTER")]
        let r = CockpitBridge.Archived.report(items: two, finished: [Outcome(tapes: ["T1"], sealed: [["a"]], items: ["a", "b"], duplicate: false)], active: 0, pending: [])
        XCTAssertEqual(r, .init(tapes: [.init(tape: "T1", items: ["MASTER"])], failed: ["MASTER"]))
    }

    /// Finding E (1). A failed item still in the operator's list may be tried again: no report yet.
    /// Retried and sealed, the composition is reported once, whole; removed from the list instead,
    /// it is reported failed.
    func testAFailedItemStillListedHoldsTheReport() {
        let l = CompositionLedger(url: nil)
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: items.map(\.id), duplicate: false))
        XCTAssertNil(l.reportIfDue("41", active: 0, listed: [items[1].id]), "Court failed and is still listed: it may be tried again")
        l.jobEnded("41", Outcome(tapes: ["B"], sealed: [[items[1].id]], items: [items[1].id], duplicate: false))
        XCTAssertEqual(l.reportIfDue("41", active: 0, listed: [items[1].id]),
                       .init(tapes: [.init(tape: "A", items: ["PEX"]), .init(tape: "B", items: ["Court"])], failed: []))
        XCTAssertNil(l.reportIfDue("41", active: 0, listed: []), "reported once")

        let other = CompositionLedger(url: nil)
        other.begin(comp, items: items)
        other.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: items.map(\.id), duplicate: false))
        XCTAssertNil(other.reportIfDue("41", active: 1, listed: []), "a job of it still runs")
        XCTAssertEqual(other.reportIfDue("41", active: 0, listed: [])?.failed, ["Court"], "removed from the list: reported failed")
    }

    /// Finding E (2). A report is kept until the planner answers 2xx, then sent again after a pause
    /// that grows; after a restart too.
    func testAReportIsKeptUntilThePlannerTakesIt() {
        let l = CompositionLedger(url: ledgerURL)
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [items.map(\.id)], items: items.map(\.id), duplicate: false))
        let now = Date()
        XCTAssertNotNil(l.reportIfDue("41", active: 0, listed: [], now: now))
        XCTAssertEqual(l.due(now: now).map(\.id), ["41"])
        l.failed("41", "Cockpit answered 502", now: now)
        XCTAssertTrue(l.due(now: now).isEmpty)
        XCTAssertEqual(l.due(now: now.addingTimeInterval(61)).map(\.id), ["41"])
        l.failed("41", "offline", now: now)
        XCTAssertTrue(l.due(now: now.addingTimeInterval(61)).isEmpty, "the pause doubles")
        let after = CompositionLedger(url: ledgerURL)   // a restart
        XCTAssertEqual(after.pending.map(\.id), ["41"])
        XCTAssertEqual(after.pending.first?.report.tapes.first?.items, ["PEX", "Court"])
        after.sent("41")
        XCTAssertTrue(CompositionLedger(url: ledgerURL).pending.isEmpty)
    }

    /// Finding E (3). After a restart, what earlier jobs archived is remembered: the composition used
    /// again reports PEX on its tape, not failed.
    func testARestartRemembersWhatWasArchived() {
        let l = CompositionLedger(url: ledgerURL)
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: items.map(\.id), duplicate: false))
        XCTAssertNil(l.reportIfDue("41", active: 0, listed: [items[1].id]))
        let after = CompositionLedger(url: ledgerURL)
        after.begin(comp, items: items)
        XCTAssertEqual(after.track("41")?.archived, [items[0].id], "the app plans only Court again")
        after.jobEnded("41", Outcome(tapes: ["B"], sealed: [[items[1].id]], items: [items[1].id], duplicate: false))
        XCTAssertEqual(after.reportIfDue("41", active: 0, listed: [items[1].id])?.failed, [])
    }

    /// A record that cannot be read is set aside, never overwritten.
    func testAnUnreadableRecordIsSetAside() throws {
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: ledgerURL)
        let l = CompositionLedger(url: ledgerURL)
        XCTAssertNotNil(l.problem)
        let aside = try FileManager.default.contentsOfDirectory(atPath: ledgerURL.deletingLastPathComponent().path).filter { $0.contains("unreadable") }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try String(contentsOf: ledgerURL.deletingLastPathComponent().appendingPathComponent(aside[0]), encoding: .utf8), "not json")
    }
}

/// A cartridge ejected stays in the drive's mouth, and any LTFS mount loads it back (SPEC § 3.8,
/// "Looks never load a cartridge"): the drive is asked without loading anything first.
final class EjectedCartridgeTests: ReviewCase {
    func written() throws -> (FolderTapeDriver, TapeCatalog) {
        let lib = try twoTapes()
        let cat = try catalogue()
        let r = try session(lib, cat).write(units: [try unit("FilmOne", files: 2)], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r.sealedUnits, ["FilmOne"])
        return (lib, cat)
    }
    func dest(_ n: String) throws -> URL {
        let d = root.appendingPathComponent(n); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }

    /// TEST UNIT READY's answers.
    func testWhatTheDriveSays() {
        XCTAssertEqual(TapePresence.from(good: true, senseKey: 0, asc: 0, ascq: 0), .loaded)
        XCTAssertEqual(TapePresence.from(good: false, senseKey: 2, asc: 0x3A, ascq: 0), .empty)
        XCTAssertEqual(TapePresence.from(good: false, senseKey: 2, asc: 0x3A, ascq: 2), .empty)
        XCTAssertEqual(TapePresence.from(good: false, senseKey: 2, asc: 0x04, ascq: 0x02), .inMouth, "initializing command required")
        guard case .notReady = TapePresence.from(good: false, senseKey: 2, asc: 0x04, ascq: 0x01) else { return XCTFail("becoming ready") }
        guard case .notReady = TapePresence.from(good: false, senseKey: 6, asc: 0x28, ascq: 0) else { return XCTFail("unit attention") }
    }

    /// The IOKit probe on a drive number no Mac has: nothing found, nothing sent (no real drive is
    /// ever asked by the tests) — and that is « not ready », never « cannot tell, mount it ».
    func testTheIOKitProbeFindsNoSuchDrive() {
        let a = TapePresence.probeIOKit(drive: "250")
        XCTAssertEqual(a.outcome, .noDevice)
        guard case .notReady = a.presence else { return XCTFail("\(a.presence)") }
        XCTAssertEqual(TapePresence.probeIOKit(drive: "SERIAL01").outcome, .noDevice)
        guard case .notReady = TapePresence.probeIOKit(drive: "SERIAL01").presence else { return XCTFail() }
    }

    /// After an eject the drive is asked, not mounted: the cartridge stays in its mouth, its name is
    /// remembered, and no look — the scheduler's, a waiting job's — loads it back.
    func testLooksNeverLoadAnEjectedCartridge() throws {
        let lib = try twoTapes()
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: "ARCLTO8_201", identified: true), .inMouth)
        XCTAssertEqual(lib.ejectedTape(in: "0")?.tape, "ARCLTO8_201")
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.emptyEvery = 0
        for _ in 0..<3 { s.look(with: lib) }
        XCTAssertEqual(s.drive("0")?.holds, .ejected("ARCLTO8_201"))
        XCTAssertEqual(s.drive("1")?.holds, .tape("ARCLTO8_202"))
        XCTAssertThrowsError(try TapeLook.info(driver: lib, drive: "0", mayLoad: false)) { XCTAssertTrue(($0 as? TapeError)?.isInMouth == true, "\($0)") }
        // A restore waiting for another tape: the ejected drive is where to insert it, never loaded.
        XCTAssertEqual(s.decide(tape: "ARCLTO8_300"), .insert(drive: "0"))
        XCTAssertEqual(lib.slot("0"), .ejected("ARCLTO8_201"))
        XCTAssertEqual(lib.loads["0"] ?? 0, 0, "nothing loaded it back")
    }

    /// Reload loads it on purpose and names it; asked for another name, it says so.
    func testReloadLoadsOnPurpose() throws {
        let lib = try twoTapes()
        try lib.eject(drive: "0", tape: nil)
        let info = try TapeLook.reload(driver: lib, drive: "0", tape: "ARCLTO8_201")
        XCTAssertEqual(info?.name, "ARCLTO8_201")
        XCTAssertEqual(lib.loads["0"], 1)
        XCTAssertNil(lib.ejectedTape(in: "0"), "loaded: nothing remembered")
        try lib.eject(drive: "1", tape: nil)
        XCTAssertThrowsError(try TapeLook.reload(driver: lib, drive: "1", tape: "ARCLTO8_201")) { XCTAssertTrue("\($0)".contains("ARCLTO8_202, not ARCLTO8_201"), "\($0)") }
        XCTAssertEqual(lib.slot("1"), .tape("ARCLTO8_202"), "loaded, not used")
        let card = DriveCard(.init(drive: "0", holds: .ejected("ARCLTO8_117")))
        XCTAssertEqual(card.kind, .ejected)
        XCTAssertTrue(card.reload.enabled)
        XCTAssertFalse(card.mount.enabled); XCTAssertFalse(card.eject.enabled)
        XCTAssertEqual(card.state, "Ejected · ARCLTO8_117 — still in the drive")
        XCTAssertFalse(DriveCard(.init(drive: "0", holds: .tape("ARCLTO8_117"))).reload.enabled)
    }

    /// Taken out of the drive's mouth: the drive answers empty and the name is forgotten.
    func testRemovalForgetsTheName() throws {
        let lib = try twoTapes()
        try lib.eject(drive: "0", tape: nil)
        lib.unload("0")
        XCTAssertEqual(lib.presence(of: "0"), .empty)
        XCTAssertNil(lib.ejectedTape(in: "0"))
        let s = TapeDriveScheduler(drives: ["0"])
        s.look(with: lib)
        XCTAssertEqual(s.drive("0")?.holds, .empty)
    }

    /// A job asking for exactly the tape AlphaReplica ejected loads it back (the operator's retry,
    /// or a planner's), and identifies it as always.
    func testAJobForTheEjectedTapeReloadsIt() throws {
        let (lib, cat) = try written()
        try lib.eject(drive: "0", tape: "ARCLTO8_201")
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.look(with: lib)
        XCTAssertEqual(s.decide(tape: "ARCLTO8_201"), .use(drive: "0"))
        let r = try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: try dest("out"))
        XCTAssertTrue(r.isVerified)
        XCTAssertEqual(lib.loads["0"], 1)
        XCTAssertNil(r.ejected, "not asked to eject")
        // A write too.
        try lib.eject(drive: "0", tape: nil)
        let w = try session(lib, cat).write(units: [try unit("FilmTwo", files: 1)], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(w.sealedUnits, ["FilmTwo"])
        XCTAssertEqual(lib.loads["0"], 2)
    }

    /// The ejected tape's name is checked once loaded: a volume pushed in under that drive's memory
    /// that turns out another is refused.
    func testAJobForTheEjectedTapeChecksItsName() throws {
        let (lib, cat) = try written()
        try lib.eject(drive: "1", tape: nil)                         // ARCLTO8_202 ejected in drive 1
        lib.ejected.remember("1", tape: "ARCLTO8_201")               // remembered wrong (another cartridge)
        XCTAssertThrowsError(try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "1", driver: lib, catalog: cat, destination: try dest("out"))) {
            XCTAssertTrue("\($0)".contains("ARCLTO8_202"), "\($0)")
        }
    }

    /// A job for another tape never loads it.
    func testAJobForAnotherTapeNeverLoadsIt() throws {
        let (lib, cat) = try written()
        try lib.eject(drive: "1", tape: nil)
        XCTAssertThrowsError(try session(lib, cat).write(units: [try unit("FilmTwo", files: 1)], to: "ARCLTO8_201", drive: "1", generation: 8,
                                                         formatIfBlank: false, options: options)) {
            XCTAssertTrue("\($0)".contains("loaded again only for a job asking for that tape"), "\($0)")
        }
        XCTAssertThrowsError(try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "1", driver: lib, catalog: cat, destination: try dest("out")))
        XCTAssertThrowsError(try session(lib, cat).write(units: [try unit("FilmThree", files: 1)], to: "ARCLTO8_300", drive: "1", generation: 8,
                                                         formatIfBlank: true, options: options), "a new tape never takes an ejected cartridge")
        XCTAssertEqual(lib.loads["1"] ?? 0, 0)
        XCTAssertEqual(lib.slot("1"), .ejected("ARCLTO8_202"))
    }

    /// R1 (Paul, 2026-12-08). A restore that fails leaves the tape loaded in the drive (unmounted),
    /// so it can be tried again without loading it back; one not verified too. Only a verified one ejects.
    func testR1_AFailedRestoreKeepsTheTapeInTheDrive() throws {
        let (lib, cat) = try written()
        XCTAssertFalse(TapeRestore.ejectAfterFailedRestore)
        let locked = try dest("locked")
        chmod(locked.path, 0o555)
        defer { chmod(locked.path, 0o755) }
        let r = Result { try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: locked, eject: true, identified: true) }
        if case .success(let res) = r { XCTAssertFalse(res.isVerified); XCTAssertNil(res.ejected) }
        XCTAssertEqual(lib.slot("0"), .tape("ARCLTO8_201"), "still loaded")
        XCTAssertNil(lib.holder(of: "0"))
        // R4: a file that differs from the catalogue: not verified, not ejected.
        let f = library.appendingPathComponent("ARCLTO8_201/FilmOne/MASTER/reel1.mov")
        var data = try Data(contentsOf: f); data[100] ^= 0xFF; try data.write(to: f)
        let bad = try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: try dest("out"), eject: true, identified: true)
        XCTAssertFalse(bad.isVerified)
        XCTAssertNil(bad.ejected)
        XCTAssertEqual(lib.slot("0"), .tape("ARCLTO8_201"))
        data[100] ^= 0xFF; try data.write(to: f)
        // Verified: ejected, and the drive asked (not mounted) after.
        let good = try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: try dest("again"), eject: true, identified: true)
        XCTAssertTrue(good.isVerified)
        XCTAssertEqual(good.ejected, .inMouth)
        XCTAssertEqual(lib.slot("0"), .ejected("ARCLTO8_201"))
    }

    /// R2. "Identified" but the drive holds another volume: nothing read, nothing ejected.
    func testR2_AnotherVolumeIsNeitherReadNorEjected() throws {
        let (lib, cat) = try written()
        let d = try dest("out")
        XCTAssertThrowsError(try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "1", driver: lib, catalog: cat, destination: d, eject: true, identified: true))
        XCTAssertEqual(lib.slot("1"), .tape("ARCLTO8_202"))
        XCTAssertTrue(tree(d).isEmpty)
    }

    /// R5. Through LTFS: the restore's mount carries no eject option; once verified, one more
    /// mount ejects (`-o ro -o eject`), and the drive is asked after, not mounted.
    func testR5_LTFSRestoreMountsWithoutEjectThenEjects() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_202", generation: 8, capacity: 0, origin: "replica")
        let r = try TapeRestore.restore(paths: [], tape: "ARCLTO8_202", drive: "1", driver: fake.drv, catalog: cat, destination: try dest("out"), eject: true, identified: true)
        let runs = fake.lines(fake.ranLTFS)
        XCTAssertEqual(runs.count, 2, "\(runs)")
        XCTAssertFalse(runs[0].contains("eject")); XCTAssertTrue(runs[0].contains("-o ro"))
        XCTAssertTrue(runs[1].contains("-o ro -o eject"), runs[1])
        XCTAssertEqual(r.ejected, .inMouth)
        XCTAssertEqual(fake.drv.ejectedTape(in: "1")?.tape, "ARCLTO8_202")
        XCTAssertEqual(fake.loads, 0)
    }

    /// LTFS: after an eject, looks run no ltfs (the drive is asked); Reload runs one, which loads it.
    func testLTFSLooksAskTheDriveAndReloadLoads() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: fake.drv, drive: "1", tape: "ARCLTO8_202", identified: true), .inMouth)
        let s = TapeDriveScheduler(drives: ["1"])
        s.emptyEvery = 0
        for _ in 0..<3 { s.look(with: fake.drv) }
        XCTAssertEqual(s.drive("1")?.holds, .ejected("ARCLTO8_202"))
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 1, "only the ejecting mount")
        XCTAssertEqual(fake.loads, 0)
        XCTAssertEqual(try TapeLook.reload(driver: fake.drv, drive: "1")?.name, "ARCLTO8_202")
        XCTAssertEqual(fake.loads, 1)
        XCTAssertFalse(fake.isMounted)
        // Taken out: empty, the name forgotten, still no ltfs run.
        try fake.drv.eject(drive: "1", tape: nil)
        fake.takeOut()
        XCTAssertEqual(TapeEject.look(driver: fake.drv, drive: "1"), .ejected)
        XCTAssertNil(fake.drv.ejectedTape(in: "1"))
    }

    /// LTFS without a probe (it could not be built or found the drive): after an eject the drive is
    /// never looked at by a mount until the operator acts on it.
    func testWithoutAProbeAnEjectedDriveIsLeftAlone() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.drv.presenceProbe = nil
        try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)
        if case .unknown = TapeEject.look(driver: fake.drv, drive: "1") {} else { XCTFail("not confirmed without a probe") }
        XCTAssertThrowsError(try TapeLook.info(driver: fake.drv, drive: "1", mayLoad: false)) { XCTAssertTrue(($0 as? TapeError)?.isInMouth == true, "\($0)") }
        let s = TapeDriveScheduler(drives: ["1"])
        s.look(with: fake.drv)
        XCTAssertEqual(s.drive("1")?.holds, .ejected("ARCLTO8_202"))
        XCTAssertEqual(fake.lines(fake.ranLTFS).count, 1, "only the ejecting mount")
        XCTAssertThrowsError(try TapeLook.prepareForJob(driver: fake.drv, drive: "1", tape: "ARCLTO8_999"))
        XCTAssertEqual(try TapeLook.reload(driver: fake.drv, drive: "1")?.name, "ARCLTO8_202")
        XCTAssertEqual(fake.loads, 1)
    }
}
