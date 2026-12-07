import XCTest
import SQLite3
@testable import ReplicaTape
import ReplicaEngine

/// The review of SPEC § 3.8 steps 1–3 (2026-12-07): what must never happen to a tape, to the
/// catalogue, or to a drive another process uses. Several tests are the reviewer's probes, kept.
final class TapeSafetyTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        // Folders a test made unreadable or read-only get their permissions back before removal.
        if let e = FileManager.default.enumerator(atPath: root.path) {
            while let p = e.nextObject() as? String { chmod(root.appendingPathComponent(p).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    var library: URL { root.appendingPathComponent("library") }
    var smallBuffers: CopyOptions { var o = CopyOptions(); o.bufferSize = 1 << 16; return o }

    func row(_ tape: String, _ path: String, size: UInt64 = 10, xxh64: String? = nil, xxh128: String? = nil) -> TapeCatalog.FileRow {
        TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: xxh64, xxh128: xxh128)
    }

    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite")) }

    func tapeFolder(_ name: String, files: [String: Int]) throws -> URL {
        let t = library.appendingPathComponent(name)
        for (path, size) in files {
            let u = t.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(size % 251), count: size).write(to: u)
        }
        try FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
        return t
    }

    func session(_ d: TapeDriver, _ cat: TapeCatalog) -> TapeSession {
        let s = TapeSession(driver: d, catalog: cat); s.holdFullSpeed = false; return s
    }

    func source(_ name: String, files: Int, size: Int = 40_000) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(size + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 5)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    // MARK: 1. erase acts on the tape in the drive, read under the claim

    /// The operator confirmed ARCLTO8_117 (the name the pane read earlier); meanwhile the cartridge was
    /// swapped. Nothing is erased, and the other tape's catalogue stays.
    func testEraseOfATapeSwappedSinceItWasReadIsRefused() throws {
        let cat = try catalogue()
        _ = try tapeFolder("ARCLTO8_117", files: ["Film/a.mov": 10])
        _ = try tapeFolder("ARCLTO8_118", files: ["Film/b.mov": 20])
        try cat.recordFormat("ARCLTO8_118", generation: 8, capacity: 0)
        try cat.addFiles([row("ARCLTO8_118", "Film/b.mov", size: 20)])
        let d = FolderTapeDriver(library: library)
        d.load("ARCLTO8_117")
        let confirmed = try d.loadedTape(in: "0")
        XCTAssertEqual(confirmed, "ARCLTO8_117")
        d.load("ARCLTO8_118")                                   // swapped after the sheet opened
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_200", serial: "261207", erase: true), drive: "0",
                                                       driver: d, catalog: cat, generation: 8, confirmed: confirmed)) {
            XCTAssertTrue($0 is TapeFormatting.NotTheTapeConfirmed, "\($0)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.appendingPathComponent("ARCLTO8_118/Film/b.mov").path), "the other tape is intact")
        XCTAssertEqual(try cat.tape("ARCLTO8_118")?.fileCount, 1)
        XCTAssertNil(try cat.tape("ARCLTO8_200"))

        // A blank tape expected, a volume found: refused too; and a volume confirmed, a blank found.
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_200", serial: "261207"), drive: "0",
                                                       driver: d, catalog: cat, generation: 8, confirmed: nil))
        d.load(nil)
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "ARCLTO8_200", serial: "261207"), drive: "0",
                                                       driver: d, catalog: cat, generation: 8, confirmed: "ARCLTO8_118"))
        XCTAssertNil(try d.loadedTape(in: "0"), "still blank")
        // The tape confirmed is the one in the drive: erased.
        d.load("ARCLTO8_118")
        try TapeFormatting.format(TapeFormat(name: "ARCLTO8_200", serial: "261207"), drive: "0", driver: d, catalog: cat, generation: 8, confirmed: "ARCLTO8_118")
        XCTAssertEqual(try d.loadedTape(in: "0"), "ARCLTO8_200")
        XCTAssertNil(try cat.tape("ARCLTO8_118"))
    }

    /// While a format runs, no other driver can take the drive between the look and mkltfs.
    func testFormatHoldsTheDriveFromTheLookToTheFormat() throws {
        _ = try tapeFolder("ARCLTO8_117", files: [:])
        final class Spy: TapeDriver {
            let inner: FolderTapeDriver, other: FolderTapeDriver
            var otherCouldClaim: Bool?
            init(_ a: FolderTapeDriver, _ b: FolderTapeDriver) { inner = a; other = b }
            var name: String { inner.name }
            func drives() throws -> [TapeDrive] { try inner.drives() }
            func tapeInfo(in drive: String) throws -> TapeInfo? { try inner.tapeInfo(in: drive) }
            func format(drive: String, _ format: TapeFormat) throws {
                otherCouldClaim = (try? other.claim(drive: drive)) != nil
                try inner.format(drive: drive, format)
            }
            func mount(drive: String, readOnly: Bool) throws -> URL { try inner.mount(drive: drive, readOnly: readOnly) }
            func unmount(drive: String) throws { try inner.unmount(drive: drive) }
            func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {}
            func preflight() -> [PreflightCheck] { [] }
            func claim(drive: String) throws { try inner.claim(drive: drive) }
            func release(drive: String) { inner.release(drive: drive) }
        }
        let a = FolderTapeDriver(library: library), b = FolderTapeDriver(library: library)
        a.load("ARCLTO8_117")
        let spy = Spy(a, b)
        try TapeFormatting.format(TapeFormat(name: "ARCLTO8_118", serial: "261207"), drive: "0", driver: spy, catalog: nil, generation: 8, confirmed: "ARCLTO8_117")
        XCTAssertEqual(spy.otherCouldClaim, false)
    }

    // MARK: 2. a mount is only unmounted by its holder; a session checks its mount

    func testADriveAnotherDriverMountedIsNotUnmounted() throws {
        _ = try tapeFolder("ARCLTO8_117", files: ["a": 1])
        let a = FolderTapeDriver(library: library), b = FolderTapeDriver(library: library)
        a.load("ARCLTO8_117")
        let mp = try a.mount(drive: "0", readOnly: false)
        XCTAssertThrowsError(try b.unmount(drive: "0"), "another AlphaReplica process may be writing there")
        XCTAssertNoThrow(try a.verifyMount(drive: "0", root: mp, tape: "ARCLTO8_117", writable: true), "still mounted")
        XCTAssertNoThrow(try b.unmount(drive: "1"), "a drive nobody holds: nothing to do")
        try a.unmount(drive: "0")
        XCTAssertThrowsError(try a.verifyMount(drive: "0", root: mp, tape: "ARCLTO8_117", writable: true))
    }

    /// The tape goes away while the first item is written: nothing more is written, nothing is
    /// sealed, the tape's own index is not written into a mount point that is no longer the tape.
    func testSessionStopsWhenItsTapeIsNoLongerMounted() throws {
        let cat = try catalogue()
        let d = FolderTapeDriver(library: library)
        d.load(nil)
        let units = [TapeSession.Unit(name: "A", source: try source("A", files: 2), pathOnTape: "A", bytes: 80_001),
                     TapeSession.Unit(name: "B", source: try source("B", files: 2), pathOnTape: "B", bytes: 80_001)]
        var pulled = false
        let r = try session(d, cat).write(units: units, to: "ARCLTO8_400", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers) { e in
            if case .unit("A", _) = e, !pulled { pulled = true; d.load("ARCLTO8_999") }   // another cartridge, as after an eject
        }
        XCTAssertNotNil(r.stopped)
        XCTAssertTrue(r.sealedUnits.isEmpty)
        XCTAssertEqual(Set(r.failedUnits.map(\.unit)), ["A", "B"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("ARCLTO8_400/B").path), "B was not written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("ARCLTO8_400/AlphaReplica").path), "no index written")
        XCTAssertEqual(try cat.tape("ARCLTO8_400")?.fileCount, 0, "nothing catalogued as sealed")
    }

    // MARK: 3. the simulated library

    /// Formatting a blank simulated tape under the name of a folder already there never removes it.
    func testSimulatedFormatNeverRemovesAnotherFolder() throws {
        _ = try tapeFolder("Projects", files: ["Film/a.mov": 100])
        let d = FolderTapeDriver(library: library, driveCount: 2)
        XCTAssertThrowsError(try TapeFormatting.format(TapeFormat(name: "Projects", serial: "261207"), drive: "1", driver: d,
                                                       catalog: try catalogue(), generation: nil, confirmed: nil))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.appendingPathComponent("Projects/Film/a.mov").path))
    }

    // MARK: 4–5. an index is the whole tape or nothing

    func testIndexOfAMountThatWentAwayRecordsNothing() throws {
        let cat = try catalogue()
        try cat.recordFormat("ARCLTO8_090", generation: 8, capacity: 0)
        try cat.addFiles([row("ARCLTO8_090", "Film/a.mov", size: 1000), row("ARCLTO8_090", "Film/b.mov", size: 2000)])
        let gone = library.appendingPathComponent("ARCLTO8_090")   // never created: as a mount point whose ltfs died
        XCTAssertThrowsError(try TapeIndexer(root: gone, tape: "ARCLTO8_090").run(hash: false, catalog: cat))
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_090").count, 2)

        // Mounted at the start, gone at the end of the listing: nothing recorded either.
        let t = try tapeFolder("ARCLTO8_090", files: ["Film/a.mov": 1000])
        var checks = 0
        let ix = TapeIndexer(root: t, tape: "ARCLTO8_090", verify: { checks += 1; if checks > 1 { throw TapeError("gone") } })
        XCTAssertThrowsError(try ix.run(hash: false, catalog: cat))
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_090").count, 2)
    }

    func testIndexOfAnUnreadableFolderRecordsNothing() throws {
        try XCTSkipIf(getuid() == 0, "root reads every folder")
        let cat = try catalogue()
        let t = try tapeFolder("ARCLTO8_091", files: ["Open/a.mov": 100, "Locked/b.mov": 200])
        try cat.recordFormat("ARCLTO8_091", generation: 8, capacity: 0)
        try cat.addFiles([row("ARCLTO8_091", "Open/a.mov", size: 100), row("ARCLTO8_091", "Locked/b.mov", size: 200)])
        chmod(t.appendingPathComponent("Locked").path, 0)
        defer { chmod(t.appendingPathComponent("Locked").path, 0o755) }
        XCTAssertThrowsError(try TapeIndexer(root: t, tape: "ARCLTO8_091").run(hash: false, catalog: cat))
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_091").map(\.path), ["Locked/b.mov", "Open/a.mov"])
    }

    /// Hidden files a session wrote, and an item under AlphaReplica/, stay in the catalogue after an
    /// index; only the tape's own index file is left out. An item cannot be put at AlphaReplica/ itself.
    func testIndexKeepsHiddenFilesAndItemsUnderAlphaReplica() throws {
        let cat = try catalogue()
        let d = FolderTapeDriver(library: library)
        d.load(nil)
        let src = root.appendingPathComponent("RAID/Project")
        try FileManager.default.createDirectory(at: src.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 3000).write(to: src.appendingPathComponent("clip.mov"))
        try Data(repeating: 2, count: 300).write(to: src.appendingPathComponent(".env"))
        try Data(repeating: 3, count: 400).write(to: src.appendingPathComponent(".git/config"))
        let s = session(d, cat)
        let r = try s.write(units: [.init(name: "Project", source: src, pathOnTape: "Project", bytes: 3700),
                                    .init(name: "Mine", source: src, pathOnTape: "AlphaReplica/src", bytes: 3700),
                                    .init(name: "Bad", source: src, pathOnTape: "alphareplica", bytes: 3700)],
                            to: "ARCLTO8_092", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        XCTAssertEqual(r.sealedUnits, ["Project", "Mine"])
        XCTAssertEqual(r.failedUnits.map(\.unit), ["Bad"], "AlphaReplica's own folder on the tape is reserved")
        let written = Set(try cat.files(onTape: "ARCLTO8_092").map(\.path))
        XCTAssertTrue(written.isSuperset(of: ["Project/.env", "Project/.git/config", "Project/clip.mov", "AlphaReplica/src/.env"]))

        let mp = try d.mount(drive: "0", readOnly: true)
        let ir = try TapeIndexer(root: mp, tape: "ARCLTO8_092").run(hash: false, catalog: cat)
        try d.unmount(drive: "0")
        let after = try cat.files(onTape: "ARCLTO8_092")
        XCTAssertTrue(Set(after.map(\.path)).isSuperset(of: written), "nothing the session sealed leaves the catalogue")
        XCTAssertFalse(after.contains { $0.path == TapeIndexer.ownIndexPath("ARCLTO8_092") })
        XCTAssertEqual(ir.files, after.count)
        XCTAssertNotNil(after.first { $0.path == "Project/.env" }?.xxh128, "the hashes the session recorded stay")
        XCTAssertThrowsError(try TapePath.validate("AlphaReplica"))
        XCTAssertNoThrow(try TapePath.validate("AlphaReplica/src"))
    }

    /// One file that cannot be read does not stop the hashing: the others are read, it is reported.
    func testOneUnreadableFileDoesNotStopTheHashing() throws {
        try XCTSkipIf(getuid() == 0, "root reads every file")
        let cat = try catalogue()
        let t = try tapeFolder("ARCLTO8_093", files: ["Film/a.mov": 100, "Film/b.mov": 100, "Film/c.mov": 100, "Film/d.mov": 100])
        chmod(t.appendingPathComponent("Film/b.mov").path, 0)
        let r = try TapeIndexer(root: t, tape: "ARCLTO8_093").run(hash: true, catalog: cat)
        XCTAssertEqual(r.hashed, 3)
        XCTAssertEqual(r.unreadable.map(\.path), ["Film/b.mov"])
        let rows = try cat.files(onTape: "ARCLTO8_093")
        XCTAssertEqual(rows.filter { $0.xxh128 != nil }.map(\.path), ["Film/a.mov", "Film/c.mov", "Film/d.mov"])
        XCTAssertEqual(rows.count, 4, "the unreadable file is listed")
    }

    /// The listing before an append that cannot be read whole stops the session before any write.
    func testSessionDoesNotAppendWhenTheTapeCannotBeListed() throws {
        try XCTSkipIf(getuid() == 0, "root reads every folder")
        let cat = try catalogue()
        let t = try tapeFolder("ARCLTO8_094", files: ["Old/a.mov": 100, "Locked/b.mov": 100])
        chmod(t.appendingPathComponent("Locked").path, 0)
        let d = FolderTapeDriver(library: library)
        d.load("ARCLTO8_094")
        XCTAssertThrowsError(try session(d, cat).write(units: [.init(name: "N", source: try source("N", files: 1), pathOnTape: "N", bytes: 40_000)],
                                                       to: "ARCLTO8_094", drive: "0", generation: 8, formatIfBlank: false, options: smallBuffers))
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.appendingPathComponent("N").path))
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_094").isEmpty)
    }

    // MARK: 6. read-only

    func testRestoreMountsReadOnlyAndReadOnlyRefusesWrites() throws {
        let cat = try catalogue()
        let d = FolderTapeDriver(library: library)
        d.load(nil)
        _ = try session(d, cat).write(units: [.init(name: "F", source: try source("F", files: 2), pathOnTape: "F", bytes: 80_001)],
                                      to: "ARCLTO8_095", drive: "0", generation: 8, formatIfBlank: true, options: smallBuffers)
        let before = d.mountLog.count
        let r = try TapeRestore.restore(paths: ["F/MASTER/reel0.mov"], tape: "ARCLTO8_095", drive: "0", driver: d, catalog: cat,
                                        destination: root.appendingPathComponent("BACK"))
        XCTAssertTrue(r.isVerified)
        XCTAssertEqual(d.mountLog.dropFirst(before).map(\.readOnly), [true], "a restore mounts read-only")

        let mp = try d.mount(drive: "0", readOnly: true)
        XCTAssertThrowsError(try Data([1]).write(to: mp.appendingPathComponent("F/new.bin")), "a read-only mount refuses a write")
        XCTAssertThrowsError(try d.verifyMount(drive: "0", root: mp, tape: "ARCLTO8_095", writable: true))
        try d.unmount(drive: "0")
        XCTAssertNoThrow(try Data([1]).write(to: mp.appendingPathComponent("F/new.bin")), "permissions given back")

        _ = try d.mount(drive: "0", readOnly: false)
        XCTAssertThrowsError(try d.mount(drive: "0", readOnly: true), "a writable mount is never handed out read-only")
        try d.unmount(drive: "0")
    }

    /// Claims nest across a remount: unmounting gives back only the mount's own claim.
    func testNestedClaimsWithARemount() throws {
        _ = try tapeFolder("ARCLTO8_096", files: ["a": 1])
        let a = FolderTapeDriver(library: library), b = FolderTapeDriver(library: library)
        a.load("ARCLTO8_096")
        try a.claim(drive: "0")                                     // a session's claim
        _ = try a.mount(drive: "0", readOnly: true)
        let mp = try a.mount(drive: "0", readOnly: false)           // mounted again for writing
        XCTAssertNoThrow(try Data([1]).write(to: mp.appendingPathComponent("b")))
        try a.unmount(drive: "0")
        XCTAssertNotNil(b.holder(of: "0"), "the session's claim still holds the drive")
        XCTAssertThrowsError(try b.claim(drive: "0"))
        a.release(drive: "0")
        XCTAssertNil(b.holder(of: "0"))
        XCTAssertNoThrow(try b.claim(drive: "0"))
        b.release(drive: "0")
    }

    // MARK: 8. locks

    /// Asking who holds a drive (a shared lock for an instant) never makes another driver's claim fail.
    func testAskingWhoHoldsADriveNeverMakesAClaimFail() throws {
        let folder = root.appendingPathComponent("Mounts")
        let a = DriveLocks(folder: folder), b = DriveLocks(folder: folder)
        try a.claim("0"); a.release("0")
        let stop = Locked(false)
        let t = Thread { while !stop.value { _ = b.holder("0") } }
        t.start()
        defer { stop.value = true }
        var failures = 0
        for _ in 0..<3000 { do { try a.claim("0"); a.release("0") } catch { failures += 1 } }
        XCTAssertEqual(failures, 0)
    }

    /// The lock of a process that died is free at once, and a released lock names nobody.
    func testLockOfADeadProcessIsFree() throws {
        let locks = DriveLocks(folder: root.appendingPathComponent("Mounts"))
        try FileManager.default.createDirectory(at: locks.folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", "use Fcntl ':flock'; open(my $f, '+>>', $ARGV[0]) or die; flock($f, LOCK_EX) or die; print $f \"99999\\tghost\\n\"; sleep 30;", locks.url("0").path]
        try p.run()
        let deadline = Date().addingTimeInterval(5)
        while locks.holder("0") == nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertNotNil(locks.holder("0"))
        kill(p.processIdentifier, SIGKILL); p.waitUntilExit()
        XCTAssertNil(locks.holder("0"))
        try locks.claim("0")
        locks.release("0")
        XCTAssertEqual(try Data(contentsOf: locks.url("0")).count, 0, "emptied when released")
    }

    func testBusyDrivesSeeFormatsAndChecksOfOtherPrograms() {
        let ps = """
          101 /usr/local/canister/bin/mkltfs --device=1 --volume-name=ARCLTO8_120 --tape-serial=261207
          102 /opt/vendor/bin/ltfsck 2
          103 /Applications/AlphaReplica.app/Contents/Helpers/LTFS/bin/mkltfs --config=/x/ltfs.conf --device=3 --volume-name=ARCLTO8_121
          104 /usr/bin/grep mkltfs
        """
        let b = LTFSDriver.busyDrives(processList: ps)
        XCTAssertEqual(b["1"]?.owner, "Canister")
        XCTAssertEqual(b["1"]?.tape, "ARCLTO8_120")
        XCTAssertEqual(b["2"]?.owner, "another program")
        XCTAssertEqual(b["3"]?.owner, "AlphaReplica")
        XCTAssertEqual(b.count, 3)
    }

    // MARK: 7. the scheduler (docs/bridge.md § 10)

    /// A drive another program held is looked at again by the ordinary looks once it is let go.
    func testADriveLetGoByAnotherProgramIsFoundAgain() throws {
        _ = try tapeFolder("ARCLTO8_097", files: [:])
        let d = FolderTapeDriver(library: library, driveCount: 2)
        d.load("ARCLTO8_097", in: "1"); d.unload("0")
        d.holdByOtherProgram("1", owner: "Canister", tape: "ARCLTO8_097")
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.emptyEvery = 0
        s.look(with: d)
        XCTAssertEqual(s.drive("1")?.heldBy?.owner, "Canister")
        d.holdByOtherProgram("1", owner: nil)
        XCTAssertEqual(try s.waitForTape("ARCLTO8_097", job: "j", driver: d, timeout: 2, pause: 0.05), "1")
    }

    /// The tape may be in a drive not looked at yet: that comes before asking for it in an empty one.
    func testUnknownDrivesAreLookedAtBeforeAnInsert() {
        let s = TapeDriveScheduler(drives: ["0", "1"])
        s.saw("0", holds: .empty)
        XCTAssertEqual(s.decide(tape: "ARCLTO8_117"), .look(drives: ["1"]))
    }

    /// A drive LTFS cannot read is not mounted again every second.
    func testADriveWhoseLookFailedIsTriedLessOften() {
        final class Failing: TapeDriver {
            var name = "failing"; var looks = 0
            func drives() throws -> [TapeDrive] { [] }
            func tapeInfo(in drive: String) throws -> TapeInfo? { looks += 1; throw TapeError("LTFS could not mount drive \(drive): LTFS11331E") }
            func format(drive: String, _ format: TapeFormat) throws {}
            func mount(drive: String, readOnly: Bool) throws -> URL { throw TapeError("no") }
            func unmount(drive: String) throws {}
            func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {}
            func preflight() -> [PreflightCheck] { [] }
        }
        let f = Failing()
        let s = TapeDriveScheduler(drives: ["0"])
        let t0 = Date()
        for i in 0..<10 { s.look(with: f, now: t0.addingTimeInterval(Double(i))) }
        XCTAssertEqual(f.looks, 1)
        XCTAssertNotNil(s.drive("0")?.problem)
        s.look(with: f, now: t0.addingTimeInterval(s.failedEvery))
        XCTAssertEqual(f.looks, 2)
        s.lookSoon("0")
        s.look(with: f, now: t0.addingTimeInterval(s.failedEvery + 1))
        XCTAssertEqual(f.looks, 3, "unless asked")
    }

    /// Two jobs wait for new (blank) tapes: each is proposed its own drive, and a blank tape put in a
    /// drive is the job's that was proposed that drive (§ 5).
    func testBlankTapesAreTiedToTheirDrive() {
        let s = TapeDriveScheduler(drives: ["0", "1"])
        let t0 = Date()
        s.saw("0", holds: .empty); s.saw("1", holds: .empty)
        let a = TapeDriveScheduler.Job(id: "A", tape: "NEW_A", created: t0, blankAllowed: true)
        let b = TapeDriveScheduler.Job(id: "B", tape: "NEW_B", created: t0 + 1, blankAllowed: true)
        s.enqueue(a); s.enqueue(b)
        XCTAssertEqual(s.decide(for: a), .insert(drive: "0"))
        XCTAssertEqual(s.decide(for: b), .insert(drive: "1"), "not the drive proposed to A")
        XCTAssertEqual(s.decide(for: a), .insert(drive: "0"), "a proposal stays")
        s.saw("1", holds: .blank)
        XCTAssertEqual(s.start().map { "\($0.job.id)>\($0.drive)" }, ["B>1"], "the blank in drive 1 is B's")
        // After the job, the drive holds what it formatted, not a blank tape: looked at again.
        s.giveBack("1")
        XCTAssertEqual(s.drive("1")?.holds, .unknown)
        XCTAssertTrue(s.start().isEmpty, "A does not take drive 1 on a stale 'blank'")
    }

    // MARK: 9–10. the catalogue

    /// Rows kept for later of a tape since erased are dropped; rows of a tape the catalogue no longer
    /// lists bring the tape back with them.
    func testPendingRowsOfAnErasedTapeAreDropped() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url)
        try cat.upsertTape("ARCLTO8_100", generation: 8, capacity: 0, origin: "replica")
        try cat.keepForLater([row("ARCLTO8_100", "Film/a.mov", size: 1000, xxh128: String(repeating: "a", count: 32))], at: Date(timeIntervalSince1970: 1_796_000_000))
        try cat.recordFormat("ARCLTO8_100", generation: 8, capacity: 0, erased: "ARCLTO8_100", at: Date(timeIntervalSince1970: 1_796_000_100))
        let again = try TapeCatalog(url: url)
        try again.addPending()
        XCTAssertTrue(try again.files(onTape: "ARCLTO8_100").isEmpty)

        // Kept before a format the catalogue learnt otherwise (another process): dropped all the same.
        try cat.keepForLater([row("ARCLTO8_101", "x.mov", size: 5)], at: Date(timeIntervalSince1970: 1_796_000_000))
        try TapeCatalog(url: url).recordFormat("ARCLTO8_101", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_796_000_100))
        try cat.keepForLater([row("ARCLTO8_102", "y.mov", size: 5)])
        XCTAssertEqual(try cat.addPending(), 1)
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_101").isEmpty)
        XCTAssertEqual(try cat.tape("ARCLTO8_102")?.fileCount, 1, "a tape the catalogue did not list comes with its rows")

        // Removed: its batches go too.
        try cat.keepForLater([row("ARCLTO8_102", "z.mov", size: 5)])
        try cat.removeTape("ARCLTO8_102")
        XCTAssertEqual(try cat.addPending(), 0)
        XCTAssertNil(try cat.tape("ARCLTO8_102"))
    }

    /// Rows read from a tape's index and kept for later are added later the same way: known hashes stay.
    func testIndexRowsKeptForLaterKeepWhatIsKnown() throws {
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_103", generation: 8, capacity: 0, origin: "replica")
        try cat.addFiles([row("ARCLTO8_103", "a.mov", size: 10, xxh128: String(repeating: "a", count: 32))])
        try cat.keepForLater([row("ARCLTO8_103", "a.mov", size: 10), row("ARCLTO8_103", "b.mov", size: 20)], mode: .keepKnown)
        XCTAssertEqual(try cat.addPending(), 2)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_103").first { $0.path == "a.mov" }?.xxh128, String(repeating: "a", count: 32))
    }

    /// A file kept for later by 0.3's first build (a bare array of rows) is still added.
    func testPendingFileOfTheFirstBuildIsAdded() throws {
        let cat = try catalogue()
        try FileManager.default.createDirectory(at: cat.pendingFolder, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode([row("ARCLTO8_104", "a.mov")]).write(to: cat.pendingFolder.appendingPathComponent("old.json"))
        XCTAssertEqual(try cat.addPending(), 1)
        XCTAssertEqual(try cat.tape("ARCLTO8_104")?.fileCount, 1)
    }

    /// A format the catalogue cannot record now (another process holds it) is recorded later; the old
    /// files are not left listed silently.
    func testFormatRecordWaitsWhenTheCatalogueIsLocked() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        let cat = try TapeCatalog(url: url, busyTimeout: 0.05)
        try cat.upsertTape("ARCLTO8_105", generation: 8, capacity: 0, origin: "replica")
        try cat.addFiles([row("ARCLTO8_105", "old.mov")])
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let warnings = try cat.recordFormatSafely("ARCLTO8_105", generation: 8, capacity: 0, erased: "ARCLTO8_105",
                                                  at: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        try cat.addPending()
        XCTAssertEqual(try cat.tape("ARCLTO8_105")?.fileCount, 0, "the old files are gone once recorded")
        XCTAssertEqual(try cat.tape("ARCLTO8_105")?.formatted, Date(timeIntervalSince1970: 1_796_000_000))
    }

    /// Opening an up-to-date catalogue only reads: another process writing does not make it wait or fail.
    func testOpeningNeedsNoWriteLock() throws {
        let url = root.appendingPathComponent("tapes.sqlite")
        try TapeCatalog(url: url).upsertTape("ARCLTO8_106", generation: 8, capacity: 0, origin: "replica")
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let start = Date()
        let c = try TapeCatalog(url: url, openTimeout: 0.2)
        XCTAssertEqual(try c.tapes().map(\.name), ["ARCLTO8_106"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.15)
        sqlite3_exec(other, "COMMIT", nil, nil, nil)
    }

    /// One file named in two Unicode forms (decomposed by one tool, composed by another) is one row.
    func testOneFileInTwoUnicodeFormsIsOneRow() throws {
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_107", generation: 8, capacity: 0, origin: "replica")
        try cat.addFiles([row("ARCLTO8_107", "Sce\u{0300}ne/a.mov", size: 1000)], mode: .keepKnown)
        try cat.addFiles([row("ARCLTO8_107", "Sc\u{00E8}ne/a.mov", size: 1000, xxh64: "00000000000000aa")], mode: .keepKnown)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_107").count, 1)
        XCTAssertEqual(try cat.tape("ARCLTO8_107")?.used, 1000)
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_107", under: "Sce\u{0300}ne").count, 1)
        XCTAssertEqual(try cat.search("Sce\u{0300}ne").count, 1)
    }

    /// The format date is kept to the second: what an export says is what was recorded.
    func testFormatDateIsWholeSeconds() throws {
        let cat = try catalogue()
        try cat.recordFormat("ARCLTO8_108", generation: 8, capacity: 0, at: Date(timeIntervalSince1970: 1_796_000_000.789))
        XCTAssertEqual(try cat.tape("ARCLTO8_108")?.formatted, Date(timeIntervalSince1970: 1_796_000_000))
    }

    /// A tape erased under another name no longer exists: a Canister catalogue of it is not imported
    /// again, and the export names it in erased.json.
    func testAnErasedTapeIsNotImportedAgain() throws {
        let cat = try catalogue()
        try cat.upsertTape("ARCLTO8_109", generation: 8, capacity: 0, origin: "canister")
        try cat.recordFormat("ARCLTO8_110", generation: 8, capacity: 0, erased: "ARCLTO8_109", at: Date(timeIntervalSince1970: 1_800_000_000))
        let canister = root.appendingPathComponent("Canister")
        let f = canister.appendingPathComponent("Catalogs/ARCLTO8_109 (260913)/Old/a.mov")
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: f)
        let s = try CanisterImport.run(canisterFolder: canister, into: cat)
        XCTAssertEqual(s.skipped, ["ARCLTO8_109"])
        XCTAssertNil(try cat.tape("ARCLTO8_109"))
        let out = root.appendingPathComponent("Export")
        _ = try CatalogExport.exportAll(catalog: cat, to: out)
        let erased = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("erased.json"))) as? [[String: Any]]
        XCTAssertEqual(erased?.first?["name"] as? String, "ARCLTO8_109")
        XCTAssertEqual(erased?.first?["renamed"] as? String, "ARCLTO8_110")
        XCTAssertEqual(erased?.first?["erased"] as? String, "2027-01-15T08:00:00Z")
        // Formatted again under that name later: it exists again.
        try cat.recordFormat("ARCLTO8_109", generation: 8, capacity: 0)
        XCTAssertTrue(try cat.erasedTapes().isEmpty)
    }

    /// Canister's catalogue folder carries a day, AlphaReplica's format an instant: the day decides,
    /// and on the format's own day the folder's time does.
    func testCanisterDayAgainstAFormatInstant() throws {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Brussels")!
        let folder = root.appendingPathComponent("Catalogs/T (261207)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 15))!
        XCTAssertFalse(CanisterImport.isAfter(catalogueDay: " (261206)", folder: folder, format: format, calendar: cal))
        XCTAssertTrue(CanisterImport.isAfter(catalogueDay: " (261208)", folder: folder, format: format, calendar: cal))
        try FileManager.default.setAttributes([.modificationDate: format.addingTimeInterval(3600)], ofItemAtPath: folder.path)
        XCTAssertTrue(CanisterImport.isAfter(catalogueDay: " (261207)", folder: folder, format: format, calendar: cal), "catalogued after the format that day")
        try FileManager.default.setAttributes([.modificationDate: format.addingTimeInterval(-3600)], ofItemAtPath: folder.path)
        XCTAssertFalse(CanisterImport.isAfter(catalogueDay: " (261207)", folder: folder, format: format, calendar: cal))
        try FileManager.default.setAttributes([.modificationDate: format.addingTimeInterval(86_400 * 3)], ofItemAtPath: folder.path)
        XCTAssertFalse(CanisterImport.isAfter(catalogueDay: " (261207)", folder: folder, format: format, calendar: cal), "same day, time unknown: older")
    }

    /// An export from a catalogue with no tape (new, or the wrong file) deletes nothing.
    func testExportOfAnEmptyCatalogueDeletesNothing() throws {
        let out = root.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: out.appendingPathComponent("tapes"), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: out.appendingPathComponent("tapes/ARCLTO8_111.jsonl"))
        try Data("[{\"name\":\"ARCLTO8_111\"}]".utf8).write(to: out.appendingPathComponent("tapes.json"))
        XCTAssertEqual(try CatalogExport.exportAll(catalog: try catalogue(), to: out), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("tapes/ARCLTO8_111.jsonl").path))
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("tapes.json"), encoding: .utf8), "[{\"name\":\"ARCLTO8_111\"}]",
                       "tapes.json is not replaced by an empty list")
        // A folder with no export yet gets one, even empty.
        let fresh = root.appendingPathComponent("Fresh")
        XCTAssertEqual(try CatalogExport.exportAll(catalog: try catalogue(), to: fresh), 0)
        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: fresh.appendingPathComponent("tapes.json"))) as? [Any]
        XCTAssertEqual(list?.count, 0)
    }

    // MARK: tape paths

    func testALinkThatLeadsNowhereIsRefused() throws {
        let tape = try tapeFolder("ARCLTO8_112", files: [:])
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(atPath: tape.appendingPathComponent("dangling").path,
                                                   withDestinationPath: outside.appendingPathComponent("notyet").path)
        XCTAssertThrowsError(try TapePath.destination(for: "dangling", root: tape))
        XCTAssertThrowsError(try TapePath.destination(for: "dangling/sub", root: tape))
        XCTAssertNoThrow(try TapePath.destination(for: "Film\u{2215}..\u{2215}x", root: tape), "a division slash is a plain character")
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; f(&v) }
}
