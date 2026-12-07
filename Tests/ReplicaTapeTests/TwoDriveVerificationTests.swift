import XCTest
import Foundation
@testable import ReplicaTape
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
