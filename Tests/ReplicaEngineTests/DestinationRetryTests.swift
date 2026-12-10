import XCTest
@testable import ReplicaEngine
import ReplicaMHL
import ReplicaHash

/// A share whose server drops the session in the middle of a copy (met 2026-12-09: 56 times in 26
/// hours; seven files of three drives failed with "write failed … errno 5 / errno 35" and none of
/// the three copies was sealed). A failed step is tried again; a copy that still failed can be run
/// again and then copies and reads back only what is left.
extension CopyEngineTests {
    private func dropped(_ code: Int32 = EIO) -> IOError { IOError(String(cString: strerror(code)) + " (errno \(code))", code: code) }

    private func retryingEngine(_ j: Journal? = nil) throws -> CopyEngine {
        let e = CopyEngine(journal: try j ?? journal())
        e.hooks.destinationRetryPause = 0
        return e
    }

    func testAWriteThatFailsOnceIsTriedAgain() throws {
        let engine = try retryingEngine()
        let attempts = Locked([Int]())
        engine.hooks.destinationAttempt = { step, path, d, offset, attempt in
            guard step == .write, d == 0, path.hasSuffix("A012C003.MXF"), offset > 0 else { return }
            attempts.with { $0.append(attempt) }
            if attempt == 1 && offset == 512 << 10 { throw self.dropped(EAGAIN) }
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options()))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertTrue(attempts.get.contains(2), "the write was tried again")
        XCTAssertTrue(r.warnings.contains { $0.contains("Destination 1") && $0.contains("A012C003.MXF at byte 524288 worked at attempt 2") && $0.contains("errno 35") },
                      "\(r.warnings)")
        for d in [dest("RAID"), dest("NAS")] {
            try assertIdentical(card, d)
            XCTAssertEqual(partials(under: d), [])
            XCTAssertTrue(try MHLVerifier.verify(root: d).isClean)
        }
    }

    func testEveryStepIsTriedAgain() throws {
        for step in [DestinationStep.create, .flush, .finish, .readBack] {
            let j = try Journal(url: root.appendingPathComponent("j-\(step.rawValue).sqlite"))
            let engine = try retryingEngine(j)
            let failed = Locked(0)
            engine.hooks.destinationAttempt = { s, path, d, _, attempt in
                guard s == step, d == 0, path.hasSuffix("A012C002.MXF"), attempt == 1 else { return }
                failed.with { $0 += 1 }
                throw self.dropped()
            }
            let to = root.appendingPathComponent("step-\(step.rawValue)").appendingPathComponent("A012_SXS")
            let r = try engine.run(CopyJobSpec(source: card, destinations: [to], options: options()))
            XCTAssertTrue(r.isSealed, "\(step): \(r.destinations.map(\.failures))")
            XCTAssertGreaterThan(failed.get, 0, "\(step) was made to fail")
            XCTAssertTrue(r.warnings.contains { $0.contains("worked at attempt 2") }, "\(step): \(r.warnings)")
            try assertIdentical(card, to)
            XCTAssertEqual(partials(under: to), [], "\(step)")
            XCTAssertTrue(try MHLVerifier.verify(root: to).isClean, "\(step)")
        }
    }

    /// Heal and tape copies finish each file in line, not behind: the same retry.
    func testAFileFinishedInLineIsTriedAgain() throws {
        var o = options()
        o.flushEachFile = false
        let engine = try retryingEngine()
        let failed = Locked(0)
        engine.hooks.destinationAttempt = { s, path, d, _, attempt in
            guard s == .finish, path.hasSuffix("A012C001.MXF"), attempt == 1 else { return }
            failed.with { $0 += 1 }
            throw self.dropped()
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(failed.get, 1)
        try assertIdentical(card, dest("RAID"))
    }

    func testWhatWaitingCannotMendFailsAtOnce() throws {
        let engine = try retryingEngine()
        let attempts = Locked(0)
        engine.hooks.destinationAttempt = { step, path, d, _, _ in
            guard step == .write, d == 0, path.hasSuffix("A012C002.MXF") else { return }
            attempts.with { $0 += 1 }
            throw self.dropped(ENOSPC)
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options()))
        XCTAssertEqual(attempts.get, 1, "no space left: not tried again")
        XCTAssertEqual(r.destinations[0].state, .failed)
        XCTAssertEqual(r.destinations[0].failures.map(\.path), ["XDROOT/Clip/A012C002.MXF"])
        XCTAssertEqual(r.destinations[1].state, .sealed)
    }

    func testADestinationThatGaveUpIsTriedOnceAStepFromThenOn() throws {
        var o = options()
        o.writeAttempts = 4
        let engine = try retryingEngine()
        let perFile = Locked([String: Int]())
        engine.hooks.destinationAttempt = { step, path, d, _, _ in
            guard step == .create, d == 0 else { return }
            perFile.with { $0[path, default: 0] += 1 }
            throw self.dropped(ETIMEDOUT)
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o))
        let counts = perFile.get.values.sorted()
        XCTAssertEqual(counts.last, 4, "the first file waited for the server: \(perFile.get)")
        XCTAssertEqual(counts.dropLast().max(), 1, "the files after it did not: \(perFile.get)")
        XCTAssertEqual(r.destinations[0].state, .failed)
        XCTAssertTrue(r.destinations[0].failures.contains { $0.detail.contains("4 attempts") }, "\(r.destinations[0].failures)")
        XCTAssertEqual(r.destinations[1].state, .sealed, "the other destination is not held back")
    }

    func testTriedAgainAFailedCopyCopiesAndReadsBackOnlyWhatFailed() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        let bad = "XDROOT/Clip/A012C003.MXF"

        let first = try retryingEngine(j)
        first.hooks.destinationAttempt = { step, path, _, offset, _ in
            if step == .write, path == bad, offset >= 1 << 20 { throw self.dropped() }
        }
        let r1 = try first.run(spec)
        XCTAssertEqual(r1.destinations[0].state, .failed)
        XCTAssertEqual(r1.destinations[0].failures.map(\.path), [bad])
        XCTAssertTrue(r1.destinations[0].failures[0].detail.contains("write failed at byte 1048576"), r1.destinations[0].failures[0].detail)
        XCTAssertTrue(r1.destinations[0].failures[0].detail.contains("6 attempts"), r1.destinations[0].failures[0].detail)
        XCTAssertNil(r1.destinations[0].mhlURL, "one failure: no seal")
        XCTAssertEqual(try j.job(spec.id)?.state, .failed)
        XCTAssertEqual(try j.unfinishedJob(source: card, destinations: [dest("NAS")])?.spec.id, spec.id)
        XCTAssertEqual(partials(under: dest("NAS")), [bad + ".replica-partial"], "what was written of it is kept, to go on from")
        XCTAssertEqual(try j.verifiedFiles(job: spec.id)[0]?.count, r1.fileCount - 1)

        // The same job again (what Try again does): only the failed file is read from the source and written;
        // only it is read back; the seal lists every file.
        let second = try retryingEngine(j)
        let sourceReads = Locked(Set<String>()), readBack = Locked([String]()), written = Locked(Set<String>())
        second.hooks.sourceReadAttempt = { path, _, _ in sourceReads.with { _ = $0.insert(path) } }
        second.hooks.destinationAttempt = { step, path, _, _, _ in
            if step == .readBack { readBack.with { $0.append(path) } }
            if step == .write { written.with { _ = $0.insert(path) } }
        }
        let r2 = try second.run(spec)
        XCTAssertTrue(r2.isSealed, "\(r2.destinations.map(\.failures))")
        XCTAssertEqual(sourceReads.get, [bad])
        XCTAssertEqual(written.get, [bad])
        XCTAssertEqual(readBack.get, [bad])
        XCTAssertEqual(r2.destinations[0].verifiedEarlier, r1.fileCount - 1)
        XCTAssertEqual(r2.destinations[0].filesVerified, r1.fileCount)
        try assertIdentical(card, dest("NAS"))
        XCTAssertEqual(partials(under: dest("NAS")), [])
        let verified = try MHLVerifier.verify(root: dest("NAS"))
        XCTAssertTrue(verified.isClean)
        XCTAssertEqual(try MHLHistory.load(root: dest("NAS")).latestEntries().count, r1.fileCount, "the seal lists every file")
        XCTAssertEqual(try j.job(spec.id)?.state, .finished)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS")]))
        XCTAssertEqual(try j.verifiedFiles(job: spec.id)[0]?.count ?? 0, 0, "sealed: the MHL carries the proof")
    }

    /// A copy read back by an earlier run and changed since is read again, and repaired.
    func testACopyChangedSinceItWasReadBackIsReadAgain() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        let bad = "XDROOT/Clip/A012C003.MXF", touched = "XDROOT/Clip/A012C002.MXF"
        let first = try retryingEngine(j)
        first.hooks.destinationAttempt = { step, path, _, _, _ in if step == .write, path == bad { throw self.dropped() } }
        XCTAssertEqual(try first.run(spec).destinations[0].state, .failed)

        // Another program rewrites a verified copy: same size, other bytes, a new date.
        let url = dest("NAS").appendingPathComponent(touched)
        let size = try Data(contentsOf: url).count
        try randomData(size, seed: 999).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: url.path)

        let second = try retryingEngine(j)
        let readBack = Locked(Set<String>())
        second.hooks.destinationAttempt = { step, path, _, _, _ in if step == .readBack { readBack.with { _ = $0.insert(path) } } }
        let r2 = try second.run(spec)
        XCTAssertTrue(readBack.get.contains(touched), "its date changed: read again")
        XCTAssertTrue(r2.isSealed, "\(r2.destinations.map(\.failures))")
        XCTAssertEqual(r2.destinations[0].healed, [touched])
        try assertIdentical(card, dest("NAS"))
    }

    /// A job stopped while it read back goes on from the files already read back.
    func testAResumedReadBackGoesOnFromWhereItStopped() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        let first = try retryingEngine(j)
        let seen = Locked(0)
        first.hooks.destinationAttempt = { step, _, _, _, _ in
            guard step == .readBack else { return }
            if seen.with({ $0 += 1; return $0 }) == 3 { first.cancel() }
        }
        XCTAssertThrowsError(try first.run(spec))
        XCTAssertEqual(try j.job(spec.id)?.state, .interrupted)
        let before = try j.verifiedFiles(job: spec.id)[0]?.count ?? 0
        XCTAssertGreaterThan(before, 0)

        let second = try retryingEngine(j)
        let readBack = Locked(0)
        second.hooks.destinationAttempt = { step, _, _, _, _ in if step == .readBack { readBack.with { $0 += 1 } } }
        let r = try second.run(spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.destinations[0].verifiedEarlier, before)
        XCTAssertEqual(readBack.get, r.fileCount - before)
        XCTAssertTrue(try MHLVerifier.verify(root: dest("NAS")).isClean)
    }

    func testSlowFinishingIsReportedOncePerDestination() throws {
        let dir = root.appendingPathComponent("slow")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = FileFinisher(destinations: 2, batch: 4, delay: 0.01, slowSeconds: 0.02, slowFiles: 3)
        for i in 0..<8 {
            for d in 0..<2 {
                let u = dir.appendingPathComponent("\(d)-\(i).bin")
                try Data("x".utf8).write(to: u)
                f.submit(d, path: "\(i).bin", fd: open(u.path, O_WRONLY)) { if d == 1 { Thread.sleep(forTimeInterval: 0.04) } }
            }
        }
        f.wait()
        XCTAssertEqual(f.takeFailures().count, 0)
        let slow = f.takeSlow()
        XCTAssertEqual(slow.map(\.destination), [1], "only the slow destination, once")
        XCTAssertGreaterThanOrEqual(slow.first?.seconds ?? 0, 0.02)
        XCTAssertEqual(f.takeSlow().count, 0)
    }

    /// The same job run again after a source file was changed (same name, same size, another date):
    /// the journal's checksums are of the file that was there, so the file is read and copied again.
    func testAFileChangedSinceTheRunBeforeIsCopiedAgain() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        let bad = "XDROOT/Clip/A012C003.MXF", changed = "XDROOT/Clip/A012C002.MXF"
        let first = try retryingEngine(j)
        first.hooks.destinationAttempt = { step, path, _, _, _ in if step == .write, path == bad { throw self.dropped(ENOSPC) } }
        XCTAssertEqual(try first.run(spec).destinations[0].state, .failed)

        let url = card.appendingPathComponent(changed)
        let size = try XCTUnwrap(FileIO.fileSize(url))
        try randomData(Int(size), seed: 99).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)

        let second = try retryingEngine(j)
        let sourceReads = Locked(Set<String>())
        second.hooks.sourceReadAttempt = { path, _, _ in sourceReads.with { _ = $0.insert(path) } }
        let r = try second.run(spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(sourceReads.get, [bad, changed], "the file that failed and the one that changed, no other")
        XCTAssertEqual(r.destinations[0].healed, [], "copied again, not found damaged")
        try assertIdentical(card, dest("NAS"))
        XCTAssertEqual(try Data(contentsOf: dest("NAS").appendingPathComponent(changed)), try Data(contentsOf: url))
        XCTAssertTrue(try MHLVerifier.verify(root: dest("NAS")).isClean)
    }

    /// Start goes on from a copy left unfinished only when it is the last one between that source and
    /// those folders, and the source still holds what it copied.
    func testWhichUnfinishedCopyAStartGoesOnFrom() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        let bad = "XDROOT/Clip/A012C003.MXF"
        let first = try retryingEngine(j)
        first.hooks.destinationAttempt = { step, path, _, _, _ in if step == .write, path == bad { throw self.dropped(ENOSPC) } }
        XCTAssertEqual(try first.run(spec).destinations[0].state, .failed)
        XCTAssertEqual(try j.unfinishedJob(source: card, destinations: [dest("NAS")])?.spec.id, spec.id)
        XCTAssertTrue(try j.sourceIsAsRecorded(job: spec.id, source: card))

        // Other folders, or the same and one more: another copy.
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("RAID")]))
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS"), dest("RAID")]))

        // Another card under the same name (a file of another size, a file with another date, a file gone).
        let clip = card.appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        let original = try Data(contentsOf: clip)
        let date = try XCTUnwrap(fm.attributesOfItem(atPath: clip.path)[.modificationDate] as? Date)
        try (original + Data([0])).write(to: clip)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS")]), "another size")
        try original.write(to: clip)
        try fm.setAttributes([.modificationDate: date.addingTimeInterval(-60)], ofItemAtPath: clip.path)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS")]), "another date")
        try fm.removeItem(at: clip)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS")]), "gone")
        try original.write(to: clip)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
        XCTAssertEqual(try j.unfinishedJob(source: card, destinations: [dest("NAS")])?.spec.id, spec.id, "as it was: the same copy")

        // A job that copied nothing gives nothing to go on from.
        let empty = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options())
        try j.saveJob(empty, state: .interrupted)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("RAID")]))

        // The copy done again since, to its end: the failed one before it is not gone back on.
        let again = CopyJobSpec(source: card, destinations: [dest("NAS")], options: options())
        XCTAssertNotEqual(again.id, spec.id)
        XCTAssertTrue(try retryingEngine(j).run(again).isSealed)
        XCTAssertEqual(try j.job(spec.id)?.state, .failed)
        XCTAssertNil(try j.unfinishedJob(source: card, destinations: [dest("NAS")]))
    }

    /// Stop ends the pause before another attempt at once, not when it is over.
    func testStoppingEndsTheWaitForAnotherAttempt() {
        let stopped = Locked(false)
        let retry = DestinationRetry(attempts: 6, pause: 30, cancelled: { stopped.get })
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { stopped.with { $0 = true } }
        let start = Date()
        var tries = 0
        XCTAssertThrowsError(try retry.run(0, "writing") { _ in tries += 1; throw self.dropped(EAGAIN) }) { error in
            XCTAssertEqual(DestinationRetry.code(of: error), EAGAIN)
        }
        XCTAssertEqual(tries, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// A file's dates: the system's error is known, so that only a share that was away fails the file.
    func testWhyDatesCouldNotBeSet() throws {
        let file = root.appendingPathComponent("dated.bin")
        try Data([1]).write(to: file)
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(FileIO.setTimesFailure(file, modified: then, created: then))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, then)
        XCTAssertNil(FileIO.setTimesFailure(file, modified: nil, created: nil))
        let gone = FileIO.setTimesFailure(root.appendingPathComponent("not-there.bin"), modified: then, created: nil)
        XCTAssertEqual(gone, ENOENT, "the error number comes through")
        XCTAssertFalse(DestinationRetry.passing.contains(ENOENT))
        XCTAssertFalse(DestinationRetry.passing.contains(ENOTSUP), "a volume that keeps no dates is no failure")
        XCTAssertFalse(DestinationRetry.passing.contains(EPERM))
        XCTAssertTrue(DestinationRetry.passing.isSuperset(of: [EAGAIN, EIO]), "what a dropped session gives")
        XCTAssertTrue(DestinationRetry.passing.isDisjoint(with: DestinationRetry.hopeless))
    }
}
