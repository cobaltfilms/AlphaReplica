import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaEngine

// The review of the two-drive tape code (2026-12-07), its eject findings: an eject confirmed by a
// look (L2), the exclusive claim (E1), a restore that ejects from its own mount.

final class LTFSEjectReviewTests: ReviewCase {
    /// L2. A named eject through LTFS: a tape not identified just before is read first (two mounts);
    /// one a look named seconds ago is ejected with a single `-o ro -o eject` mount. Either way the
    /// drive is looked at after, and « ejected » only when it answers empty (no mount then).
    func testL2_ANamedEjectMountsOnceWhenTheTapeWasJustIdentified() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: fake.drv, drive: "1", tape: "ARCLTO8_202", identified: true), .inMouth)
        let runs = fake.lines(fake.ranLTFS)
        XCTAssertEqual(runs.count, 1, "one mount, the ejecting one: \(runs)")
        XCTAssertTrue(runs[0].contains("-o ro -o eject"), runs[0])
        XCTAssertTrue(fake.isEjected)

        let again = try FakeLTFS(root.appendingPathComponent("ltfs2"), volume: "ARCLTO8_202")
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: again.drv, drive: "1", tape: "ARCLTO8_202"), .inMouth)
        let two = again.lines(again.ranLTFS)
        XCTAssertEqual(two.count, 2, "read the name, then eject: \(two)")
        XCTAssertFalse(two[0].contains("-o eject")); XCTAssertTrue(two[1].contains("-o ro -o eject"))
    }

    /// An eject that returns without error while the drive keeps its cartridge is not reported done:
    /// the look finds the tape still there.
    func testAnEjectTheDriveIgnoredIsNotReportedDone() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.keepTape()
        let outcome = try TapeEject.ejectAndLook(driver: fake.drv, drive: "1", tape: "ARCLTO8_202", identified: true)
        XCTAssertEqual(outcome, .stillIn("ARCLTO8_202"))
        XCTAssertTrue(outcome.words(drive: "1", tape: "ARCLTO8_202").contains("still in the drive"))
    }

    /// A tape just identified under one name that turns out another on the ejecting mount: LTFS's
    /// option ejects it all the same, and the error says so.
    func testAnIdentifiedEjectThatFindsAnotherVolumeSaysItCameOut() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_999")
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: "ARCLTO8_202", identified: true)) {
            XCTAssertTrue("\($0)".contains("ejected it all the same"), "\($0)")
        }
        XCTAssertEqual(TapeEject.look(driver: fake.drv, drive: "1"), .inMouth)
    }

    /// L3. Eject while another living process's ltfs is on the mount point: refused, nothing run.
    func testL3_EjectRefusedWhileMountedByAnother() throws {
        let fake = try FakeLTFS(root.appendingPathComponent("ltfs"), volume: "ARCLTO8_202")
        fake.otherProcessMounts()
        XCTAssertThrowsError(try fake.drv.eject(drive: "1", tape: nil))
        XCTAssertTrue(fake.lines(fake.ranLTFS).isEmpty); XCTAssertTrue(fake.lines(fake.ranUmount).isEmpty)
        XCTAssertTrue(fake.isMounted)
    }
}

final class EjectReviewTests: ReviewCase {
    /// E1. A session and an eject on one driver object: the eject's claim is exclusive (taken only if
    /// this driver holds none, in one step) and a session's claim cannot nest into it, so no tape is
    /// ejected under a session's claim. Two driver objects (two processes): the lock file.
    func race(sameDriver: Bool, rounds wanted: Int) throws -> (rounds: Int, ejects: Int, violations: Int) {
        let lib = FolderTapeDriver(library: library, driveCount: 1)
        lib.load(nil, in: "0")
        try? lib.format(drive: "0", name: "ARCLTO8_201", serial: "000201")
        let ejector = sameDriver ? lib : FolderTapeDriver(library: library, driveCount: 1)
        let stop = ReviewBox(false), violations = ReviewBox(0), ejects = ReviewBox(0)
        let t = Thread {
            while !stop.value {
                if (try? ejector.eject(drive: "0", tape: nil)) != nil { ejects.mutate { $0 += 1 } }
            }
        }
        t.start()
        var rounds = 0
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline && rounds < wanted {
            lib.load("ARCLTO8_201", in: "0")
            guard (try? lib.claim(drive: "0")) != nil else { continue }
            rounds += 1
            // The session holds the drive: from here to release, nothing may eject its tape.
            lib.load("ARCLTO8_201", in: "0")
            usleep(500)
            if lib.slot("0") == .empty { violations.mutate { $0 += 1 } }
            lib.release(drive: "0")
        }
        stop.value = true
        Thread.sleep(forTimeInterval: 0.3)
        return (rounds, ejects.value, violations.value)
    }

    func testE1_NoEjectUnderASessionsClaim() throws {
        let same = try race(sameDriver: true, rounds: 300)
        XCTAssertGreaterThan(same.rounds, 50)
        XCTAssertGreaterThan(same.ejects, 0, "the race ran: ejects happened between sessions")
        XCTAssertEqual(same.violations, 0, "one driver object: no eject while a session holds the drive")
        let two = try race(sameDriver: false, rounds: 300)
        XCTAssertEqual(two.violations, 0, "two processes are kept apart by the lock file")
    }

    /// The exclusive claim itself: refused while this driver holds the drive; while it is held, a claim
    /// from another thread is refused and one from its own thread nests.
    func testAnExclusiveClaim() throws {
        let lib = FolderTapeDriver(library: library, driveCount: 1)
        try lib.claim(drive: "0")
        XCTAssertThrowsError(try lib.claimExclusively(drive: "0"))
        lib.release(drive: "0")
        try lib.claimExclusively(drive: "0")
        XCTAssertNoThrow(try lib.claim(drive: "0"), "its own thread nests (the eject's own look and mount)")
        lib.release(drive: "0")
        let fromOther = ReviewBox<Bool?>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread { fromOther.value = (try? lib.claim(drive: "0")) != nil; done.signal() }.start()
        done.wait()
        XCTAssertEqual(fromOther.value, false, "a session on another thread cannot slip in")
        lib.release(drive: "0")
        XCTAssertNoThrow(try lib.claim(drive: "0"))
        lib.release(drive: "0")
    }

    /// A simulated eject is looked at after: the drive answers empty.
    func testASuccessfulEjectIsConfirmedByALook() throws {
        let lib = try twoTapes()
        XCTAssertEqual(try TapeEject.ejectAndLook(driver: lib, drive: "0", tape: "ARCLTO8_201"), .inMouth)
        XCTAssertEqual(lib.slot("0"), .ejected("ARCLTO8_201"), "in the drive's mouth, not loaded again by the look")
        XCTAssertEqual(lib.loads["0"] ?? 0, 0)
        XCTAssertEqual(TapeEject.look(driver: lib, drive: "1"), .stillIn("ARCLTO8_202"))
    }

    /// A verified restore that ejects mounts the tape once, read-only, to restore; the eject follows
    /// (the simulated drive ejects without a mount; LTFS mounts once more with its eject option).
    func testARestoreThatEjectsMountsOnce() throws {
        let lib = try twoTapes()
        let cat = try catalogue()
        let s = session(lib, cat)
        _ = try s.write(units: [try unit("FilmOne", files: 2)], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        let before = lib.mountLog.count
        let dest = root.appendingPathComponent("restored")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let r = try TapeRestore.restore(paths: ["FilmOne"], tape: "ARCLTO8_201", drive: "0", driver: lib, catalog: cat, destination: dest,
                                        eject: true, identified: true)
        XCTAssertTrue(r.isVerified)
        XCTAssertEqual(lib.mountLog.dropFirst(before).map(\.readOnly), [true], "one mount, read-only")
        XCTAssertEqual(r.ejected, .inMouth)
        XCTAssertEqual(TapeEject.look(driver: lib, drive: "0"), .inMouth)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("FilmOne/MASTER/reel0.mov").path))
    }
}
