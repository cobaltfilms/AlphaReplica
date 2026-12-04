import XCTest
import ReplicaEngine
@testable import ReplicaTape

final class TapeSessionProgressTests: XCTestCase {
    private func p(_ phase: CopyPhase, total: UInt64, read: UInt64 = 0, lane: UInt64 = 0) -> CopyProgress {
        CopyProgress(phase: phase, totalBytes: total, totalFiles: 1, sourceBytesRead: read, destinationBytes: [lane], filesDone: 0)
    }

    func testWriteThenReadBackAcrossItems() {
        let t0 = Date(timeIntervalSince1970: 0)
        var s = TapeSessionProgress(tape: "LTO8_TEST1", items: [.init(name: "A", bytes: 100), .init(name: "B", bytes: 300)], startedAt: t0)
        XCTAssertEqual(s.fraction, 0)
        s.update(item: "A", p(.copying, total: 100, read: 50, lane: 50), at: t0)
        XCTAssertEqual(s.bytesWritten, 50); XCTAssertEqual(s.bytesVerified, 0); XCTAssertEqual(s.position, 1)
        s.update(item: "A", p(.verifying, total: 100, lane: 100), at: t0.addingTimeInterval(1))
        XCTAssertEqual(s.bytesWritten, 100); XCTAssertEqual(s.bytesVerified, 100)
        s.update(item: "B", p(.copying, total: 300, read: 150, lane: 150), at: t0.addingTimeInterval(4))
        XCTAssertEqual(s.position, 2)
        XCTAssertEqual(s.bytesWritten, 250); XCTAssertEqual(s.bytesVerified, 100)
        XCTAssertEqual(s.fraction, 350.0 / 800.0, accuracy: 1e-9)
        // From 50 to 350 bytes of work in 4 seconds; 450 left.
        XCTAssertEqual(s.rate ?? 0, 75, accuracy: 1e-9)
        XCTAssertEqual(s.secondsLeft ?? 0, 6, accuracy: 1e-9)
        s.update(item: "B", p(.verifying, total: 300, lane: 10), at: t0.addingTimeInterval(8))
        s.update(item: "B", p(.sealing, total: 300, lane: 300), at: t0.addingTimeInterval(9))
        XCTAssertEqual(s.fraction, 1)
    }

    /// The batch as a tape session runs it: every item written (size-only pass, which ends in "done"
    /// without read-back), then the second pass reads each back. Written first, verified after.
    func testWholeBatchWrittenThenReadBack() {
        var s = TapeSessionProgress(tape: "T", items: [.init(name: "A", bytes: 100), .init(name: "B", bytes: 300)])
        s.update(item: "A", p(.copying, total: 100, read: 100, lane: 100))
        s.update(item: "A", p(.done, total: 100))
        XCTAssertEqual(s.bytesWritten, 100); XCTAssertEqual(s.bytesVerified, 0, "written, not yet read back")
        s.update(item: "B", p(.copying, total: 300, read: 300, lane: 300))
        s.update(item: "B", p(.done, total: 300))
        XCTAssertEqual(s.bytesWritten, 400); XCTAssertEqual(s.bytesVerified, 0)
        XCTAssertTrue(s.finished.isEmpty)
        // Second pass: nothing is copied again (the copy phase reports 0 bytes), the bar never moves back.
        s.update(item: "A", p(.copying, total: 100))
        XCTAssertEqual(s.bytesWritten, 400)
        s.update(item: "A", p(.verifying, total: 100, lane: 40))
        XCTAssertTrue(s.isReadingBack); XCTAssertEqual(s.position, 1)
        XCTAssertEqual(s.bytesVerified, 40)
        s.update(item: "A", p(.done, total: 100))
        XCTAssertEqual(s.finished, ["A"])
        s.update(item: "B", p(.verifying, total: 300, lane: 300))
        s.update(item: "B", p(.done, total: 300))
        XCTAssertEqual(s.fraction, 1)
    }

    /// An incremental session skips what is already on tape: those bytes count as done.
    func testSkippedBytesCountAsDone() {
        var s = TapeSessionProgress(tape: "T", items: [.init(name: "A", bytes: 1000)])
        s.update(item: "A", p(.copying, total: 200, read: 100, lane: 100))
        XCTAssertEqual(s.bytesWritten, 900)
        XCTAssertEqual(s.bytesVerified, 800)
    }

    func testNoRateBeforeTwoSeconds() {
        let t0 = Date()
        var s = TapeSessionProgress(tape: "T", items: [.init(name: "A", bytes: 100)])
        s.update(item: "A", p(.copying, total: 100, read: 10, lane: 10), at: t0)
        s.update(item: "A", p(.copying, total: 100, read: 20, lane: 20), at: t0.addingTimeInterval(1))
        XCTAssertNil(s.rate); XCTAssertNil(s.secondsLeft)
    }
}
