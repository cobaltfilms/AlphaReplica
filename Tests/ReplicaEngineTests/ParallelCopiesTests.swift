import XCTest
@testable import ReplicaEngine

/// Several copies at once (Paul, 2026-12-09): the planner, the speed probe, the batch chart's data.
final class ParallelCopiesTests: XCTestCase {
    typealias C = ParallelPlanner.Candidate
    let mb = 1e6

    private func cand(_ src: String, _ dests: [String] = ["//nas"], rate: Double? = 100e6) -> C {
        C(id: UUID(), sourceDevice: src, destinations: dests, sourceRate: rate)
    }

    // MARK: Planner

    /// Seven old drives (~100 MB/s each) to a NAS that takes 1 GB/s with several writers: all seven run.
    func testSlowDrivesToFastNASAllRun() {
        let queued = (0..<7).map { cand("disk\($0 + 6)") }
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 350 * mb, parallel: 1000 * mb, streams: 4)]
        let picks = ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8)
        XCTAssertEqual(picks, queued.map(\.id))
    }

    /// Paul, 2026-12-09: a NAS that takes 303 MB/s with one copy and 316 with four, seven drives
    /// reading ~100 MB/s. Not faster with four is not slower with four: three copies fill it (0.3.1 ran one).
    func testDestinationAsFastWithSeveralTakesSeveralSlowCopies() {
        let rates: [Double] = [94, 128, 74, 110, 100, 90, 120].map { $0 * mb }
        let queued = rates.enumerated().map { cand("disk\($0.offset + 6)", rate: $0.element) }
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 303 * mb, parallel: 316 * mb, streams: 4)]
        XCTAssertTrue(caps["//nas"]!.takesSeveral)
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8), Array(queued.prefix(3).map(\.id)))
        // Raised once the running copies show it was not the limit: more start.
        let more = ["//nas": SpeedProbe.WriteSpeed(single: 303 * mb, parallel: 900 * mb, streams: 4)]
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: more, limit: 8).count, 7)
    }

    /// The NAS fills: 300 MB/s drives into 700 MB/s → two, and a third would get under half its speed.
    func testStopsWhenTheDestinationIsFull() {
        let queued = (0..<5).map { cand("disk\($0)", rate: 300 * mb) }
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 400 * mb, parallel: 700 * mb, streams: 4)]
        let picks = ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8)
        XCTAssertEqual(picks, Array(queued.prefix(2).map(\.id)))
    }

    /// A single spinning drive is slower with two writers: one copy at a time, as before.
    func testDriveSlowerWithTwoWritersKeepsOne() {
        let queued = [cand("disk4", ["disk2"]), cand("disk5", ["disk2"])]
        let caps = ["disk2": SpeedProbe.WriteSpeed(single: 200 * mb, parallel: 150 * mb, streams: 4)]
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8), [queued[0].id])
        // …and nothing more while one runs to it.
        let running = [ParallelPlanner.Running(sourceDevice: "disk4", destinations: ["disk2"], rate: 200 * mb)]
        XCTAssertEqual(ParallelPlanner.pick(queued: [queued[1]], running: running, capacities: caps, limit: 8), [])
    }

    /// Never measured (or could not be): one at a time there, but the first always starts.
    func testUnmeasuredDestinationOneAtATime() {
        let queued = [cand("disk4"), cand("disk5")]
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: [:], limit: 8), [queued[0].id])
    }

    /// Two folders (or partitions) of one drive are never read at once; a later card on another reader may go first.
    func testOneReaderPerSourceDevice() {
        let queued = [cand("disk4"), cand("disk4"), cand("disk5")]
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 500 * mb, parallel: 1000 * mb, streams: 4)]
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8), [queued[0].id, queued[2].id])
        XCTAssertEqual(ParallelPlanner.pickFixed(queued: queued, running: [], limit: 3), [queued[0].id, queued[2].id])
    }

    /// A copy to two destinations needs room on both.
    func testEveryDestinationMustHaveRoom() {
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 500 * mb, parallel: 1000 * mb, streams: 4),
                    "disk2": SpeedProbe.WriteSpeed(single: 200 * mb, parallel: 120 * mb, streams: 4)]
        let running = [ParallelPlanner.Running(sourceDevice: "disk4", destinations: ["//nas", "disk2"], rate: 100 * mb)]
        let both = cand("disk5", ["//nas", "disk2"]), nasOnly = cand("disk6", ["//nas"])
        XCTAssertEqual(ParallelPlanner.pick(queued: [both, nasOnly], running: running, capacities: caps, limit: 8), [nasOnly.id])
    }

    func testLimit() {
        let queued = (0..<10).map { cand("disk\($0)", rate: 10 * mb) }
        let caps = ["//nas": SpeedProbe.WriteSpeed(single: 500 * mb, parallel: 1000 * mb, streams: 4)]
        XCTAssertEqual(ParallelPlanner.pick(queued: queued, running: [], capacities: caps, limit: 8).count, 8)
        XCTAssertEqual(ParallelPlanner.pickFixed(queued: queued, running: [], limit: 3).count, 3)
    }

    // MARK: Tuner

    /// Runs `seconds` of a server whose total speed depends on the copies at once (`curve`, MB/s by
    /// count), with `waiting` copies that could start; returns the copies running at the end.
    private func simulate(_ curve: [Int: Double], start: Int = 2, waiting: Int = 6, seconds: Int = 3600,
                          noise: Double = 0) -> (running: Int, tuner: ConcurrencyTuner) {
        var t = ConcurrencyTuner(start: start, maximum: 8)
        var running = min(start, 1 + waiting), queued = 1 + waiting - running
        var bytes: UInt64 = 0
        let t0 = Date()
        for s in 0..<seconds {
            let wobble = noise == 0 ? 1 : 1 + noise * sin(Double(s) / 7)
            bytes += UInt64((curve[running] ?? 0) * 1e6 * wobble)
            switch t.observe(running: running, canGrow: queued > 0, bytes: bytes, at: t0.addingTimeInterval(Double(s))) {
            case .grow: running += 1; queued -= 1
            case .shrink: running -= 1; queued += 1
            case .hold: break
            }
        }
        return (running, t)
    }

    /// The office NAS: best with three copies (made-up curve around the measures of 2026-12-09:
    /// 94 MB/s alone, 145 with seven).
    func testTunerFindsTheBestNumber() {
        let curve: [Int: Double] = [1: 94, 2: 150, 3: 182, 4: 170, 5: 160, 6: 150, 7: 145]
        let r = simulate(curve, noise: 0.03)
        XCTAssertEqual(r.running, 3, r.tuner.summary)
        XCTAssertEqual(r.tuner.target, 3)
    }

    /// The server gets slower with several copies half-way (another machine starts writing to it):
    /// the copies come down to what it now takes best.
    func testTunerComesDownWhenTheServerChanges() {
        var t = ConcurrencyTuner(start: 2, maximum: 8)
        var running = 2, queued = 5
        var bytes: UInt64 = 0
        let t0 = Date()
        let before: [Int: Double] = [1: 100, 2: 200, 3: 300, 4: 400, 5: 500, 6: 600, 7: 700]
        let after: [Int: Double] = [1: 150, 2: 200, 3: 180, 4: 160, 5: 140, 6: 120, 7: 100]
        var shrinks = 0
        for s in 0..<7200 {
            bytes += UInt64((s < 1800 ? before : after)[running]! * 1e6)
            switch t.observe(running: running, canGrow: queued > 0, bytes: bytes, at: t0.addingTimeInterval(Double(s))) {
            case .grow: running += 1; queued -= 1
            case .shrink: running -= 1; queued += 1; shrinks += 1
            case .hold: break
            }
            if s == 1799 { XCTAssertEqual(running, 7, "all seven while each one helps") }
        }
        XCTAssertEqual(running, 2, t.summary)
        XCTAssertGreaterThanOrEqual(shrinks, 5)
    }

    /// A fast destination: every copy adds speed, so all of them run.
    func testTunerClimbsWhileItHelps() {
        let curve: [Int: Double] = [1: 100, 2: 200, 3: 300, 4: 400, 5: 500, 6: 600, 7: 700]
        XCTAssertEqual(simulate(curve).running, 7)
    }

    /// Two copies no faster than one: stays at... two is not slower, so it holds there, no further.
    func testTunerStopsWhenNothingIsGained() {
        let curve: [Int: Double] = [1: 300, 2: 305, 3: 250, 4: 200]
        let r = simulate(curve)
        XCTAssertEqual(r.running, 2, r.tuner.summary)
    }

    // MARK: Devices

    func testDeviceKeys() {
        XCTAssertEqual(SpeedProbe.deviceKey(mountedFrom: "/dev/disk6s2"), "disk6")
        XCTAssertEqual(SpeedProbe.deviceKey(mountedFrom: "/dev/disk12s1"), "disk12")
        XCTAssertEqual(SpeedProbe.deviceKey(mountedFrom: "//user@192.0.2.10/RAID"), "//192.0.2.10")
        XCTAssertEqual(SpeedProbe.deviceKey(mountedFrom: "//NAS._smb._tcp.local/SHARE"), "//nas._smb._tcp.local")
        XCTAssertEqual(SpeedProbe.deviceKey(mountedFrom: "map auto_home"), "map auto_home")
        // Two folders of one volume are one device.
        let tmp = FileManager.default.temporaryDirectory
        XCTAssertEqual(SpeedProbe.deviceKey(tmp), SpeedProbe.deviceKey(tmp.deletingLastPathComponent()))
    }

    // MARK: Probe

    func testProbeReadsAndWritesAndLeavesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src", isDirectory: true), dst = dir.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 48 << 20).write(to: src.appendingPathComponent("clip.mov"))
        // A leftover from a probe that was stopped goes too.
        try Data([1]).write(to: dst.appendingPathComponent(SpeedProbe.scratchPrefix + "old"))

        let r = try XCTUnwrap(SpeedProbe.readSpeed(src, seconds: 0.5))
        XCTAssertGreaterThan(r, 1e6)
        XCTAssertNil(SpeedProbe.readSpeed(dst), "nothing to read")

        let w = try XCTUnwrap(SpeedProbe.writeSpeed(dst, streams: 2, seconds: 0.3, maxBytesPerStream: 64 << 20))
        XCTAssertGreaterThan(w.single, 1e6)
        XCTAssertGreaterThan(w.parallel, 1e6)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst.path), [], "scratch files removed")
    }

    // MARK: Batch chart

    private func progress(_ phase: CopyPhase, read: UInt64, dest: [UInt64] = [0]) -> CopyProgress {
        CopyProgress(phase: phase, totalBytes: 1 << 40, totalFiles: 1, sourceBytesRead: read, destinationBytes: dest, filesDone: 0)
    }

    func testHistoryAddsCopiesTogether() {
        var h = ThroughputHistory()
        let t0 = Date(), a = UUID(), b = UUID()
        h.begin(job: a, label: "A", othersRunning: 0, at: t0)
        h.begin(job: b, label: "B", othersRunning: 1, at: t0)
        h.update(job: a, progress(.copying, read: 0))
        h.update(job: b, progress(.copying, read: 0))
        h.update(job: a, progress(.copying, read: 200_000_000))
        h.update(job: b, progress(.copying, read: 100_000_000))
        h.tick(running: 2, at: t0.addingTimeInterval(2))
        XCTAssertEqual(h.points.last?.copying ?? 0, 150e6, accuracy: 1)
        XCTAssertEqual(h.points.last?.running, 2)
        XCTAssertEqual(h.mostAtOnce, 2)
        XCTAssertEqual(h.starts.map(\.label), ["A", "B"])

        // A goes on to read back (its counter starts again); B keeps copying.
        h.update(job: a, progress(.verifying, read: 0, dest: [0, 0]))
        h.update(job: a, progress(.verifying, read: 0, dest: [300_000_000, 100_000_000]))
        h.update(job: b, progress(.copying, read: 300_000_000))
        h.tick(running: 2, at: t0.addingTimeInterval(4))
        XCTAssertEqual(h.points.last?.copying ?? 0, 100e6, accuracy: 1)
        XCTAssertEqual(h.points.last?.readingBack ?? 0, 200e6, accuracy: 1)
        XCTAssertEqual(h.stats(readingBack: false)?.average ?? 0, 125e6, accuracy: 1)

        // Nothing moves: a zero, not a gap.
        h.tick(running: 2, at: t0.addingTimeInterval(6))
        XCTAssertEqual(h.points.last?.total, 0)

        // A copy starting with none running begins a new batch.
        h.begin(job: UUID(), label: "C", othersRunning: 0, at: t0.addingTimeInterval(100))
        XCTAssertTrue(h.points.isEmpty)
        XCTAssertEqual(h.starts.map(\.label), ["C"])
    }

    func testHistoryStaysDrawable() {
        var h = ThroughputHistory()
        let t0 = Date(), a = UUID()
        h.begin(job: a, label: "A", othersRunning: 0, at: t0)
        h.update(job: a, progress(.copying, read: 0))
        for i in 1...2000 {
            h.update(job: a, progress(.copying, read: UInt64(i) * 200_000_000))
            h.tick(running: 1, at: t0.addingTimeInterval(Double(i) * 2))
        }
        XCTAssertLessThanOrEqual(h.points.count, ThroughputHistory.maxPoints)
        XCTAssertEqual(h.stats(readingBack: false)?.average ?? 0, 100e6, accuracy: 1e3)
    }
}
