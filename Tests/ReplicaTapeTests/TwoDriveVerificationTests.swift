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
