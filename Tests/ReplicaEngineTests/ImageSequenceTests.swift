import XCTest
@testable import ReplicaEngine
import ReplicaMHL
import ReplicaHash

/// An image sequence (Paul, 2026-12-08): frames smaller than a buffer, read ahead while one is written,
/// each finished (flushed, renamed, dated) behind on its own thread per destination.
extension CopyEngineTests {
    func makeSequence(frames: Int = 60, size: Int = 100_000) throws -> [String] {
        let dir = card.appendingPathComponent("SEQ/SHOT_010")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return try (0..<frames).map { i in
            let rel = "SEQ/SHOT_010/SHOT_010.\(86400 + i).dpx"
            try randomData(size, seed: UInt64(100 + i)).write(to: card.appendingPathComponent(rel))
            return rel
        }
    }

    func partials(under url: URL) -> [String] {
        (fm.enumerator(atPath: url.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".replica-partial") }
    }

    func testSequenceIsReadAheadAndFinishedBehind() throws {
        let frames = try makeSequence()
        var o = options()
        o.readAhead(from: card)
        XCTAssertEqual(o.prefetchFiles, 1, "a local source: one file after the other, ahead of the copy")
        XCTAssertTrue(o.flushEachFile)
        let engine = CopyEngine(journal: try journal())
        let aheadReads = Locked(0)
        engine.hooks.sourceReadAttempt = { _, _, _ in
            if Thread.current.name?.hasPrefix("replica.prefetch") == true { aheadReads.with { $0 += 1 } }
        }
        let order = Locked([Int: [String]]())
        let behind = Locked(0)
        engine.hooks.afterFileWritten = { path, d, _ in
            order.with { $0[d, default: []].append(path) }
            if Thread.current.name?.hasPrefix("replica.finish.") == true { behind.with { $0 += 1 } }
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertGreaterThan(aheadReads.get, 0, "frames were read ahead")
        XCTAssertGreaterThanOrEqual(order.get.values.map(\.count).reduce(0, +), 2 * frames.count)
        XCTAssertEqual(behind.get, order.get.values.map(\.count).reduce(0, +), "every file finished behind, on its destination's thread")
        for d in [dest("RAID"), dest("NAS")] {
            try assertIdentical(card, d)
            XCTAssertEqual(partials(under: d), [])
            for f in frames {
                let a = try card.appendingPathComponent(f).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
                let b = try d.appendingPathComponent(f).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
                XCTAssertEqual(a.timeIntervalSince1970, b.timeIntervalSince1970, accuracy: 0.01, f)
            }
            XCTAssertTrue(try MHLVerifier.verify(root: d).isClean)
        }
        // Finished in the order written, on each destination.
        let seq = { (d: Int) in (order.get[d] ?? []).filter { $0.hasPrefix("SEQ/") } }
        XCTAssertEqual(seq(0), frames)
        XCTAssertEqual(seq(1), frames)
    }

    func testIncrementalRunReadsNothingAhead() throws {
        _ = try makeSequence(frames: 20)
        var o = options()
        o.incremental = true
        o.readAhead(from: card)
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)).isSealed)
        let engine = CopyEngine(journal: nil)
        let reads = Locked(0)
        engine.hooks.sourceReadAttempt = { _, _, _ in reads.with { $0 += 1 } }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(reads.get, 0, "what is sealed already is not read again, not even ahead")
    }

    func testFileThatCannotBeFinishedFailsOnlyThere() throws {
        let frames = try makeSequence(frames: 12)
        let blocked = frames[5]
        var o = options()
        o.readAhead(from: card)
        let engine = CopyEngine(journal: try journal())
        // A folder appears where the frame's final name goes on the second destination: it cannot be renamed there.
        engine.hooks.beforeChunk = { path, _ in
            guard path == blocked else { return }
            try? FileManager.default.createDirectory(at: self.dest("NAS").appendingPathComponent(blocked + "/x"), withIntermediateDirectories: true)
        }
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o)
        let r = try engine.run(spec)
        XCTAssertFalse(try journal().writtenFiles(job: spec.id)[1]?.contains(blocked) ?? false,
                       "the journal records a file as written only once it is finished")
        XCTAssertTrue(try journal().writtenFiles(job: spec.id)[1]?.contains(frames[4]) ?? false)
        XCTAssertTrue(r.destinations[0].state == .sealed, "\(r.destinations[0].failures)")
        try assertIdentical(card, dest("RAID"))
        XCTAssertFalse(r.destinations[1].state == .sealed)
        let mine = r.destinations[1].failures.filter { $0.path == blocked }
        XCTAssertEqual(mine.count, 1, "\(r.destinations[1].failures)")
        XCTAssertEqual(mine.first?.kind, .io)
        XCTAssertTrue(mine.first?.detail.contains("could not finish the file") == true, "\(mine)")
        // The other frames are there and finished.
        for f in frames where f != blocked {
            XCTAssertEqual(try Data(contentsOf: dest("NAS").appendingPathComponent(f)), try Data(contentsOf: card.appendingPathComponent(f)))
        }
    }

    func testCancelledSequenceFinishesWhatWasWrittenAndResumes() throws {
        let frames = try makeSequence(frames: 30)
        var o = options()
        o.readAhead(from: card)
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)
        let engine = CopyEngine(journal: j)
        engine.hooks.beforeChunk = { path, _ in if path == frames[20] { engine.cancel() } }
        XCTAssertThrowsError(try engine.run(spec))
        for f in frames.prefix(20) { XCTAssertTrue(fm.fileExists(atPath: dest("RAID").appendingPathComponent(f).path), f) }
        let again = try CopyEngine(journal: j).run(spec)
        XCTAssertTrue(again.isSealed, "\(again.destinations.map(\.failures))")
        try assertIdentical(card, dest("RAID"))
        XCTAssertEqual(partials(under: dest("RAID")), [])
    }

    /// Size only: nothing reads the copies back, so a partial left by an interrupted run is written again
    /// whole, never trusted (it may be complete but not on the medium).
    func testSizeOnlyNeverResumesFromAPartial() throws {
        let frames = try makeSequence(frames: 3, size: 600_000)
        var o = options()
        o.verification = .sizeOnly
        let target = dest("RAID").appendingPathComponent(frames[1] + ".replica-partial")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: 600_000).write(to: target)       // the right size, the wrong bytes
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertEqual(r.destinations[0].failures.map(\.path), [])
        XCTAssertEqual(try Data(contentsOf: dest("RAID").appendingPathComponent(frames[1])),
                       try Data(contentsOf: card.appendingPathComponent(frames[1])))
    }

    func testFinisherKeepsOrderFailsOneAndHoldsTheCopyBack() throws {
        let dir = root.appendingPathComponent("finisher")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = FileFinisher(destinations: 2, batch: 4, delay: 0.05)
        let done = Locked([Int: [Int]]())
        for i in 0..<40 {
            for d in 0..<2 {
                let fd = try FileIO.openWrite(dir.appendingPathComponent("\(d)-\(i)").path, truncateTo: 0)
                f.submit(d, path: "\(i)", fd: fd) {
                    if d == 1 && i == 17 { throw IOError("no room") }
                    done.with { $0[d, default: []].append(i) }
                }
            }
            if i == 20 { f.wait() }                                    // a second round after a wait
        }
        f.wait()
        XCTAssertEqual(done.get[0], Array(0..<40))
        XCTAssertEqual(done.get[1], Array(0..<40).filter { $0 != 17 })
        let failed = f.takeFailures()
        XCTAssertEqual(failed.map(\.path), ["17"])
        XCTAssertTrue(failed[0].detail.contains("no room"))
        XCTAssertTrue(f.takeFailures().isEmpty)
    }
}
