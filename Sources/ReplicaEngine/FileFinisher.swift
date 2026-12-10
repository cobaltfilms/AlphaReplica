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
///
/// A step that fails (flush, rename) is tried again as `DestinationRetry` says, the file opened afresh
/// by `partial`, its name while it is written: a share whose server dropped the session a moment.
///
/// What giving a file its name and dates costs is measured: it should take milliseconds whatever the
/// file's size. When it takes most of a second, file after file, the whole copy is held to that pace
/// (measured 2026-12-10: 1.9 s per DPX frame into a folder of 20 000 on a share, because a Finder
/// window showed that folder and listed it again at every file). `takeSlow` reports it, once per
/// destination.
final class FileFinisher: @unchecked Sendable {
    struct Failure { let destination: Int; let path: String; let detail: String }
    struct Slow { let destination: Int; let seconds: Double; let files: Int }

    private final class Item {
        let path: String
        /// The file as it is named while it is written, to open it again after a failed flush.
        let partial: String?
        var fd: Int32
        let since: TimeInterval
        /// Renames and dates the file, once it is on the medium. May run again after it failed.
        let complete: () throws -> Void
        init(path: String, partial: String?, fd: Int32, since: TimeInterval, complete: @escaping () throws -> Void) {
            self.path = path; self.partial = partial; self.fd = fd; self.since = since; self.complete = complete
        }
    }

    /// One destination's files and its thread.
    private final class Lane {
        let cond = NSCondition()
        var items: [Item] = []
        var closing = false
        var running = false
        /// Touched by the lane's thread only: what the last files took to be named and dated.
        var recent: [Double] = []
        var slowReported = false
    }

    private let lanes: [Lane]
    private let flush: Bool
    private let batch: Int
    private let delay: TimeInterval
    private let failures = Locked([Failure]())
    private let slow = Locked([Slow]())
    private let retry: DestinationRetry
    private let attempt: ((_ step: DestinationStep, _ path: String, _ destination: Int, _ attempt: Int) throws -> Void)?
    private let slowSeconds: Double
    private let slowFiles: Int

    /// `flush`: put each file on the medium before its final name (else only rename it, in order).
    /// `attempt`: called before every attempt at a step (tests make one fail).
    init(destinations: Int, flush: Bool = true, batch: Int = 16, delay: TimeInterval = 0.5,
         retry: DestinationRetry = DestinationRetry(attempts: 1, pause: 0),
         slowSeconds: Double = 0.75, slowFiles: Int = 12,
         attempt: ((_ step: DestinationStep, _ path: String, _ destination: Int, _ attempt: Int) throws -> Void)? = nil) {
        lanes = (0..<destinations).map { _ in Lane() }
        self.flush = flush
        self.batch = max(batch, 1)
        self.delay = delay
        self.retry = retry
        self.attempt = attempt
        self.slowSeconds = slowSeconds
        self.slowFiles = max(slowFiles, 1)
        FileIO.raiseOpenFileLimit()
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }   // not moved by the clock

    /// Hands over `fd` (closed here once the file is finished). `complete` runs once the file is on the
    /// medium, after every file submitted before it for `destination`; what it throws fails `path` there.
    func submit(_ destination: Int, path: String, partial: String? = nil, fd: Int32, complete: @escaping () throws -> Void) {
        let lane = lanes[destination]
        lane.cond.lock()
        while lane.items.count >= batch { lane.cond.wait() }
        lane.items.append(Item(path: path, partial: partial, fd: fd, since: Self.now(), complete: complete))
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

    /// One step on `item`'s descriptor, tried again with the file opened afresh when it fails.
    private func onDescriptor(_ d: Int, _ item: Item, _ what: String, _ body: (Int32) throws -> Void) throws {
        try retry.run(d, "\(what) \(item.path)") { n in
            if n > 1, let partial = item.partial {
                let fresh = try FileIO.reopenWrite(partial)
                close(item.fd)
                item.fd = fresh
            }
            try attempt?(.flush, item.path, d, n)
            try body(item.fd)
        }
    }

    private func finish(_ group: [Item], on d: Int) {
        var onMedium: [Item] = []
        for item in group {
            guard flush else { onMedium.append(item); continue }
            do {
                try onDescriptor(d, item, "flushing") { fd in
                    if fsync(fd) != 0 { let e = errno; throw IOError(FileIO.errnoString(e), code: e) }
                }
                onMedium.append(item)
            } catch { fail(d, item, error) }
        }
        // One flush to the medium per device, through its last file: it covers what was handed to that
        // drive before (a destination's subfolder can be another volume).
        if flush {
            var lastOn: [dev_t: Item] = [:]
            var devOf: [ObjectIdentifier: dev_t] = [:]
            for item in onMedium {
                var st = stat()
                let dev = fstat(item.fd, &st) == 0 ? st.st_dev : 0
                lastOn[dev] = item
                devOf[ObjectIdentifier(item)] = dev
            }
            var failed: [dev_t: Error] = [:]
            for (dev, item) in lastOn {
                do { try onDescriptor(d, item, "flushing to the medium through") { try FileIO.fullSync($0) } } catch { failed[dev] = error }
            }
            onMedium = onMedium.filter { item in
                guard let e = failed[devOf[ObjectIdentifier(item)] ?? 0] else { return true }
                fail(d, item, e)
                return false
            }
        }
        let done = Set(onMedium.map { ObjectIdentifier($0) })
        let lane = lanes[d]
        for item in group {
            defer { close(item.fd) }
            guard done.contains(ObjectIdentifier(item)) else { continue }
            let started = Self.now()
            do {
                try retry.run(d, "finishing \(item.path)") { n in
                    try attempt?(.finish, item.path, d, n)
                    try item.complete()
                }
                lane.recent.append(Self.now() - started)
                if lane.recent.count > slowFiles { lane.recent.removeFirst(lane.recent.count - slowFiles) }
            } catch { fail(d, item, error) }
        }
        if !lane.slowReported, lane.recent.count >= slowFiles {
            let mean = lane.recent.reduce(0, +) / Double(lane.recent.count)
            if mean >= slowSeconds {
                lane.slowReported = true
                slow.with { $0.append(Slow(destination: d, seconds: mean, files: lane.recent.count)) }
            }
        }
    }

    private func fail(_ d: Int, _ item: Item, _ error: Error) {
        failures.with { $0.append(Failure(destination: d, path: item.path, detail: "could not finish the file: \(error)")) }
    }

    /// The failures since the last call.
    func takeFailures() -> [Failure] { failures.with { f in defer { f = [] }; return f } }

    /// The destinations found slow at naming and dating files since the last call (each once).
    func takeSlow() -> [Slow] { slow.with { f in defer { f = [] }; return f } }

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
