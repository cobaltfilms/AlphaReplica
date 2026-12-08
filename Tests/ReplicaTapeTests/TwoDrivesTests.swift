import XCTest
@testable import ReplicaTape
import ReplicaEngine
import ReplicaMHL

/// SPEC § 3.8 steps 5–6 and the TAPE workspace of 2026-12-07: Spread and Duplicate plans, the
/// duplicate session, the drive cards, Eject's refusals.
final class SpreadDuplicatePlannerTests: XCTestCase {
    let TB: UInt64 = 1_000_000_000_000
    let GB: UInt64 = 1_000_000_000

    func testSpreadBalancesWholeFilmsAcrossTheTapes() {
        let units = [TapePlanner.Unit(id: "PEX", bytes: 6 * TB), .init(id: "Second", bytes: 4 * TB), .init(id: "Court", bytes: 3 * TB),
                     .init(id: "Doc", bytes: 2 * TB)]
        let p = TapePlanner.spread(units: units, tapes: [.init(name: "ARCLTO8_117", free: 11 * TB), .init(name: "ARCLTO8_118", free: 11 * TB, isNew: true)])
        XCTAssertEqual(p.assignments.map(\.tape), ["ARCLTO8_117", "ARCLTO8_118"], "one assignment per tape, in the order given")
        XCTAssertEqual(p.assignments[0].units, ["PEX", "Doc"])
        XCTAssertEqual(p.assignments[1].units, ["Second", "Court"], "balanced by bytes, the operator's order within a tape")
        XCTAssertEqual(p.assignments.map(\.bytes), [8 * TB, 7 * TB])
        XCTAssertEqual(p.assignments.map(\.isNew), [false, true])
        XCTAssertTrue(p.tooBig.isEmpty)
        // Every film is on exactly one tape (never split, never twice).
        XCTAssertEqual(p.assignments.flatMap(\.units).sorted(), units.map(\.id).sorted())
        XCTAssertEqual(TapePlanner.checkSpread(Dictionary(uniqueKeysWithValues: p.assignments.map { ($0.tape, $0.units) }), units: units,
                                               tapes: [.init(name: "ARCLTO8_117", free: 11 * TB), .init(name: "ARCLTO8_118", free: 11 * TB)]), [])
    }

    func testSpreadRespectsEachTapesRealFreeSpace() {
        // The first tape is nearly full: the big film must go to the new one even if it is planned more.
        let units = [TapePlanner.Unit(id: "Big", bytes: 5 * TB), .init(id: "Small", bytes: 500 * GB), .init(id: "Tiny", bytes: 100 * GB)]
        let p = TapePlanner.spread(units: units, tapes: [.init(name: "A", free: 700 * GB), .init(name: "B", free: 11 * TB)])
        XCTAssertEqual(p.assignments[1].units, ["Big"])
        XCTAssertEqual(p.assignments[0].units, ["Small", "Tiny"])
        // Sizes round up to 10 GB: 600 GB in 600 GB of room fits, one byte more does not.
        let tight = TapePlanner.spread(units: [.init(id: "x", bytes: 600 * GB + 1)], tapes: [.init(name: "A", free: 600 * GB)])
        XCTAssertEqual(tight.tooBig, ["x"])
        XCTAssertEqual(tight.assignments.first?.units, [])
    }

    func testSpreadLeavesForLaterWhatFitsNowhere() {
        let units = [TapePlanner.Unit(id: "A", bytes: 8 * TB), .init(id: "B", bytes: 8 * TB), .init(id: "C", bytes: 8 * TB)]
        let p = TapePlanner.spread(units: units, tapes: [.init(name: "T1", free: 11 * TB), .init(name: "T2", free: 11 * TB)])
        XCTAssertEqual(p.assignments.map(\.units), [["A"], ["B"]])
        XCTAssertEqual(p.tooBig, ["C"], "a film is never split to fill the gaps")
    }

    func testCheckSpreadNeverChangesAnOutsideAssignment() {
        let units = [TapePlanner.Unit(id: "A", bytes: 5 * TB), .init(id: "B", bytes: 7 * TB), .init(id: "C", bytes: 1 * TB)]
        let tapes = [TapePlanner.Tape(name: "T1", free: 11 * TB), .init(name: "T2", free: 6 * TB)]
        XCTAssertEqual(TapePlanner.checkSpread(["T1": ["B", "C"], "T2": ["A"]], units: units, tapes: tapes), [])
        let problems = TapePlanner.checkSpread(["T1": ["A", "B"], "T2": ["A"], "T9": ["C"]], units: units, tapes: tapes)
        XCTAssertTrue(problems.contains { $0.contains("T9 is not one of the tapes") })
        XCTAssertTrue(problems.contains { $0.contains("A is on both") })
        XCTAssertTrue(problems.contains { $0.contains("T1 has room for") }, "12 TB on an 11 TB tape")
        XCTAssertTrue(problems.contains { $0.contains("C is on no tape") })
        XCTAssertTrue(TapePlanner.checkSpread(["T1": ["Z"]], units: units, tapes: tapes).contains { $0.contains("Z on T1 is not an item") })
    }

    func testDuplicatePutsTheSameFilmsOnBothTapesWithinTheSmallerRoom() {
        let units = [TapePlanner.Unit(id: "A", bytes: 4 * TB), .init(id: "B", bytes: 3 * TB), .init(id: "C", bytes: 2 * TB)]
        let p = TapePlanner.duplicate(units: units, tapes: [.init(name: "ARCLTO8_118", free: 11 * TB, isNew: true), .init(name: "ARCLTO8_119", free: 6 * TB)])
        XCTAssertEqual(p.assignments.count, 2)
        XCTAssertEqual(p.assignments[0].units, p.assignments[1].units, "the same films on both")
        XCTAssertEqual(Set(p.assignments[0].units), ["A", "C"], "the best fill of the smaller tape (6 TB)")
        XCTAssertEqual(p.tooBig, ["B"])
        XCTAssertEqual(p.assignments.map(\.isNew), [true, false])
        XCTAssertEqual(TapePlanner.duplicate(units: units, tapes: [.init(name: "only", free: 11 * TB)]).tooBig, ["A", "B", "C"], "two tapes or nothing")
    }
}

final class DriveCardTests: XCTestCase {
    func card(_ holds: TapeDriveScheduler.Holds, heldBy: DriveHolder? = nil, mount: DriveCard.Mount? = nil, activity: DriveCard.Activity? = nil,
              canEjectBlank: Bool = false, problem: String? = nil) -> DriveCard {
        DriveCard(.init(drive: "0", holds: holds, heldBy: heldBy, mount: mount, activity: activity, canEjectBlank: canEjectBlank, problem: problem))
    }

    func testTheFiveStatesOfTheDraft() {
        let free = card(.empty)
        XCTAssertEqual(free.kind, .free); XCTAssertEqual(free.state, "Free"); XCTAssertEqual(free.dot, .off)
        XCTAssertFalse(free.mount.enabled); XCTAssertFalse(free.eject.enabled); XCTAssertEqual(free.eject.reason, "No tape")

        let loaded = card(.tape("ARCLTO8_117"))
        XCTAssertEqual(loaded.kind, .notMounted); XCTAssertEqual(loaded.state, "Not mounted"); XCTAssertEqual(loaded.tape, "ARCLTO8_117")
        XCTAssertTrue(loaded.mount.enabled); XCTAssertTrue(loaded.eject.enabled); XCTAssertTrue(loaded.label.enabled)
        XCTAssertFalse(loaded.unmount.enabled); XCTAssertTrue(loaded.erase.enabled); XCTAssertFalse(loaded.format.enabled)

        let ro = card(.tape("ARCLTO8_116"), mount: .readOnly(URL(fileURLWithPath: "/Volumes/ARCLTO8_116")))
        XCTAssertEqual(ro.kind, .mountedReadOnly); XCTAssertEqual(ro.pill, "MOUNTED"); XCTAssertEqual(ro.dot, .ok)
        XCTAssertTrue(ro.unmount.enabled); XCTAssertTrue(ro.finder.enabled)
        XCTAssertFalse(ro.eject.enabled); XCTAssertEqual(ro.eject.reason, "Unmount first")
        XCTAssertFalse(ro.erase.enabled, "never erased while mounted")

        let writing = card(.tape("ARCLTO8_118"), mount: .readWrite, activity: .writing(bytesPerSecond: 258e6))
        XCTAssertEqual(writing.kind, .writing); XCTAssertEqual(writing.state, "Mounted read-write · 258 MB/s"); XCTAssertEqual(writing.pill, "WRITING")
        XCTAssertEqual(writing.third, .stop); XCTAssertEqual(writing.dot, .writing)
        for a in [writing.mount, writing.unmount, writing.eject, writing.format, writing.erase, writing.check] {
            XCTAssertFalse(a.enabled); XCTAssertEqual(a.reason, "Writing: stop the session first")
        }

        let asked = card(.empty, activity: .waitingForTape("ARCLTO8_115"))
        XCTAssertEqual(asked.kind, .waitingForTape); XCTAssertEqual(asked.state, "Insert ARCLTO8_115 in this drive"); XCTAssertEqual(asked.pill, "INSERT")
        XCTAssertEqual(asked.third, .cancel); XCTAssertFalse(asked.eject.enabled)
    }

    func testAHeldDriveIsLeftAlone() {
        let canister = card(.unknown, heldBy: DriveHolder(owner: "Canister", tape: "OTHER_01"))
        XCTAssertEqual(canister.kind, .held); XCTAssertEqual(canister.pill, "IN USE"); XCTAssertEqual(canister.tape, "OTHER_01")
        for a in [canister.mount, canister.unmount, canister.eject, canister.label, canister.check, canister.format, canister.erase] {
            XCTAssertFalse(a.enabled); XCTAssertNotNil(a.reason)
        }
        let other = card(.tape("X"), heldBy: DriveHolder(owner: "AlphaReplica", tape: "X", isAlphaReplica: true))
        XCTAssertEqual(other.pill, "OTHER SESSION")
        XCTAssertFalse(other.eject.enabled)
    }

    func testUnmountingIsAPhaseOfItsOwn() {
        let c = card(.tape("ARCLTO8_117"), mount: .readWrite, activity: .unmounting)
        XCTAssertEqual(c.kind, .unmounting)
        XCTAssertTrue(c.state.contains("LTFS writes the tape's index"))
        XCTAssertFalse(c.eject.enabled); XCTAssertFalse(c.unmount.enabled); XCTAssertFalse(c.mount.enabled)
    }

    func testBlankAndUnknownTapes() {
        let ltfs = card(.blank)
        XCTAssertEqual(ltfs.kind, .blank); XCTAssertTrue(ltfs.format.enabled); XCTAssertFalse(ltfs.erase.enabled); XCTAssertFalse(ltfs.mount.enabled)
        XCTAssertFalse(ltfs.eject.enabled, "LTFS ejects only a tape it can mount"); XCTAssertNotNil(ltfs.eject.reason)
        XCTAssertTrue(card(.blank, canEjectBlank: true).eject.enabled)
        let unknown = card(.unknown)
        XCTAssertEqual(unknown.kind, .unknown); XCTAssertFalse(unknown.eject.enabled); XCTAssertFalse(unknown.format.enabled)
        let failed = card(.unknown, problem: "medium error")
        XCTAssertEqual(failed.kind, .failed); XCTAssertEqual(failed.dot, .error); XCTAssertTrue(failed.check.enabled)
    }

    func testBusyActivitiesDisableEverything() {
        for a: DriveCard.Activity in [.checking, .mounting, .ejecting, .formatting, .restoring, .preparing] {
            let c = card(.tape("T"), activity: a)
            XCTAssertEqual(c.kind, .busy, "\(a)")
            XCTAssertFalse(c.eject.enabled); XCTAssertFalse(c.mount.enabled); XCTAssertFalse(c.format.enabled)
        }
    }
}

final class EjectTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-eject-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func library() throws -> FolderTapeDriver {
        let d = FolderTapeDriver(library: root.appendingPathComponent("library"), driveCount: 2)
        d.load("ARCLTO8_117", in: "0")
        try d.format(drive: "0", name: "ARCLTO8_117", serial: "117")
        return d
    }

    func testEjectsAnUnmountedTape() throws {
        let d = try library()
        try d.eject(drive: "0", tape: "ARCLTO8_117")
        XCTAssertEqual(d.slot("0"), .ejected("ARCLTO8_117"), "in the drive's mouth")
        XCTAssertEqual(d.ejectedTape(in: "0")?.tape, "ARCLTO8_117")
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.library.appendingPathComponent("ARCLTO8_117").path), "the tape keeps its files")
    }

    func testNeverEjectsAMountedTape() throws {
        let d = try library()
        _ = try d.mount(drive: "0", readOnly: true)
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil)) { XCTAssertTrue("\($0)".contains("unmount it first"), "\($0)") }
        XCTAssertEqual(d.slot("0"), .tape("ARCLTO8_117"))
        try d.unmount(drive: "0")
        XCTAssertNoThrow(try d.eject(drive: "0", tape: nil))
    }

    func testNeverEjectsAClaimedDrive() throws {
        let d = try library()
        try d.claim(drive: "0")
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil)) { XCTAssertTrue("\($0)".contains("in use"), "\($0)") }
        d.release(drive: "0")
        XCTAssertNoThrow(try d.eject(drive: "0", tape: nil))
    }

    func testNeverEjectsADriveAnotherProgramHolds() throws {
        let d = try library()
        d.holdByOtherProgram("0", owner: "Canister", tape: "ARCLTO8_117")
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil))
        XCTAssertEqual(d.slot("0"), .tape("ARCLTO8_117"))
        XCTAssertEqual(d.opens["0"] ?? 0, 1, "only the format opened it")
    }

    func testRefusesAnEmptyDriveOrAnotherTape() throws {
        let d = try library()
        // Drive 1 holds a blank tape: ejected when no name is asked, refused when one is.
        XCTAssertThrowsError(try d.eject(drive: "1", tape: "ARCLTO8_117"))
        XCTAssertEqual(d.slot("1"), .blank)
        XCTAssertNoThrow(try d.eject(drive: "1", tape: nil))
        XCTAssertEqual(d.slot("1"), .ejected(nil))
        XCTAssertNoThrow(try d.eject(drive: "1", tape: nil), "ejected already: nothing to do")
        d.unload("1")
        XCTAssertThrowsError(try d.eject(drive: "1", tape: nil)) { XCTAssertTrue(($0 as? TapeError)?.isNoTape == true, "\($0)") }
        XCTAssertThrowsError(try d.eject(drive: "0", tape: "ARCLTO8_200"), "the drive holds another tape than the one named")
        XCTAssertEqual(d.slot("0"), .tape("ARCLTO8_117"))
    }

    func testLTFSEjectWithoutASeamSaysItIsNotAvailable() {
        // A driver without its own eject says so, never pretends.
        final class Bare: TapeDriver {
            let name = "Bare"
            func preflight() -> [PreflightCheck] { [] }
            func drives() throws -> [TapeDrive] { [] }
            func tapeInfo(in drive: String) throws -> TapeInfo? { nil }
            func format(drive: String, _ format: TapeFormat) throws {}
            func mount(drive: String, readOnly: Bool) throws -> URL { URL(fileURLWithPath: "/") }
            func unmount(drive: String) throws {}
            func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {}
        }
        XCTAssertThrowsError(try Bare().eject(drive: "0", tape: nil)) { XCTAssertTrue("\($0)".contains("not available"), "\($0)") }
        XCTAssertFalse(Bare().canEjectBlank)
    }
}

/// LTFS's eject (docs/bridge.md § 7): an `-o ro -o eject` mount, then unmount. Not yet tried on a
/// real drive (step 0); here only its refusals and the arguments it passes.
final class LTFSEjectTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-ltfs-eject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// An ltfs that writes its arguments to `ran` and finds no tape.
    func driver(_ ran: URL) throws -> LTFSDriver {
        let tool = root.appendingPathComponent("ltfs")
        try "#!/bin/sh\necho \"$@\" > '\(ran.path)'\necho '103 LTFS12016E No medium present.'\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let d = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        d.processList = { "" }
        return d
    }

    func testEjectMountsReadOnlyWithLTFSsEjectOption() throws {
        let ran = root.appendingPathComponent("ran")
        let d = try driver(ran)
        XCTAssertFalse(d.canEjectBlank)
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil)) { XCTAssertTrue(($0 as? TapeError)?.isNoTape == true, "\($0)") }
        let args = try String(contentsOf: ran, encoding: .utf8)
        XCTAssertTrue(args.contains("-o ro"), args)
        XCTAssertTrue(args.contains("-o eject"), args)
        XCTAssertTrue(args.contains("-o devname=0"), args)
    }

    func testEjectLeavesADriveAnotherProgramHoldsAlone() throws {
        let ran = root.appendingPathComponent("ran")
        let d = try driver(ran)
        d.processList = { " 68942 /usr/local/canister/bin/ltfs /tmp/x -o devname=0 -o sync_type=time@5 -o volname=OTHER_01 -o daemon_timeout=600 -f" }
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil)) { XCTAssertTrue("\($0)".contains("Canister"), "\($0)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "ltfs never started")
    }

    func testEjectRefusesADriveAnotherAlphaReplicaClaimed() throws {
        let ran = root.appendingPathComponent("ran")
        let d = try driver(ran)
        let other = LTFSDriver(ltfs: nil, mkltfs: nil, mounts: root.appendingPathComponent("Mounts"), logs: root.appendingPathComponent("Logs"))
        try other.claim(drive: "0")
        defer { other.release(drive: "0") }
        XCTAssertThrowsError(try d.eject(drive: "0", tape: nil)) { XCTAssertTrue("\($0)".contains("in use"), "\($0)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "ltfs never started")
    }
}

final class DuplicateSessionTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-dup-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func makeFilm(_ name: String, files: Int) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(60_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 5)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func setUpLibrary() throws -> (FolderTapeDriver, TapeCatalog, [TapeSession.Unit]) {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let d = FolderTapeDriver(library: root.appendingPathComponent("library"), driveCount: 2)
        d.load(nil, in: "0"); d.load(nil, in: "1")
        let pex = try makeFilm("ProjetExemple", files: 3), court = try makeFilm("CourtMetrage", files: 2)
        let units = [TapeSession.Unit(name: "Projet Exemple", source: pex, pathOnTape: "ProjetExemple", bytes: 180_003),
                     TapeSession.Unit(name: "Court métrage", source: court, pathOnTape: "CourtMetrage", bytes: 120_001)]
        return (d, cat, units)
    }

    var options: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }
    let targets = [TapeSession.Target(tape: "ARCLTO8_118", drive: "0", formatIfBlank: true), .init(tape: "ARCLTO8_119", drive: "1", formatIfBlank: true)]

    func testBothTapesSealedWithTheSameHashes() throws {
        let (d, cat, units) = try setUpLibrary()
        let r = try TapeSession(driver: d, catalog: cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)
        XCTAssertTrue(r.isComplete, "\(r.results.map(\.failedUnits))")
        XCTAssertEqual(r.sealedOnAll, ["Projet Exemple", "Court métrage"])
        let a = try cat.files(onTape: "ARCLTO8_118"), b = try cat.files(onTape: "ARCLTO8_119")
        XCTAssertEqual(a.count, 5)
        XCTAssertEqual(a.map { "\($0.path) \($0.xxh128 ?? "") \($0.xxh64 ?? "")" }.sorted(), b.map { "\($0.path) \($0.xxh128 ?? "") \($0.xxh64 ?? "")" }.sorted())
        for t in ["ARCLTO8_118", "ARCLTO8_119"] {
            let onTape = d.library.appendingPathComponent(t)
            XCTAssertTrue(try MHLVerifier.verify(root: onTape.appendingPathComponent("ProjetExemple")).isClean, t)
            XCTAssertTrue(FileManager.default.fileExists(atPath: onTape.appendingPathComponent("AlphaReplica/\(t).jsonl").path), t)
        }
        XCTAssertEqual(d.slot("0"), .tape("ARCLTO8_118"), "never ejected after a write")
    }

    /// A tape that leaves its drive mid-write (its mount checks fail): the watch sees it, the gate
    /// drops that tape for the rest of the job, the other is finished, read back and sealed.
    func testATapeThatLeavesIsDroppedAndTheOtherSealedWithNothingOfItCatalogued() throws {
        let (d, cat, units) = try setUpLibrary()
        d.simulate(drive: "0", bytesPerSecond: 150_000)   // about 2 s for the 300 KB: the per-second watch runs
        let left = ReviewBox(false)
        let r = try TapeSession(driver: d, catalog: cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options) { e in
            if !left.value, case .unit(_, .progress(let p)) = e, p.destinationBytes.count > 1, p.destinationBytes[1] > 60_000 {
                left.value = true
                d.unload("1")   // the cartridge is out: drive 1's mount checks fail from now on
            }
        }
        XCTAssertTrue(left.value)
        XCTAssertEqual(r.results[0].sealedUnits, ["Projet Exemple", "Court métrage"], "drive 0 goes on and seals")
        XCTAssertNil(r.results[0].stopped)
        XCTAssertTrue(r.results[1].sealedUnits.isEmpty)
        XCTAssertNotNil(r.results[1].stopped, "the tape that left stops its side of the session")
        XCTAssertEqual(Set(r.results[1].failedUnits.map(\.unit)), ["Projet Exemple", "Court métrage"])
        XCTAssertEqual(r.sealedOnAll, [], "a film counts once sealed on both")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_118").count, 5)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_119").count, 0, "nothing of the tape that left in the catalogue")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.library.appendingPathComponent("ARCLTO8_119/ProjetExemple/ascmhl").path), "no seal on it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.library.appendingPathComponent("ARCLTO8_119/CourtMetrage").path), "the next film is not started on it")
    }

    /// A drive whose writes fail (its files lose their bytes) while its mount checks pass: the gate
    /// stays open, read-back decides; the other tape is sealed, nothing of the failing one catalogued.
    func testWriteErrorsOnOneTapeLeaveTheOtherSealedAndNothingOfItsTapeCatalogued() throws {
        let (d, cat, units) = try setUpLibrary()
        d.simulate(drive: "1", failAfterBytes: 100_000)
        let r = try TapeSession(driver: d, catalog: cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)
        XCTAssertEqual(r.results[0].sealedUnits, ["Projet Exemple", "Court métrage"], "drive 0 goes on and seals")
        XCTAssertTrue(r.results[1].sealedUnits.isEmpty)
        XCTAssertFalse(r.results[1].failedUnits.isEmpty)
        XCTAssertEqual(r.sealedOnAll, [], "a film counts once sealed on both")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_118").count, 5)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_119").count, 0, "nothing of the failed tape in the catalogue")
    }

    func testAWrongTapeMeansNothingIsWrittenOnEither() throws {
        let (d, cat, units) = try setUpLibrary()
        d.load("ARCLTO8_050", in: "1")
        try d.format(drive: "1", name: "ARCLTO8_050", serial: "050")
        XCTAssertThrowsError(try TapeSession(driver: d, catalog: cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options))
        XCTAssertEqual(d.slot("0"), .blank, "the blank tape in drive 0 was not even formatted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.library.appendingPathComponent("ARCLTO8_118").path))
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_050").count, 0)
    }

    /// The named tape is too small: refused before the blank tape beside it is formatted, nothing written.
    /// (Two blank tapes, the second too small once formatted: `DuplicateReviewTests`.)
    func testATapeTooSmallMeansNothingIsWrittenOrFormatted() throws {
        let (d, cat, units) = try setUpLibrary()
        try d.format(drive: "1", name: "ARCLTO8_119", serial: "000119")
        d.capacity = { $0 == "ARCLTO8_119" ? 200_000 : 12_000_000_000_000 }
        XCTAssertThrowsError(try TapeSession(driver: d, catalog: cat).writeDuplicate(units: units, targets: targets, generation: 8, options: options)) {
            XCTAssertTrue("\($0)".contains("ARCLTO8_119"), "\($0)")
            XCTAssertTrue("\($0)".contains("Nothing was written on either tape"), "\($0)")
        }
        XCTAssertEqual(d.slot("0"), .blank, "the blank tape was not formatted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.library.appendingPathComponent("ARCLTO8_118").path))
        XCTAssertNil(try cat.tape("ARCLTO8_118"), "nor recorded")
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: d.library.appendingPathComponent("ARCLTO8_119").path)) ?? [])
            .allSatisfy { !$0.hasPrefix("ProjetExemple") && !$0.hasPrefix("CourtMetrage") }, "nothing written on the small tape")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_119").count, 0)
    }

    func testRefusesTheSameDriveOrTapeTwice() throws {
        let (d, cat, units) = try setUpLibrary()
        let s = TapeSession(driver: d, catalog: cat)
        XCTAssertThrowsError(try s.writeDuplicate(units: units, targets: [targets[0], .init(tape: "ARCLTO8_119", drive: "0")], generation: 8, options: options))
        XCTAssertThrowsError(try s.writeDuplicate(units: units, targets: [targets[0], .init(tape: "ARCLTO8_118", drive: "1")], generation: 8, options: options))
        XCTAssertThrowsError(try s.writeDuplicate(units: units, targets: [targets[0]], generation: 8, options: options))
    }
}

final class DestinationGateTests: XCTestCase {
    /// The engine drops a destination the gate closes and finishes the others.
    func testAGatedDestinationIsDroppedAndTheOtherSealed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("CARD")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for i in 0..<4 { try Data(repeating: UInt8(i), count: 70_000).write(to: src.appendingPathComponent("clip\(i).mov")) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        var o = CopyOptions(); o.bufferSize = 1 << 15
        o.flushEachFile = false                          // as tape writes: each file finished in turn, the gate met mid-copy
        final class Count: @unchecked Sendable { var files = 0; let lock = NSLock()
            func add() { lock.lock(); files += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return files } }
        let written = Count()
        let e = CopyEngine(journal: nil)
        e.hooks.retryPause = 0
        e.hooks.destinationGate = { d in d == 1 && written.value >= 4 ? "drive 1 lost its tape" : nil }
        e.hooks.afterFileWritten = { _, _, _ in written.add() }
        let r = try e.run(CopyJobSpec(source: src, destinations: [a, b], options: o))
        XCTAssertEqual(r.destinations[0].state, .sealed)
        XCTAssertNotEqual(r.destinations[1].state, .sealed)
        XCTAssertTrue(r.destinations[1].failures.contains { $0.detail.contains("drive 1 lost its tape") })
    }
}
