import XCTest
@testable import ReplicaEngine
import ReplicaMHL
import ReplicaHash

/// A failing card, as the SD card of December 2026 behaved (see `SourceHealth`): reads that fail
/// then work, slow reads, and above all reads that succeed with wrong data.
final class FailingCardTests: XCTestCase {
    var root: URL!
    var card: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("replica-failing-\(UUID().uuidString)")
        card = root.appendingPathComponent("SOUND_664")
        try fm.createDirectory(at: card.appendingPathComponent("PROJECT/J1"), withIntermediateDirectories: true)
        for i in 1...4 {
            var x = UInt64(i) &* 0x9E3779B97F4A7C15 | 1
            var d = Data(count: 3_000_000 + i * 1000)
            d.withUnsafeMutableBytes { p in for k in 0..<p.count { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[k] = UInt8(truncatingIfNeeded: x) } }
            try d.write(to: card.appendingPathComponent("PROJECT/J1/7-\(i)T01.WAV"))
        }
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func dest(_ n: String) -> URL { root.appendingPathComponent(n).appendingPathComponent("SOUND_664") }
    func options() -> CopyOptions {
        var o = CopyOptions(); o.algorithms = [.xxh128]; o.bufferSize = 256 << 10; return o
    }
    func engine(_ configure: (inout CopyTestHooks) -> Void) -> CopyEngine {
        let e = CopyEngine(journal: nil)
        e.hooks.retryPause = 0
        configure(&e.hooks)
        return e
    }

    func testWrongDataWithoutAnErrorIsCaughtAndNothingIsSealed() throws {
        // The first read of every file returns one 16 KiB page wrong at 64 KiB; later reads are right.
        let seen = Locked(Set<String>())
        let e = engine { h in
            h.sourceReadData = { path, offset, bytes in
                guard offset == 0, bytes.count > 80 << 10 else { return }
                let first = seen.with { $0.insert(path).inserted }
                if first { for i in (64 << 10)..<(80 << 10) { bytes[i] ^= 0x5A } }
            }
        }
        let r = try e.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: options()))
        XCTAssertFalse(r.isSealed, "copies of what a failing card returned are never sealed")
        XCTAssertEqual(r.sourceHealth.verdict, .unreliable)
        XCTAssertEqual(r.sourceHealth.spotMismatches.count, 4, "the first window of each file differs")
        XCTAssertTrue(r.sourceHealth.fullyReread)
        XCTAssertEqual(Set(r.sourceHealth.filesReadDifferently), Set((1...4).map { "PROJECT/J1/7-\($0)T01.WAV" }))
        for d in r.destinations {
            XCTAssertEqual(d.failures.filter { $0.kind == .sourceChanged }.count, 4)
            XCTAssertFalse(fm.fileExists(atPath: d.url.appendingPathComponent("PROJECT/J1/7-1T01.WAV").path), "the wrong copy is set aside")
        }
        XCTAssertTrue(r.warnings.contains { $0.contains("Do not format or reuse this card") })
    }

    func testAReadThatWorksOnTheSecondTryIsKeptButTheCardIsSuspect() throws {
        let failedOnce = Locked(false)
        let e = engine { h in
            h.sourceReadAttempt = { path, offset, _ in
                if path.hasSuffix("7-2T01.WAV") && offset == 512 << 10 && !failedOnce.with({ let was = $0; $0 = true; return was }) {
                    throw IOError("Operation timed out")
                }
            }
        }
        let r = try e.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        XCTAssertEqual(r.sourceHealth.verdict, .suspect)
        XCTAssertEqual(r.sourceHealth.retriedReads.count, 1)
        XCTAssertTrue(r.sourceHealth.fullyReread, "a card that needed retries is read again in full")
        XCTAssertTrue(r.sourceHealth.filesReadDifferently.isEmpty)
    }

    func testAReadThatNeverWorksStopsTheJobAfterEveryAttempt() throws {
        let attempts = Locked(0)
        let e = engine { h in
            h.sourceReadAttempt = { path, offset, _ in
                if path.hasSuffix("7-3T01.WAV") && offset == 0 { attempts.with { $0 += 1 }; throw IOError("Input/output error") }
            }
        }
        XCTAssertThrowsError(try e.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))) { err in
            guard case CopyError.sourceRead(let p, let detail) = err else { return XCTFail("\(err)") }
            XCTAssertTrue(p.hasSuffix("7-3T01.WAV"))
            XCTAssertTrue(detail.contains("5 attempts"), detail)
        }
        XCTAssertEqual(attempts.get, 5)
    }

    func testVerySlowReadsMakeTheCardSuspect() throws {
        var o = options(); o.slowReadSeconds = 0.02
        let e = engine { h in
            h.sourceReadAttempt = { path, offset, _ in if path.hasSuffix("7-4T01.WAV") && offset == 0 { Thread.sleep(forTimeInterval: 0.05) } }
        }
        let r = try e.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: o))
        XCTAssertTrue(r.isSealed)
        XCTAssertEqual(r.sourceHealth.verdict, .suspect)
        XCTAssertGreaterThanOrEqual(r.sourceHealth.slowReads, 1)
        XCTAssertTrue(r.sourceHealth.fullyReread)
    }

    /// The SD card of December 2026, replayed from its measurements (numbers only, nothing from the
    /// card itself): 28 % of its 1 MiB areas were weak, and a read of a weak area came back wrong 61 %
    /// of the time, with no error. A wrong read starts on a 16 KiB page and spans about 40 KiB.
    /// The files are small here, but the rates are the card's.
    func testTheDecember2026CardIsCaughtAndNoFileFromItIsSealed() throws {
        let area = 1 << 20
        func mix(_ a: UInt64) -> UInt64 { var x = a &* 0x9E3779B97F4A7C15; x ^= x >> 31; x = x &* 0xBF58476D1CE4E5B9; return x ^ (x >> 29) }
        // The same weak areas on every run (`hashValue` is seeded anew in each process: some runs drew
        // a card whose wrong reads all missed, which the copy then rightly sealed).
        func stable(_ s: String) -> UInt64 { s.utf8.reduce(0xcbf29ce484222325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100000001b3 } }
        let reads = Locked(UInt64(0))
        let e = engine { h in
            h.sourceReadData = { path, offset, bytes in
                let n = reads.with { $0 += 1; return $0 }
                var start = 0
                while start < bytes.count {
                    let at = Int(offset) + start
                    let key = mix(stable(path) &+ UInt64(at / area))
                    let len = min(area - at % area, bytes.count - start)
                    if key % 100 < 28 && mix(key &+ n) % 100 < 61 {           // weak area, wrong this time
                        let page = Int(mix(key &+ n &+ 1) % UInt64(max(1, len >> 14))) << 14
                        let span = min(40 << 10, len - page)
                        for i in 0..<max(0, span) { bytes[start + page + i] = UInt8(truncatingIfNeeded: mix(UInt64(i) &+ n)) }
                    }
                    start += len
                }
            }
        }
        var o = options(); o.bufferSize = 1 << 20
        let r = try e.run(CopyJobSpec(source: card, destinations: [dest("RAID"), dest("NAS")], options: o))
        XCTAssertEqual(r.sourceHealth.verdict, .unreliable)
        XCTAssertTrue(r.sourceHealth.fullyReread)
        XCTAssertFalse(r.isSealed)
        // Every file that was sealed must be exactly the card's file; the rest were set aside.
        for d in r.destinations {
            for i in 1...4 {
                let rel = "PROJECT/J1/7-\(i)T01.WAV"
                let copy = d.url.appendingPathComponent(rel)
                if r.sourceHealth.filesReadDifferently.contains(rel) {
                    XCTAssertFalse(fm.fileExists(atPath: copy.path), "\(rel) read differently: not left as a copy")
                } else if fm.fileExists(atPath: copy.path) {
                    XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: card.appendingPathComponent(rel)),
                                   "\(rel) is kept as a copy: it must be right")
                }
            }
        }
    }

    /// A file rewritten on the source after it was copied (a folder still being filled) differs too,
    /// but its size or date changed: the file fails and is copied again, the card is not blamed.
    func testAFileChangedDuringTheCopyIsNotTheCardsFault() throws {
        let target = card.appendingPathComponent("PROJECT/J1/7-2T01.WAV")
        let reads = Locked(0)
        let e = engine { h in
            h.sourceReadAttempt = { path, offset, _ in
                guard path == "PROJECT/J1/7-2T01.WAV", offset == 0 else { return }
                // The second read of its start is the spot check: rewrite the file just before it.
                if reads.with({ $0 += 1; return $0 }) == 2, let f = try? FileHandle(forWritingTo: target) {
                    try? f.write(contentsOf: Data(repeating: 0xEE, count: 4096)); try? f.close()
                }
            }
        }
        let r = try e.run(CopyJobSpec(source: card, destinations: [dest("RAID")], options: options()))
        XCTAssertEqual(r.sourceHealth.verdict, .good, "\(r.sourceHealth.findings)")
        XCTAssertFalse(r.sourceHealth.fullyReread)
        XCTAssertEqual(r.destinations[0].failures.map(\.path), ["PROJECT/J1/7-2T01.WAV"])
        XCTAssertTrue(r.destinations[0].failures[0].detail.contains("changed on the source"))
        XCTAssertFalse(fm.fileExists(atPath: dest("RAID").appendingPathComponent("PROJECT/J1/7-2T01.WAV").path), "set aside, copied again next time")
        XCTAssertFalse(r.warnings.contains { $0.contains("Do not format") })
    }

    /// A card pulled out mid-job is not a failing card: the job stops, nothing is recorded against it.
    func testACardPulledOutIsNotCalledFailing() throws {
        // Pulled out during the copy (the 5th read), then during the spot check (the second read of a file's start).
        for pulledAtSpotCheck in [false, true] {
            let reads = Locked(0)
            let starts = Locked(0)
            let e = engine { h in
                h.sourceReadAttempt = { _, offset, _ in
                    let n = reads.with { $0 += 1; return $0 }
                    let s = offset == 0 ? starts.with { $0 += 1; return $0 } : 0
                    if pulledAtSpotCheck ? s > 4 : n == 5 { throw IOError("Device not configured (errno 6)", code: ENXIO) }
                }
            }
            XCTAssertThrowsError(try e.run(CopyJobSpec(source: card, destinations: [dest("RAID-\(pulledAtSpotCheck)")], options: options()))) { error in
                guard case CopyError.sourceRead(_, let detail) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(detail.contains("disconnected"), detail)
                XCTAssertFalse(detail.contains("attempts"), "no retries against a card that is gone, and the app does not record it")
            }
        }
    }

    func testSpotPlan() {
        XCTAssertEqual(CopyEngine.spotPlan(size: 0, window: 1 << 20, seed: "a"), [])
        XCTAssertEqual(CopyEngine.spotPlan(size: 1000, window: 1 << 20, seed: "a"), [0], "a small file: its only window")
        let p = CopyEngine.spotPlan(size: 100 << 20, window: 1 << 20, seed: "job/A001.WAV")
        XCTAssertEqual(p.count, 2); XCTAssertEqual(p.first, 0)
        XCTAssertEqual(p, CopyEngine.spotPlan(size: 100 << 20, window: 1 << 20, seed: "job/A001.WAV"), "the same windows when a job resumes")
        XCTAssertEqual(CopyEngine.spotPlan(size: 4 << 30, window: 1 << 20, seed: "x").count, 10, "one more per 512 MiB")
        XCTAssertEqual(CopyEngine.spotPlan(size: 1 << 40, window: 1 << 20, seed: "x").count, 64, "at most 64")
        XCTAssertEqual(CopyEngine.spotWindow(bufferSize: 16 << 20), 1 << 20)
        XCTAssertEqual(CopyEngine.spotWindow(bufferSize: 256 << 10), 256 << 10)
    }

    func testOldJobsDecodeWithTheChecksOn() throws {
        let old = #"{"algorithms":["xxh128"],"verification":"readback","rereadSource":false,"bufferSize":16777216}"#
        let o = try JSONDecoder().decode(CopyOptions.self, from: Data(old.utf8))
        XCTAssertTrue(o.spotCheckSource); XCTAssertEqual(o.readAttempts, 5); XCTAssertNil(o.slowReadSeconds)
    }
}
