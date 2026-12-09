import XCTest
@testable import ReplicaEngine
import ReplicaMHL
import ReplicaHash

final class CopyEngineTests: XCTestCase {
    var root: URL!
    var card: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("replica-engine-\(UUID().uuidString)")
        card = root.appendingPathComponent("A012_SXS")
        try fm.createDirectory(at: card.appendingPathComponent("XDROOT/Clip"), withIntermediateDirectories: true)
        try fm.createDirectory(at: card.appendingPathComponent("XDROOT/Empty"), withIntermediateDirectories: true)
        // Sizes straddle the buffer boundary used below (256 KiB).
        for (i, size) in [300_001, 1_048_576, 2_000_000, 7].enumerated() {
            try randomData(size, seed: UInt64(i + 1)).write(to: card.appendingPathComponent("XDROOT/Clip/A012C00\(i + 1).MXF"))
        }
        try Data("<xml/>".utf8).write(to: card.appendingPathComponent("XDROOT/MEDIAPRO.XML"))
        try Data().write(to: card.appendingPathComponent(".DS_Store"))
        try Data("junk".utf8).write(to: card.appendingPathComponent("XDROOT/._A012C001.MXF"))
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func randomData(_ n: Int, seed: UInt64) -> Data {
        var x = seed &* 0x9E3779B97F4A7C15 | 1
        var d = Data(count: n)
        d.withUnsafeMutableBytes { p in
            for i in 0..<n { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[i] = UInt8(truncatingIfNeeded: x) }
        }
        return d
    }

    func dest(_ name: String) -> URL { root.appendingPathComponent(name).appendingPathComponent("A012_SXS") }

    func options(_ algos: [HashAlgorithm] = [.xxh128, .md5]) -> CopyOptions {
        var o = CopyOptions()
        o.algorithms = algos
        o.bufferSize = 256 << 10
        return o
    }

    func journal() throws -> Journal { try Journal(url: root.appendingPathComponent("journal.sqlite")) }

    func assertIdentical(_ a: URL, _ b: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise)
        let fa = try FileScan.relativeFiles(root: a, ignore: ignore)
        let fb = try FileScan.relativeFiles(root: b, ignore: ignore)
        XCTAssertEqual(fa, fb, file: file, line: line)
        for p in fa {
            XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent(p)), try Data(contentsOf: b.appendingPathComponent(p)), p, file: file, line: line)
        }
    }

    // MARK: -

    /// Several copies at once (Paul, 2026-12-09): four cards copied together into the same two
    /// destinations, one engine each and one journal, as OFFLOAD and COPY now run them. Each seals,
    /// each copy is the card's, and the journal knows each job's files.
    func testSeveralCopiesAtOnceShareTheJournal() throws {
        let j = try journal()
        var specs: [CopyJobSpec] = []
        for c in 0..<4 {
            let src = root.appendingPathComponent("CARD_\(c)")
            try fm.createDirectory(at: src.appendingPathComponent("CLIPS"), withIntermediateDirectories: true)
            for f in 0..<6 {
                try randomData(150_000 * (f + 1) + c, seed: UInt64(c * 100 + f + 1)).write(to: src.appendingPathComponent("CLIPS/C\(c)_\(f).MXF"))
            }
            specs.append(CopyJobSpec(source: src, destinations: [root.appendingPathComponent("RAID/CARD_\(c)"), root.appendingPathComponent("NAS/CARD_\(c)")],
                                     options: options()))
        }
        let results = Locked([Int: CopyResult]()), errors = Locked([String]())
        DispatchQueue.concurrentPerform(iterations: specs.count) { i in
            do { let r = try CopyEngine(journal: j).run(specs[i]); results.with { $0[i] = r } }
            catch { errors.with { $0.append("\(error)") } }
        }
        XCTAssertEqual(errors.get, [])
        for (i, spec) in specs.enumerated() {
            let r = try XCTUnwrap(results.get[i])
            XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
            XCTAssertEqual(r.fileCount, 6)
            for d in spec.destinations { try assertIdentical(spec.source, d) }
            XCTAssertEqual(try j.copiedFiles(job: spec.id).count, 6)
        }
    }

    func testCopiesToTwoDestinationsAndSeals() throws {
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options())
        var phases: [CopyPhase] = []
        let r = try CopyEngine(journal: try journal()).run(spec) { if case .phase(let p) = $0 { phases.append(p) } }

        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.fileCount, 5)
        XCTAssertEqual(phases, [.scanning, .copying, .rereadingSource, .verifying, .sealing, .done], "the spot check re-reads pieces of the card")
        XCTAssertEqual(r.sourceHealth.verdict, .good)
        XCTAssertGreaterThan(r.sourceHealth.spotChecks, 4)
        XCTAssertFalse(r.sourceHealth.fullyReread, "a healthy card is not read twice in full")
        for d in r.destinations {
            XCTAssertEqual(d.filesVerified, 5)
            try assertIdentical(card, d.url)
            XCTAssertTrue(fm.fileExists(atPath: d.url.appendingPathComponent("XDROOT/Empty").path), "empty folders are copied")
            XCTAssertFalse(fm.fileExists(atPath: d.url.appendingPathComponent(".DS_Store").path))
            XCTAssertFalse(fm.fileExists(atPath: d.url.appendingPathComponent("XDROOT/._A012C001.MXF").path))
            let v = try MHLVerifier.verify(root: d.url)
            XCTAssertTrue(v.isClean)
            XCTAssertEqual(v.verified.count, 5)
            let list = try MHLHistory.load(root: d.url).generations.last!.list
            XCTAssertEqual(list.process, .transfer)
            XCTAssertEqual(list.files.first?.hashes.map(\.algorithm), [.xxh128, .md5])
            XCTAssertEqual(list.files.first?.hashes.first?.action, .original)
            XCTAssertFalse(list.rootContent.isEmpty)
        }
        // Modification dates are carried over.
        let src = try card.appendingPathComponent("XDROOT/Clip/A012C001.MXF").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        let dst = try dest("RAID").appendingPathComponent("XDROOT/Clip/A012C001.MXF").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        XCTAssertEqual(src.timeIntervalSince1970, dst.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(r.sourceHashes["XDROOT/Clip/A012C004.MXF"]?[.md5],
                       HashAlgorithm.md5.digest(of: try Data(contentsOf: card.appendingPathComponent("XDROOT/Clip/A012C004.MXF"))))
    }

    /// The tape settings: a ring of buffers read ahead of the destinations (written in order, hashed
    /// in order) and one flush for the whole copy instead of one per file. Same bytes, same hashes, sealed.
    func testReadAheadRingAndSingleFlushGiveIdenticalSealedCopies() throws {
        var o = options()
        o.readAheadBytes = 8 * o.bufferSize      // 8 buffers of 256 KiB: files of up to 8 chunks in flight
        o.flushEachFile = false
        let spec = CopyJobSpec(source: card, destinations: [dest("TAPE"), dest("NAS")], options: o)
        let r = try CopyEngine(journal: try journal()).run(spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        for d in r.destinations {
            XCTAssertEqual(d.filesVerified, 5)
            try assertIdentical(card, d.url)
            XCTAssertTrue(try MHLVerifier.verify(root: d.url).isClean)
        }
        for (i, f) in ["A012C001", "A012C002", "A012C003", "A012C004"].enumerated() {
            let data = try Data(contentsOf: card.appendingPathComponent("XDROOT/Clip/\(f).MXF"))
            XCTAssertEqual(r.sourceHashes["XDROOT/Clip/\(f).MXF"]?[.md5], HashAlgorithm.md5.digest(of: data), "file \(i + 1)")
        }
    }

    /// Options saved before read-ahead and single flush existed decode with today's behaviour.
    func testOldOptionsDecodeWithoutReadAhead() throws {
        let old = #"{"algorithms":["xxh128"],"verification":"readback","bufferSize":1048576}"#
        let o = try JSONDecoder().decode(CopyOptions.self, from: Data(old.utf8))
        XCTAssertEqual(o.readAheadBytes, 0)
        XCTAssertTrue(o.flushEachFile)
        XCTAssertEqual(o.prefetchFiles, 0, "files are read one after the other unless asked")
    }

    /// Tape from a share: the next files read ahead, several at once, within a small memory budget
    /// (so the workers wait on it), the big file streamed as before. Same bytes, same hashes, sealed.
    func testFilesReadAheadGiveIdenticalSealedCopies() throws {
        let many = card.appendingPathComponent("XDROOT/Frames")
        try fm.createDirectory(at: many, withIntermediateDirectories: true)
        for i in 0..<60 {
            try randomData(20_000 + i * 9_973, seed: UInt64(100 + i)).write(to: many.appendingPathComponent(String(format: "F%04d.dpx", i)))
        }
        var o = options()
        o.readAheadBytes = 4 * o.bufferSize
        o.flushEachFile = false
        o.prefetchFiles = 3
        o.prefetchBytes = 1_500_000            // a few files at a time
        o.prefetchMaxFile = 1_100_000          // the 2 MB clip is read by the copy itself
        let spec = CopyJobSpec(source: card, destinations: [dest("TAPE"), dest("NAS")], options: o)
        let r = try CopyEngine(journal: try journal()).run(spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.fileCount, 65)
        for d in r.destinations {
            XCTAssertEqual(d.filesVerified, 65)
            try assertIdentical(card, d.url)
            XCTAssertTrue(try MHLVerifier.verify(root: d.url).isClean)
        }
        for p in ["XDROOT/Frames/F0007.dpx", "XDROOT/Frames/F0059.dpx", "XDROOT/Clip/A012C003.MXF"] {
            XCTAssertEqual(r.sourceHashes[p]?[.md5], HashAlgorithm.md5.digest(of: try Data(contentsOf: card.appendingPathComponent(p))), p)
        }
    }

    /// The read-ahead itself: files taken in order, some skipped (dropped, never handed out late), one
    /// that changed size since the scan left to the copy (nil), the budget never exceeded for long.
    func testFilePrefetcherHandsOutWholeFilesAndLetsTheCopyReadTheRest() throws {
        let dir = root.appendingPathComponent("prefetch")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [(path: String, size: UInt64)] = []
        var contents: [String: Data] = [:]
        for i in 0..<40 {
            let d = randomData(1_000 + i * 3_001, seed: UInt64(500 + i))
            let p = String(format: "f%02d.bin", i)
            try d.write(to: dir.appendingPathComponent(p))
            files.append((p, UInt64(d.count))); contents[p] = d
        }
        files.append(("big.bin", 10_000_000))         // over maxFile: never read ahead
        files[30].size += 5                            // f30 changed size since the scan
        let reads = SourceReads(options: CopyOptions(), hooks: CopyTestHooks())
        let pre = FilePrefetcher(root: dir, files: files, reads: reads, workers: 4, budget: 200_000, maxFile: 1_000_000, chunk: 1 << 20)
        defer { pre.stop() }
        var handed = 0
        for (i, f) in files.enumerated() where i % 3 != 1 {
            Thread.sleep(forTimeInterval: 0.01)        // a copy writing the previous file meanwhile
            let got = pre.take(f.path)
            if got != nil { handed += 1 }
            if f.path == "big.bin" || i == 30 { XCTAssertNil(got, f.path); continue }
            // A file may come back nil only if the workers never reached it; then the copy reads it.
            if let l = got {
                XCTAssertEqual(Data(bytes: l.ptr, count: l.count), contents[f.path], f.path)
            }
        }
        XCTAssertGreaterThan(handed, 15, "the workers read ahead of the copy")
        XCTAssertNil(pre.take("f01.bin"), "a file passed by is never handed out later")
    }

    /// A write-protected card with locked clips (the exFAT read-only attribute shows as `uchg` on
    /// macOS) and read-only folders. Copying it from its root must give plain copies that the next
    /// tool (Resolve's Clone Tool in post) can copy, rename and delete: AlphaReplica writes new files
    /// and folders and carries over only the dates, never the card's modes, locks, ACLs or xattrs.
    /// A copy that keeps them (ditto, Finder) passes the locks on to every later copy.
    func testLockedReadOnlyCardGivesPlainWritableCopies() throws {
        let clips = card.appendingPathComponent("XDROOT/Clip")
        let locked = try fm.contentsOfDirectory(atPath: clips.path).filter { $0.hasSuffix(".MXF") }.map { clips.appendingPathComponent($0).path }
        for p in locked { XCTAssertEqual(chmod(p, 0o444), 0); XCTAssertEqual(chflags(p, UInt32(UF_IMMUTABLE)), 0) }
        let folders = [clips, card.appendingPathComponent("XDROOT"), card].map(\.path)
        for p in folders { XCTAssertEqual(chmod(p, 0o555), 0) }
        defer {
            for p in folders { chmod(p, 0o755) }
            for p in locked { chflags(p, 0); chmod(p, 0o644) }
        }

        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        let copy = dest("RAID")
        try assertIdentical(card, copy)
        let e = fm.enumerator(atPath: copy.path)
        var checked = 0
        while let rel = e?.nextObject() as? String {
            var st = stat()
            XCTAssertEqual(lstat(copy.appendingPathComponent(rel).path, &st), 0)
            XCTAssertEqual(st.st_flags, 0, "\(rel) carries flags \(st.st_flags)")
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            XCTAssertEqual(st.st_mode & (isDir ? 0o700 : 0o600), isDir ? 0o700 : 0o600, "\(rel) is not writable by its owner")
            XCTAssertEqual(listxattr(copy.appendingPathComponent(rel).path, nil, 0, XATTR_NOFOLLOW), 0, "\(rel) has extended attributes")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 6)
        // What post does next: rename a clip, then delete the copy.
        let clip = copy.appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        try fm.moveItem(at: clip, to: clip.deletingLastPathComponent().appendingPathComponent("renamed.MXF"))
        try fm.removeItem(at: copy)
    }

    func testCardHistoryIsCarriedOverAndContinued() throws {
        // A card that already has an ASC MHL (e.g. written by the camera or a previous tool).
        _ = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("FIRST")], options: options([.xxh128])))
        let cardWithHistory = dest("FIRST")
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: cardWithHistory, destinations: [root.appendingPathComponent("RAID/copy")],
                                                             options: options([.xxh128])))
        XCTAssertTrue(r.isSealed)
        let h = try MHLHistory.load(root: root.appendingPathComponent("RAID/copy"))
        XCTAssertEqual(h.generations.count, 2)
        XCTAssertTrue(h.chainProblems().isEmpty)
        XCTAssertTrue(h.generations[1].list.files.allSatisfy { $0.hashes.first?.action == .verified })
    }

    func testCardWhoseContentNoLongerMatchesItsOwnMHLIsNotSealed() throws {
        _ = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("FIRST")], options: options([.xxh128])))
        let tampered = dest("FIRST")
        try randomData(7, seed: 99).write(to: tampered.appendingPathComponent("XDROOT/Clip/A012C004.MXF"))
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: tampered, destinations: [dest("RAID")], options: options([.xxh128])))
        XCTAssertFalse(r.isSealed)
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.sourceChanged])
    }

    func testResumesAfterCablePullWithoutRereadingFinishedFiles() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options())
        let engine = CopyEngine(journal: j)
        // Pull the cable 3 chunks into the third clip.
        engine.hooks.beforeChunk = { path, offset in
            if path.hasSuffix("A012C003.MXF") && offset >= 3 * (256 << 10) { throw IOError("Input/output error (errno 5)") }
        }
        XCTAssertThrowsError(try engine.run(spec)) { e in
            guard case CopyError.sourceRead(let p, _) = e else { return XCTFail("\(e)") }
            XCTAssertEqual(p, "XDROOT/Clip/A012C003.MXF")
        }
        XCTAssertEqual(try j.job(spec.id)?.state, .interrupted)
        XCTAssertEqual(Set(try j.copiedFiles(job: spec.id).keys), ["XDROOT/Clip/A012C001.MXF", "XDROOT/Clip/A012C002.MXF"])
        let partial = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C003.MXF.replica-partial")
        XCTAssertEqual(FileIO.fileSize(partial), UInt64(3 * (256 << 10)))

        // Resume: count what is read from the source in the copy phase.
        let resumed = CopyEngine(journal: j)
        var readInCopy: UInt64 = 0
        var seenFirst = false
        resumed.hooks.beforeChunk = { path, _ in if path.hasSuffix("A012C001.MXF") { seenFirst = true } }
        let r = try resumed.run(spec) { e in
            if case .progress(let p) = e, p.phase == .copying { readInCopy = p.sourceBytesRead }
        }
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertFalse(seenFirst, "a file already copied must not be read from the source again")
        // Clip 3 is re-hashed from 0 (its partial is reused, not rewritten) + the remaining files.
        XCTAssertEqual(readInCopy, 2_000_000 + 7 + 6)
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        for d in r.destinations { try assertIdentical(card, d.url) }
        XCTAssertEqual(try j.job(spec.id)?.state, .finished)
    }

    func testReadBackCatchesCorruptionAndHeals() throws {
        let engine = CopyEngine(journal: nil)
        var corrupted = false
        engine.hooks.afterFileWritten = { path, d, url in
            guard d == 1, path.hasSuffix("A012C002.MXF"), !corrupted else { return }
            corrupted = true
            let h = try! FileHandle(forUpdating: url)
            try! h.seek(toOffset: 500_000)
            h.write(Data([0xFF ^ 0x42]))
            try! h.close()
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options()))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.destinations[0].healed, [])
        XCTAssertEqual(r.destinations[1].healed, ["XDROOT/Clip/A012C002.MXF"])
        try assertIdentical(card, dest("NAS"))
    }

    func testPersistentCorruptionFailsOnlyThatDestination() throws {
        let engine = CopyEngine(journal: nil)
        engine.hooks.afterFileWritten = { path, d, url in
            guard d == 1, path.hasSuffix("A012C002.MXF") else { return }
            let h = try! FileHandle(forUpdating: url)
            try! h.seek(toOffset: 10)
            h.write(Data([0, 0, 0]))
            try! h.close()
        }
        var reported: [FileFailure] = []
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options())) {
            if case .fileFailed(_, let f) = $0 { reported.append(f) }
        }
        XCTAssertFalse(r.isSealed)
        XCTAssertEqual(r.destinations[0].state, .sealed)
        XCTAssertEqual(r.destinations[1].state, .failed)
        XCTAssertEqual(r.destinations[1].failures.map(\.kind), [.mismatch])
        XCTAssertNil(r.destinations[1].mhlURL, "an unverified destination gets no MHL")
        XCTAssertFalse(fm.fileExists(atPath: dest("NAS").appendingPathComponent("ascmhl").path))
        XCTAssertEqual(reported.count, 1)
    }

    func testNeverOverwritesADifferentExistingFile() throws {
        let existing = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        try fm.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("someone else's clip".utf8).write(to: existing)
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertEqual(r.destinations[0].state, .failed)
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict])
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "someone else's clip")
        XCTAssertEqual(r.destinations[0].filesVerified, 4)
    }

    func testRerunOnIdenticalCopySkipsWritesButStillVerifies() throws {
        let spec1 = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options())
        XCTAssertTrue(try CopyEngine(journal: nil).run(spec1).isSealed)
        var wrote: UInt64 = 0
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options())) { e in
            if case .progress(let p) = e, p.phase == .copying { wrote = p.destinationBytes[0] }
        }
        XCTAssertTrue(r.isSealed)
        XCTAssertEqual(wrote, 0)
        XCTAssertEqual(try MHLHistory.load(root: dest("RAID")).generations.count, 2)
    }

    func testSizeOnlyCopiesButDoesNotSeal() throws {
        var o = options([.xxh128]); o.verification = .sizeOnly
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertEqual(r.destinations[0].state, .copied)
        XCTAssertNil(r.destinations[0].mhlURL)
        try assertIdentical(card, dest("RAID"))
    }

    func testRereadSource() throws {
        var o = options([.xxh128]); o.rereadSource = true
        var phases: [CopyPhase] = []
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)) {
            if case .phase(let p) = $0 { phases.append(p) }
        }
        XCTAssertTrue(r.isSealed)
        XCTAssertTrue(phases.contains(.rereadingSource))
    }

    func testRefusesDestinationInsideSourceAndMissingSource() {
        XCTAssertThrowsError(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [card.appendingPathComponent("copy")])))
        XCTAssertThrowsError(try CopyEngine(journal: nil).run(CopyJobSpec(source: root.appendingPathComponent("nope"), destinations: [dest("RAID")])))
        XCTAssertThrowsError(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [])))
    }

    func testCancelKeepsJobResumable() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options())
        let engine = CopyEngine(journal: j)
        engine.hooks.beforeChunk = { path, _ in if path.hasSuffix("A012C002.MXF") { engine.cancel() } }
        XCTAssertThrowsError(try engine.run(spec)) { XCTAssertTrue(($0 as? CopyError).map { if case .cancelled = $0 { true } else { false } } ?? false) }
        XCTAssertEqual(try j.job(spec.id)?.state, .interrupted)
        let r = try CopyEngine(journal: j).run(spec)
        XCTAssertTrue(r.isSealed)
        try assertIdentical(card, dest("RAID"))
    }

    // MARK: incremental (watch folders, shuttles)

    func testIncrementalCopiesOnlyNewFilesAndKeepsHistoryValid() throws {
        var o = options(); o.incremental = true
        let first = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o))
        XCTAssertTrue(first.isSealed)
        XCTAssertEqual(first.destinations[0].unchanged, 0)

        // The shuttle comes back with one new clip.
        try randomData(123_456, seed: 77).write(to: card.appendingPathComponent("XDROOT/Clip/A012C005.MXF"))
        let engine = CopyEngine(journal: nil)
        var readFrom: Set<String> = []
        engine.hooks.beforeChunk = { path, _ in readFrom.insert(path) }
        let second = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o))
        XCTAssertTrue(second.isSealed, "\(second.destinations.map(\.failures))")
        XCTAssertEqual(readFrom, ["XDROOT/Clip/A012C005.MXF"], "only the new file is read")
        for d in second.destinations {
            XCTAssertEqual(d.unchanged, 5)
            XCTAssertEqual(d.filesVerified, 6)
            let h = try MHLHistory.load(root: d.url)
            XCTAssertEqual(h.generations.count, 2)
            XCTAssertEqual(h.generations[1].list.files.map(\.path), ["XDROOT/Clip/A012C005.MXF"])
            XCTAssertTrue(h.generations[1].list.rootContent.isEmpty, "a partial generation has no root hash")
            let v = try MHLVerifier.verify(root: d.url)
            XCTAssertTrue(v.isClean)
            XCTAssertEqual(v.verified.count, 6)
            try assertIdentical(card, d.url)
        }

        // Nothing new: no new generation, still sealed, nothing read.
        readFrom = []
        let third = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertTrue(third.isSealed)
        XCTAssertTrue(readFrom.isEmpty)
        XCTAssertEqual(try MHLHistory.load(root: dest("RAID")).generations.count, 2)
    }

    func testIncrementalRecopiesAFileThatChanged() throws {
        var o = options([.xxh128]); o.incremental = true
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)).isSealed)
        // Same name, new content and date on the source; the old copy is the journal-less "conflict" case.
        let p = card.appendingPathComponent("XDROOT/Clip/A012C004.MXF")
        try randomData(9, seed: 5).write(to: p)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: p.path)
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertFalse(r.isSealed, "a changed file is never silently overwritten")
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict])
    }

    /// Read-back used to report nothing until it had finished: the UI showed no progress and no time left.
    func testReadBackPublishesProgressWhileItRuns() throws {
        try randomData(6_000_000, seed: 42).write(to: card.appendingPathComponent("XDROOT/Clip/BIG.MXF"))
        var verifying: [CopyProgress] = []
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options())) { e in
            if case .progress(let p) = e, p.phase == .verifying { verifying.append(p) }
        }
        XCTAssertTrue(r.isSealed)
        let total = verifying.first?.totalBytes ?? 0
        XCTAssertTrue(verifying.contains { $0.destinationBytes.contains { $0 > 0 && $0 < total } }, "progress is published during read-back")
        XCTAssertTrue(verifying.contains { $0.currentFile != nil }, "the file being read back is named")
        XCTAssertEqual(verifying.last?.destinationBytes, [total, total], "ends at 100 % on every destination")
    }

    func testIncrementalReadBackCountsSealedFilesAsDone() throws {
        var o = options(); o.incremental = true
        _ = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        try randomData(1000, seed: 3).write(to: card.appendingPathComponent("XDROOT/Clip/NEW.MXF"))
        var last: CopyProgress?
        _ = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)) { e in
            if case .progress(let p) = e, p.phase == .verifying { last = p }
        }
        XCTAssertEqual(last?.destinationBytes.first, last?.totalBytes)
    }

    // MARK: a sealed copy is never replaced by a different file (security review M1)

    /// Two "cards" with the same file name, size and date but different bytes.
    func twoVersions() throws -> (good: URL, other: URL, date: Date) {
        let date = Date(timeIntervalSince1970: 1_796_036_400)
        let good = root.appendingPathComponent("first/A001"), other = root.appendingPathComponent("second/A001")
        for (dir, text) in [(good, "GOOD-ORIGINAL-CLIP-DATA-0001"), (other, "EVIL-REPLACED-CLIP-DATA-9999")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent("clip.mov")
            try Data(text.utf8).write(to: f)
            try fm.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: f.path)
        }
        return (good, other, date)
    }

    func noFailedAction(_ dest: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        for g in try MHLHistory.load(root: dest).generations {
            XCTAssertFalse(g.list.files.contains { $0.hashes.contains { $0.action == .failed } }, "\(g.fileName) records action=failed", file: file, line: line)
        }
    }

    /// The reviewer's t1 probe: a later copy of a different card with the same name, size and date
    /// used to read back as a mismatch, "heal" the sealed copy with the new bytes and end SEALED.
    func testLaterCopyNeverOverwritesASealedFile() throws {
        let v = try twoVersions()
        let raid = root.appendingPathComponent("RAID/A001")
        XCTAssertTrue(try CopyEngine(journal: try journal()).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128]))).isSealed)

        let r = try CopyEngine(journal: try journal()).run(CopyJobSpec(source: v.other, destinations: [raid], options: options([.xxh128])))
        XCTAssertFalse(r.isSealed)
        XCTAssertEqual(r.destinations[0].state, .failed)
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict])
        XCTAssertEqual(r.destinations[0].failures.first?.path, "clip.mov")
        XCTAssertEqual(r.destinations[0].healed, [])
        XCTAssertNil(r.destinations[0].mhlURL)
        XCTAssertEqual(try String(contentsOf: raid.appendingPathComponent("clip.mov"), encoding: .utf8), "GOOD-ORIGINAL-CLIP-DATA-0001")
        XCTAssertEqual(try MHLHistory.load(root: raid).generations.count, 1, "no generation is written for a failed job")
        try noFailedAction(raid)
        XCTAssertTrue(try MHLVerifier.verify(root: raid).isClean)
    }

    /// Healing still repairs a sealed copy that rotted, when the source is the file the MHL sealed.
    func testDamagedSealedCopyIsRepairedFromTheSameSource() throws {
        let v = try twoVersions()
        let raid = root.appendingPathComponent("RAID/A001")
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128]))).isSealed)
        let onRaid = raid.appendingPathComponent("clip.mov")
        try Data("GOOD-ORIGINAL-CLIP-DATA-000X".utf8).write(to: onRaid)              // bit rot: same size
        try fm.setAttributes([.modificationDate: v.date], ofItemAtPath: onRaid.path)  // and the same date
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128])))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.destinations[0].healed, ["clip.mov"])
        XCTAssertEqual(try String(contentsOf: onRaid, encoding: .utf8), "GOOD-ORIGINAL-CLIP-DATA-0001")
        try noFailedAction(raid)
        XCTAssertTrue(try MHLVerifier.verify(root: raid).isClean)

        // A damaged copy is not "repaired" with a third, different file either.
        try Data("GOOD-ORIGINAL-CLIP-DATA-000X".utf8).write(to: onRaid)
        try fm.setAttributes([.modificationDate: v.date], ofItemAtPath: onRaid.path)
        let other = try CopyEngine(journal: nil).run(CopyJobSpec(source: v.other, destinations: [raid], options: options([.xxh128])))
        XCTAssertFalse(other.isSealed)
        XCTAssertEqual(other.destinations[0].failures.map(\.kind), [.conflict])
        XCTAssertEqual(try String(contentsOf: onRaid, encoding: .utf8), "GOOD-ORIGINAL-CLIP-DATA-000X", "left as it was")
    }

    /// No MHL on the destination: a file with the same name, size and date that this job did not write stays as it is.
    func testExistingFileWithSameSizeAndDateIsLeftUntouched() throws {
        let v = try twoVersions()
        let raid = root.appendingPathComponent("RAID/A001")
        try fm.createDirectory(at: raid, withIntermediateDirectories: true)
        let onRaid = raid.appendingPathComponent("clip.mov")
        try fm.copyItem(at: v.other.appendingPathComponent("clip.mov"), to: onRaid)
        try fm.setAttributes([.modificationDate: v.date], ofItemAtPath: onRaid.path)
        let r = try CopyEngine(journal: try journal()).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128])))
        XCTAssertFalse(r.isSealed)
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict])
        XCTAssertEqual(try String(contentsOf: onRaid, encoding: .utf8), "EVIL-REPLACED-CLIP-DATA-9999")
        XCTAssertFalse(fm.fileExists(atPath: raid.appendingPathComponent("ascmhl").path))
    }

    /// A file missing from a sealed destination is not replaced by a different file of the same size.
    /// A file the operator removed from a sealed destination (a shuttle rule, an old copy deleted) and that now
    /// comes back as a different file: nothing is overwritten by copying it, so it is copied; only the seal
    /// is refused, with a message naming the generation, and no generation ever says "failed".
    func testMissingSealedFileIsCopiedButTheContradictingHistoryIsNotSealed() throws {
        let v = try twoVersions()
        let raid = root.appendingPathComponent("RAID/A001")
        let slot = raid.appendingPathComponent("clip.mov")
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128]))).isSealed)
        try fm.removeItem(at: slot)
        var o = options([.xxh128]); o.incremental = true                                // a COPY / shuttle rule

        // Same name, size and date as the sealed file but other bytes: copied, it would pass for the sealed
        // file on the next incremental visit, so it is the one case that is not copied.
        let same = try CopyEngine(journal: nil).run(CopyJobSpec(source: v.other, destinations: [raid], options: o))
        XCTAssertFalse(same.isSealed)
        XCTAssertEqual(same.destinations[0].failures.map(\.kind), [.conflict])
        XCTAssertTrue(same.destinations[0].failures[0].detail.contains("would pass for the sealed file"))
        XCTAssertFalse(fm.fileExists(atPath: slot.path))
        XCTAssertFalse(fm.fileExists(atPath: slot.path + ".replica-partial"))

        // The usual case, a newer file under the old name: copied, verified, not sealed, on every visit.
        try fm.setAttributes([.modificationDate: v.date.addingTimeInterval(3600)], ofItemAtPath: v.other.appendingPathComponent("clip.mov").path)
        for _ in 0..<2 {
            let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: v.other, destinations: [raid], options: o))
            XCTAssertFalse(r.isSealed)
            XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict])
            let why = try XCTUnwrap(r.destinations[0].failures.first?.detail)
            XCTAssertTrue(why.contains("generation 1") && why.contains("new destination folder") && why.contains("ascmhl"), why)
            XCTAssertEqual(try String(contentsOf: slot, encoding: .utf8), "EVIL-REPLACED-CLIP-DATA-9999", "copied: nothing was there to overwrite")
            XCTAssertEqual(try MHLHistory.load(root: raid).generations.count, 1)
            try noFailedAction(raid)
        }
        // Once the operator removes that copy, the file the history sealed is restored and the destination seals again.
        try fm.removeItem(at: slot)
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: v.good, destinations: [raid], options: options([.xxh128]))).isSealed)
        XCTAssertEqual(try String(contentsOf: slot, encoding: .utf8), "GOOD-ORIGINAL-CLIP-DATA-0001")
        try noFailedAction(raid)
    }

    /// A copy this job wrote that stays wrong after the heal (flaky cable, bad reader) is set aside, so pressing
    /// Start again (a new job) copies it afresh instead of calling it someone else's file for ever.
    func testCopyThatFailedVerificationIsCopiedAgainByTheNextJob() throws {
        let engine = CopyEngine(journal: try journal())
        engine.hooks.afterFileWritten = { path, _, url in
            guard path.hasSuffix("A012C002.MXF") else { return }
            let date = try! url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
            let h = try! FileHandle(forUpdating: url); try! h.seek(toOffset: 10); h.write(Data([0, 0, 0])); try! h.close()
            try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)   // looks finished
        }
        let first = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertFalse(first.isSealed)
        XCTAssertEqual(first.destinations[0].failures.map(\.kind), [.mismatch])
        let clip = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C002.MXF")
        XCTAssertFalse(fm.fileExists(atPath: clip.path), "a wrong copy never sits under its final name")
        XCTAssertTrue(fm.fileExists(atPath: clip.path + ".replica-partial"), "its bytes are kept aside")
        XCTAssertTrue(first.warnings.contains { $0.contains("set aside") })

        let again = try CopyEngine(journal: try journal()).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertTrue(again.isSealed, "\(again.destinations.map(\.failures))")
        try assertIdentical(card, dest("RAID"))
        XCTAssertFalse(fm.fileExists(atPath: clip.path + ".replica-partial"))
    }

    /// --reread-source: the source read differently the second time; the copy of the first read is not left as a good file.
    func testSourceThatReadsDifferentlyLeavesNoFinalCopy() throws {
        let src = card.appendingPathComponent("XDROOT/Clip/A012C004.MXF")
        let date = try src.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        var o = options([.xxh128]); o.rereadSource = true
        let engine = CopyEngine(journal: try journal())
        engine.hooks.afterFileWritten = { path, _, _ in     // the reader returns other bytes next time
            guard path.hasSuffix("A012C004.MXF") else { return }
            try! Data("1234567".utf8).write(to: src)
            try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: src.path)
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertFalse(r.isSealed)
        XCTAssertTrue(r.destinations[0].failures.map(\.kind).contains(.sourceChanged))
        XCTAssertFalse(fm.fileExists(atPath: dest("RAID").appendingPathComponent("XDROOT/Clip/A012C004.MXF").path))
        // Next Start, the reader is fine: copied and sealed.
        let next = try CopyEngine(journal: try journal()).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertTrue(next.isSealed, "\(next.destinations.map(\.failures))")
        try assertIdentical(card, dest("RAID"))
    }

    /// A job interrupted under the previous journal format (no record of where it wrote) still heals its own
    /// finished copy when it is resumed, as that version did.
    func testJobFromTheOldJournalFormatHealsItsOwnCopy() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options())
        let engine = CopyEngine(journal: j)
        engine.hooks.afterFileWritten = { path, _, url in
            guard path.hasSuffix("A012C001.MXF") else { return }
            let date = try! url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
            let h = try! FileHandle(forUpdating: url); try! h.seek(toOffset: 10); h.write(Data([0, 0, 0])); try! h.close()
            try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        engine.hooks.beforeChunk = { path, _ in if path.hasSuffix("A012C003.MXF") { engine.cancel() } }
        XCTAssertThrowsError(try engine.run(spec))
        // What the previous version left: files and jobs only.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [j.url.path, "DELETE FROM written; DELETE FROM write_tracking;"]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let r = try CopyEngine(journal: try journal()).run(spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.destinations[0].healed, ["XDROOT/Clip/A012C001.MXF"])
        try assertIdentical(card, dest("RAID"))
    }

    // MARK: review of the M1 follow-ups: the same job run again never costs a sealed copy

    /// The same job run again after the destination was sealed (`replica resume <id>`, Resume on a stale job)
    /// with another file under the same name at the source (another card mounted under the same path): the copy
    /// this job wrote earlier is the destination's sealed file now, and only that very file may replace it.
    func testSameJobRunAgainNeverReplacesWhatTheDestinationSealed() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128]))
        XCTAssertTrue(try CopyEngine(journal: j).run(spec).isSealed)
        let src = card.appendingPathComponent("XDROOT/Clip/A012C002.MXF")
        let clip = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C002.MXF")
        let original = try Data(contentsOf: src)
        let date = try src.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        let sealed = try Data(contentsOf: clip)

        // Another size, then the sealed size with another date: neither replaces the sealed copy.
        for (size, seed) in [(500_000, UInt64(77)), (1_048_576, UInt64(78))] {
            try randomData(size, seed: seed).write(to: src)
            try fm.setAttributes([.modificationDate: date.addingTimeInterval(3600)], ofItemAtPath: src.path)
            let r = try CopyEngine(journal: j).run(spec)
            XCTAssertFalse(r.isSealed, "\(size)")
            XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.conflict], "\(size)")
            XCTAssertTrue(r.destinations[0].failures[0].detail.contains("left untouched"), r.destinations[0].failures[0].detail)
            XCTAssertEqual(try Data(contentsOf: clip), sealed, "the sealed copy was replaced (\(size) bytes at the source)")
            XCTAssertFalse(fm.fileExists(atPath: clip.path + ".replica-partial"))
            XCTAssertTrue(try MHLVerifier.verify(root: dest("RAID")).isClean)
        }

        // A repair is still possible: the copy on the destination is cut short, the source is the sealed file again.
        try original.write(to: src)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: src.path)
        try sealed.prefix(1000).write(to: clip)
        let repaired = try CopyEngine(journal: j).run(spec)
        XCTAssertTrue(repaired.isSealed, "\(repaired.destinations.map(\.failures))")
        XCTAssertEqual(try Data(contentsOf: clip), sealed)
        try noFailedAction(dest("RAID"))
    }

    /// Resume on a stale interrupted job after another job sealed the destination, with re-read on and a reader that
    /// now returns other bytes: the failure is the source's. The copy this job wrote earlier is the sealed one; set
    /// aside as .replica-partial, the next Start truncated and then deleted it, and the sealed bytes were gone.
    func testFailureOnAJobRunAgainNeverSetsASealedCopyAside() throws {
        let j = try journal()
        var o = options([.xxh128]); o.rereadSource = true
        let stale = CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)
        let first = CopyEngine(journal: j)
        first.hooks.beforeChunk = { path, _ in if path.hasSuffix("A012C003.MXF") { first.cancel() } }
        XCTAssertThrowsError(try first.run(stale))                                                           // interrupted after two clips
        XCTAssertTrue(try CopyEngine(journal: j).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o)).isSealed)  // Start again: sealed
        let src = card.appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        let clip = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        let sealed = try Data(contentsOf: clip)
        let date = try src.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try randomData(300_001, seed: 99).write(to: src)                                                     // same size and date, other bytes
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: src.path)

        let resumed = try CopyEngine(journal: j).run(stale)
        XCTAssertFalse(resumed.isSealed)
        XCTAssertTrue(resumed.destinations[0].failures.map(\.kind).contains(.sourceChanged))
        XCTAssertEqual(try? Data(contentsOf: clip), sealed, "the sealed copy must stay under its name")
        XCTAssertFalse(fm.fileExists(atPath: clip.path + ".replica-partial"))
        // Start again with the same wrong bytes at the source: still untouched.
        let next = try CopyEngine(journal: j).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128])))
        XCTAssertFalse(next.isSealed)
        XCTAssertEqual(try? Data(contentsOf: clip), sealed)
        XCTAssertTrue(try MHLVerifier.verify(root: dest("RAID")).isClean)
    }

    /// The rule above does not shield what this run itself wrote: a file copied into an empty slot of a sealed
    /// destination that fails verification is still set aside, and the next Start restores it.
    func testFreshCopyIntoASealedDestinationIsStillSetAsideWhenItFails() throws {
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128]))).isSealed)
        let clip = dest("RAID").appendingPathComponent("XDROOT/Clip/A012C002.MXF")
        try fm.removeItem(at: clip)
        let engine = CopyEngine(journal: nil)
        engine.hooks.afterFileWritten = { path, _, url in
            guard path.hasSuffix("A012C002.MXF") else { return }
            let date = try! url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
            let h = try! FileHandle(forUpdating: url); try! h.seek(toOffset: 10); h.write(Data([0, 0, 0])); try! h.close()
            try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128])))
        XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.mismatch])
        XCTAssertFalse(fm.fileExists(atPath: clip.path))
        XCTAssertTrue(fm.fileExists(atPath: clip.path + ".replica-partial"))
        let next = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128])))
        XCTAssertTrue(next.isSealed, "\(next.destinations.map(\.failures))")
        try assertIdentical(card, dest("RAID"))
        XCTAssertTrue(try MHLVerifier.verify(root: dest("RAID")).isClean)
    }

    /// A source that carries its own MHL (a shuttle or a RAID folder sealed earlier) with a file changed since:
    /// the job is not sealed, but the copy is what the source holds now, read back and matching. It is not a copy
    /// that failed: set aside, the destination never had the file under its name, on any run.
    func testFaithfulCopyOfAFileThatDiffersFromTheSourcesOwnMHLStaysInPlace() throws {
        let shuttle = dest("SHUTTLE")
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [shuttle], options: options([.xxh128]))).isSealed)
        try Data("edited since the shuttle was sealed".utf8).write(to: shuttle.appendingPathComponent("XDROOT/MEDIAPRO.XML"))
        let onRaid = dest("RAID").appendingPathComponent("XDROOT/MEDIAPRO.XML")
        for _ in 0..<2 {
            let r = try CopyEngine(journal: try journal()).run(CopyJobSpec(source: shuttle, destinations: [dest("RAID")], options: options([.xxh128])))
            XCTAssertFalse(r.isSealed)
            XCTAssertEqual(r.destinations[0].failures.map(\.kind), [.sourceChanged])
            XCTAssertEqual(try? String(contentsOf: onRaid, encoding: .utf8), "edited since the shuttle was sealed", "the copy must stay under its name")
            XCTAssertFalse(fm.fileExists(atPath: onRaid.path + ".replica-partial"))
            XCTAssertFalse(r.warnings.contains { $0.contains("set aside") })
        }
    }

    /// The job specs in a journal written before `incremental` existed have no such key (three of the four jobs
    /// in the operator's journal, the interrupted one included). They must still be listed and resumable.
    func testJobSavedByAnEarlierVersionIsStillListedAndResumes() throws {
        let j = try journal()
        let spec = CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128]))
        let engine = CopyEngine(journal: j)
        engine.hooks.beforeChunk = { path, _ in if path.hasSuffix("A012C003.MXF") { engine.cancel() } }
        XCTAssertThrowsError(try engine.run(spec))

        // The row as that version left it: options without "incremental", and none of the write tables' rows.
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as? [String: Any])
        var opts = try XCTUnwrap(o["options"] as? [String: Any])
        XCTAssertNotNil(opts.removeValue(forKey: "incremental"))
        o["options"] = opts
        let blob = root.appendingPathComponent("old-spec.json")
        try JSONSerialization.data(withJSONObject: o).write(to: blob)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [j.url.path, "UPDATE jobs SET spec = CAST(readfile('\(blob.path)') AS BLOB); DELETE FROM written; DELETE FROM write_tracking;"]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let reopened = try journal()
        XCTAssertEqual(try reopened.jobs().map(\.spec.id), [spec.id], "the job is no longer listed")
        let old = try XCTUnwrap(try reopened.job(spec.id), "the job can no longer be resumed")
        XCTAssertEqual(old.state, .interrupted)
        XCTAssertEqual(old.spec, spec)
        let r = try CopyEngine(journal: reopened).run(old.spec)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        try assertIdentical(card, dest("RAID"))
    }

    /// A.MOV beside a.mov (case-insensitive destination) and é in NFC beside NFD: refused at scan, nothing of them written.
    func testCaseAndUnicodeCollisionsAreRefusedBeforeCopying() throws {
        let engine = CopyEngine(journal: nil)
        let caseSensitive = PathCollisions.isCaseSensitive(root)
        engine.hooks.afterScan = { scan in
            // Names this test volume cannot hold side by side, as a case-sensitive or exFAT source can.
            if !caseSensitive { scan.files.append(.init(path: "XDROOT/Clip/a012c001.mxf", size: 300_001, modified: nil, created: nil)) }
            scan.files.append(.init(path: "XDROOT/Caf\u{E9}.MXF", size: 5, modified: nil, created: nil))
            scan.files.append(.init(path: "XDROOT/Cafe\u{301}.MXF", size: 6, modified: nil, created: nil))
        }
        var reported: [FileFailure] = []
        let r = try engine.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options([.xxh128]))) {
            if case .fileFailed(_, let f) = $0 { reported.append(f) }
        }
        XCTAssertFalse(r.isSealed)
        let refused = r.destinations[0].failures
        XCTAssertTrue(refused.allSatisfy { $0.kind == .conflict }, "\(refused)")
        XCTAssertEqual(refused.filter { $0.path.unicodeScalars.contains("\u{301}") || $0.path.unicodeScalars.contains("\u{E9}") }.count, 2)
        XCTAssertTrue(refused.allSatisfy { $0.detail.contains("one name on this destination") })
        if !caseSensitive {
            XCTAssertTrue(refused.contains { $0.path == "XDROOT/Clip/A012C001.MXF" })
            XCTAssertTrue(refused.contains { $0.path == "XDROOT/Clip/a012c001.mxf" })
            XCTAssertFalse(fm.fileExists(atPath: dest("RAID").appendingPathComponent("XDROOT/Clip/A012C001.MXF").path), "neither of the pair is written")
        }
        XCTAssertEqual(reported.count, refused.count)
        XCTAssertFalse(fm.fileExists(atPath: dest("RAID").appendingPathComponent("ascmhl").path))
        // The other files are still copied and verified.
        XCTAssertEqual(try Data(contentsOf: dest("RAID").appendingPathComponent("XDROOT/Clip/A012C002.MXF")),
                       try Data(contentsOf: card.appendingPathComponent("XDROOT/Clip/A012C002.MXF")))
    }

    func testCollisionFinder() {
        XCTAssertTrue(PathCollisions.blocked(files: ["A/x.mov", "B/x.mov"], directories: ["A", "B"], caseInsensitive: true).isEmpty)
        let ci = PathCollisions.blocked(files: ["A/x.mov", "a/y.mov"], directories: ["A", "a"], caseInsensitive: true)
        XCTAssertEqual(Set(ci.map(\.path)), ["A/x.mov", "a/y.mov"], "files under colliding folders")
        XCTAssertTrue(PathCollisions.blocked(files: ["A/x.mov", "a/y.mov"], directories: ["A", "a"], caseInsensitive: false).isEmpty)
        let nfc = PathCollisions.blocked(files: ["Caf\u{E9}/1.wav", "Cafe\u{301}/2.wav"], directories: [], caseInsensitive: false)
        XCTAssertEqual(nfc.count, 2, "Unicode forms collide even on a case-sensitive destination")
        XCTAssertTrue(nfc[0].detail.contains("\\u{301}") || nfc[1].detail.contains("\\u{301}"), "the decomposed spelling is shown")
    }

    // MARK: a crafted ascmhl/ on the card (security review L1)

    func craftedCard(chainSeq: String, path: String) throws -> URL {
        let vol = root.appendingPathComponent("vol"), c = vol.appendingPathComponent("CARD")
        try fm.createDirectory(at: c.appendingPathComponent("ascmhl"), withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: c.appendingPathComponent("clip.mov"))
        let mhl = "<?xml version=\"1.0\"?><hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\"><hashes/></hashlist>"
        try Data(mhl.utf8).write(to: c.appendingPathComponent("ascmhl/0001_x.mhl"))
        let chain = "<?xml version=\"1.0\"?><ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\"><hashlist sequencenr=\"\(chainSeq)\"><path>\(path)</path><c4>c4x</c4></hashlist></ascmhldirectory>"
        try Data(chain.utf8).write(to: c.appendingPathComponent("ascmhl/ascmhl_chain.xml"))
        return c
    }

    /// The reviewer's t2 probe: sequencenr Int.max made the job trap (exit 133) after read-back, before the MHL.
    func testHugeGenerationNumberOnTheCardDoesNotCrash() throws {
        let c = try craftedCard(chainSeq: "9223372036854775807", path: "0001_x.mhl")
        let raid = root.appendingPathComponent("RAID/CARD")
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: c, destinations: [raid], options: options([.xxh128])))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertTrue(r.warnings.contains { $0.contains("ascmhl/ history was not used") })
        XCTAssertEqual(try MHLHistory.load(root: raid).generations.map(\.sequence), [1])
    }

    /// The reviewer's t3 probe: a chain entry "../../elsewhere/other.mhl" was read from outside the card
    /// and copied to <destination>/../elsewhere/other.mhl.
    func testCardHistoryCannotReadOrWriteOutsideAscmhl() throws {
        let c = try craftedCard(chainSeq: "1", path: "../../elsewhere/other.mhl")
        let mhl = "<?xml version=\"1.0\"?><hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\"><hashes/></hashlist>"
        try fm.createDirectory(at: root.appendingPathComponent("vol/elsewhere"), withIntermediateDirectories: true)
        try Data(mhl.utf8).write(to: root.appendingPathComponent("vol/elsewhere/other.mhl"))
        try fm.createDirectory(at: root.appendingPathComponent("RAID/elsewhere"), withIntermediateDirectories: true)
        let raid = root.appendingPathComponent("RAID/CARD")
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: c, destinations: [raid], options: options([.xxh128])))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("RAID/elsewhere/other.mhl").path), "written outside ascmhl/")
        XCTAssertTrue(r.isSealed)
        XCTAssertTrue(r.warnings.contains { $0.contains("ascmhl/ history was not used") })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: raid.appendingPathComponent("ascmhl").path).filter { $0.hasSuffix(".mhl") }.count, 1)
    }

    /// Review of L1: a plain generation name that is a symbolic link (an APFS/HFS+ shuttle can carry one) was
    /// still read from outside the card, and the link itself was copied into <destination>/ascmhl/.
    func testCardHistoryThroughALinkIsNotFollowedNorCopied() throws {
        let c = try craftedCard(chainSeq: "1", path: "0001_x.mhl")
        let outside = root.appendingPathComponent("elsewhere/other.mhl")
        try fm.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: c.appendingPathComponent("ascmhl/0001_x.mhl"), to: outside)
        try fm.createSymbolicLink(at: c.appendingPathComponent("ascmhl/0001_x.mhl"), withDestinationURL: outside)
        let raid = root.appendingPathComponent("RAID/CARD")
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: c, destinations: [raid], options: options([.xxh128])))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertTrue(r.warnings.contains { $0.contains("ascmhl/ history was not used") })
        let inHistory = try fm.contentsOfDirectory(atPath: raid.appendingPathComponent("ascmhl").path)
        XCTAssertEqual(inHistory.filter { $0.hasSuffix(".mhl") }.count, 1, "only the generation written by this copy")
        for name in inHistory {
            let type = try fm.attributesOfItem(atPath: raid.appendingPathComponent("ascmhl/\(name)").path)[.type] as? FileAttributeType
            XCTAssertEqual(type, .typeRegular, "\(name) is a link at the destination")
        }
        XCTAssertTrue(try MHLVerifier.verify(root: raid).isClean)
    }
}
