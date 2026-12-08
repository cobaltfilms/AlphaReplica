import Foundation

/// Finishes the files a copy has written, on one thread per destination, while the next ones are
/// written: each is put on the medium, then given its final name and dates, in the order written.
///
/// A copy that waits for the medium after every file stalls at each one: a sequence of 600 frames of
/// 12 MB (7 GB) took 15–20 s to copy to two destinations on one SSD where one 7 GB file took 5–9 s
/// (Paul, 2026-12-08). Flushing behind is not enough on its own: a flush to the medium
/// (`F_FULLFSYNC`) empties the whole drive's cache and holds every write to that drive meanwhile, so
/// one per frame still cost 6–9 s of those 7 GB. Files are therefore finished in groups: up to
/// `batch` of them, or what has waited `delay` seconds, are each handed to the drive (`fsync`), then
/// one flush to the medium per device covers them all (8.7–13 s for the same copy).
///
/// A file's own steps keep their order: on the medium first, then under its final name, so a file
/// there by its name is on the medium. At most `batch` files wait per destination besides the
/// `batch` being finished (each holds its descriptor open); the copy waits for a free place.
/// `wait` finishes everything left, before anything is read back.
final class FileFinisher: @unchecked Sendable {
    struct Failure { let destination: Int; let path: String; let detail: String }

    private struct Item {
        let path: String
        let fd: Int32
        let since: TimeInterval
        /// Renames and dates the file, once it is on the medium.
        let complete: () throws -> Void
    }

    /// One destination's files and its thread.
    private final class Lane {
        let cond = NSCondition()
        var items: [Item] = []
        var closing = false
        var running = false
    }

    private let lanes: [Lane]
    private let flush: Bool
    private let batch: Int
    private let delay: TimeInterval
    private let failures = Locked([Failure]())

    /// `flush`: put each file on the medium before its final name (else only rename it, in order).
    init(destinations: Int, flush: Bool = true, batch: Int = 16, delay: TimeInterval = 0.5) {
        lanes = (0..<destinations).map { _ in Lane() }
        self.flush = flush
        self.batch = max(batch, 1)
        self.delay = delay
        FileIO.raiseOpenFileLimit()
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }   // not moved by the clock

    /// Hands over `fd` (closed here once the file is finished). `complete` runs once the file is on the
    /// medium, after every file submitted before it for `destination`; what it throws fails `path` there.
    func submit(_ destination: Int, path: String, fd: Int32, complete: @escaping () throws -> Void) {
        let lane = lanes[destination]
        lane.cond.lock()
        while lane.items.count >= batch { lane.cond.wait() }
        lane.items.append(Item(path: path, fd: fd, since: Self.now(), complete: complete))
        if !lane.running {
            lane.running = true
            lane.closing = false
            let t = Thread { [self] in work(destination) }
            t.name = "replica.finish.\(destination)"
            t.qualityOfService = .userInitiated
            t.start()
        }
        lane.cond.broadcast()
        lane.cond.unlock()
    }

    private func work(_ d: Int) {
        let lane = lanes[d]
        while true {
            lane.cond.lock()
            while !lane.closing && lane.items.count < batch {
                if let first = lane.items.first {
                    let left = first.since + delay - Self.now()
                    if left <= 0 { break }
                    lane.cond.wait(until: Date(timeIntervalSinceNow: left))
                } else {
                    lane.cond.wait()
                }
            }
            if lane.items.isEmpty {                      // closing, nothing left
                lane.running = false
                lane.cond.broadcast()
                lane.cond.unlock()
                return
            }
            let group = Array(lane.items.prefix(batch))
            lane.items.removeFirst(group.count)
            lane.cond.broadcast()                        // room for the copy
            lane.cond.unlock()
            finish(group, on: d)
        }
    }

    private func finish(_ group: [Item], on d: Int) {
        var onMedium: [Item] = []
        for item in group {
            if !flush || fsync(item.fd) == 0 { onMedium.append(item) }
            else { fail(d, item, IOError(FileIO.errnoString())) }
        }
        // One flush to the medium per device, through its last file: it covers what was handed to that
        // drive before (a destination's subfolder can be another volume).
        if flush {
            var lastOn: [dev_t: Int32] = [:]
            var devOf: [Int32: dev_t] = [:]
            for item in onMedium {
                var st = stat()
                let dev = fstat(item.fd, &st) == 0 ? st.st_dev : 0
                lastOn[dev] = item.fd
                devOf[item.fd] = dev
            }
            var failed: [dev_t: Error] = [:]
            for (dev, fd) in lastOn {
                do { try FileIO.fullSync(fd) } catch { failed[dev] = error }
            }
            onMedium = onMedium.filter { item in
                guard let e = failed[devOf[item.fd] ?? 0] else { return true }
                fail(d, item, e)
                return false
            }
        }
        let done = Set(onMedium.map(\.fd))
        for item in group {
            defer { close(item.fd) }
            guard done.contains(item.fd) else { continue }
            do { try item.complete() } catch { fail(d, item, error) }
        }
    }

    private func fail(_ d: Int, _ item: Item, _ error: Error) {
        failures.with { $0.append(Failure(destination: d, path: item.path, detail: "could not finish the file: \(error)")) }
    }

    /// The failures since the last call.
    func takeFailures() -> [Failure] { failures.with { f in defer { f = [] }; return f } }

    /// Finishes every file submitted, then returns (the threads end; a later `submit` starts them again).
    func wait() {
        for lane in lanes {                              // every lane told first: they finish side by side
            lane.cond.lock(); lane.closing = true; lane.cond.broadcast(); lane.cond.unlock()
        }
        for lane in lanes {
            lane.cond.lock()
            while lane.running { lane.cond.wait() }
            lane.cond.unlock()
        }
    }
}
