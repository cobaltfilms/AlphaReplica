import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit
import ReplicaEngine

// The review of the two-drive tape code (2026-12-07): what TapeModel does with a browsed drive and
// with a composition, as the library logic it calls (M1, the composition report).

/// What the app does with drives and compositions, as library logic it calls.
final class TapeModelLogicTests: ReviewCase {
    /// M1. The app takes a drive for "mount" when the operator browses a tape. A job is refused it,
    /// unless the browse mount is handed over (the job unmounts it under its own claim).
    func testM1_ABrowsedDriveIsHandedOverToAJob() throws {
        let s = TapeDriveScheduler(drives: ["0", "1"])
        try s.take("0", for: "mount")
        XCTAssertThrowsError(try s.take("0", for: "job-1"))
        XCTAssertNoThrow(try s.take("0", for: "job-1", handingOver: ["mount"]))
        XCTAssertEqual(s.drive("0")?.usedBy, "job-1")
        XCTAssertThrowsError(try s.take("0", for: "job-2", handingOver: ["mount"]), "another job's drive is never handed over")
    }

    /// The browse mount is unmounted under the job's claim: no other AlphaReplica process takes the
    /// drive between that unmount and the session's own mount; the session then writes the tape.
    func testTakingOverABrowseMountKeepsTheDrive() throws {
        let lib = try twoTapes()
        let cat = try catalogue()
        _ = try lib.mount(drive: "0", readOnly: true)
        try lib.takeOverBrowseMount(drive: "0")
        let other = FolderTapeDriver(library: library, driveCount: 2)
        XCTAssertThrowsError(try other.claim(drive: "0"), "the drive stays this process's between the unmount and the session")
        let r = try session(lib, cat).write(units: [try unit("FilmOne", files: 1)], to: "ARCLTO8_201", drive: "0", generation: 8, formatIfBlank: false, options: options)
        XCTAssertEqual(r.sealedUnits, ["FilmOne"])
        lib.release(drive: "0")
        XCTAssertNoThrow(try other.claim(drive: "0"))
        other.release(drive: "0")
    }

    typealias Outcome = CockpitBridge.Archived.JobOutcome

    /// A composition written in Spread is two jobs: reported once, when neither runs, with each tape's
    /// items; an item sealed nowhere is `failed`.
    func testASpreadCompositionIsReportedOnceWithBothTapes() {
        let items = ["PEX", "Second", "Court"]
        let a = Outcome(tapes: ["ARCLTO8_117"], sealed: [["PEX"]], items: ["PEX"], duplicate: false)
        let b = Outcome(tapes: ["ARCLTO8_118"], sealed: [["Second"]], items: ["Second", "Court"], duplicate: false)
        XCTAssertNil(CockpitBridge.Archived.report(items: items, finished: [a], active: 1, pending: []), "the other job still runs")
        let r = CockpitBridge.Archived.report(items: items, finished: [a, b], active: 0, pending: [])
        XCTAssertEqual(r, .init(tapes: [.init(tape: "ARCLTO8_117", items: ["PEX"]), .init(tape: "ARCLTO8_118", items: ["Second"])], failed: ["Court"]))
        // Encoded as version 1 has it: several tapes in one report.
        let json = String(decoding: try! JSONEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"tapes\"") && json.contains("ARCLTO8_118") && json.contains("\"failed\""), json)
    }

    /// Duplicate: an item sealed on one tape only is listed under that tape and is `failed`.
    func testADuplicateItemSealedOnOneTapeIsFailed() {
        let j = Outcome(tapes: ["A", "B"], sealed: [["PEX", "Court"], ["PEX"]], items: ["PEX", "Court"], duplicate: true)
        let r = CockpitBridge.Archived.report(items: ["PEX", "Court"], finished: [j], active: 0, pending: [])
        XCTAssertEqual(r?.tapes, [.init(tape: "A", items: ["PEX", "Court"]), .init(tape: "B", items: ["PEX"])])
        XCTAssertEqual(r?.failed, ["Court"])
    }

    /// One drive, two tapes one after the other: an item no job has tried yet and still listed waits;
    /// a tape two jobs wrote is listed once.
    func testItemsNotTriedYetHoldTheReport() {
        let first = Outcome(tapes: ["A"], sealed: [["PEX"]], items: ["PEX"], duplicate: false)
        XCTAssertNil(CockpitBridge.Archived.report(items: ["PEX", "Court"], finished: [first], active: 0, pending: ["Court"]))
        let retry = Outcome(tapes: ["A"], sealed: [["Court"]], items: ["Court"], duplicate: false)
        let r = CockpitBridge.Archived.report(items: ["PEX", "Court"], finished: [first, retry], active: 0, pending: [])
        XCTAssertEqual(r, .init(tapes: [.init(tape: "A", items: ["PEX", "Court"])], failed: []))
        XCTAssertNil(CockpitBridge.Archived.report(items: ["PEX"], finished: [], active: 0, pending: []), "nothing ran: nothing to say")
    }
}
