import Foundation

/// Reads the next files of a copy ahead, several at once, while the current one is written.
///
/// A network share answers every file after a round trip, so files read one after the other come
/// slowly even when the share is fast: on the archive Mac's NAS, 30 MB camera files came at 277 MB/s
/// one by one, 362 MB/s two at once and 715 MB/s four at once (a single big file: 800 MB/s). A tape
/// written from such a folder was starved at 169 MB/s. The copy still writes one file after the other,
/// in order (a tape must), but the files it needs next are already in memory.
///
/// Only files up to `maxFile` bytes are read ahead (a big one streams fast on its own), within `budget`
/// bytes held at once. A file read ahead goes through the same `SourceReads` (retries, health); if
/// anything goes wrong with it, or it changed size, the copy reads it itself as before. Nothing here
/// decides what is copied: a file the copy skips is simply dropped.
final class FilePrefetcher: @unchecked Sendable {
    /// A whole file in memory. Its memory returns to the budget when the last reference goes.
    final class Loaded {
        let ptr: UnsafeMutableRawPointer
        let count: Int
        private let release: (Int) -> Void
        init(ptr: UnsafeMutableRawPointer, count: Int, release: @escaping (Int) -> Void) {
            self.ptr = ptr; self.count = count; self.release = release
        }
        deinit { ptr.deallocate(); release(count) }
    }

    private enum Slot { case loading, loaded(Loaded), failed }

    private let root: URL
    /// A merged job: the folder a file is read from when it is not `root`.
    private let rootOf: [String: URL]
    private let files: [(path: String, size: UInt64)]
    private let index: [String: Int]
    private let reads: SourceReads
    private let chunk: Int
    private let budget: Int
    private let cond = NSCondition()
    private var next = 0            // the next file a worker starts reading
    private var cursor = 0          // the file the copy is at: anything before it is no longer wanted
    private var held = 0            // bytes allocated for files read ahead
    private var slots: [Int: Slot] = [:]
    private var stopped = false
    /// The copy reads a file itself (too big to read ahead): a single reader waits meanwhile, so a card
    /// or a drive is never read in two places at once.
    private var copyReads = false
    private let yields: Bool

    /// `files`: in the order the copy visits them, only those it is expected to read.
    init(root: URL, rootOf: [String: URL] = [:], files: [(path: String, size: UInt64)], reads: SourceReads, workers: Int,
         budget: Int, maxFile: Int, chunk: Int) {
        self.root = root
        self.rootOf = rootOf
        self.files = files.filter { $0.size > 0 && $0.size <= UInt64(maxFile) }
        var ix: [String: Int] = [:]
        for (i, f) in self.files.enumerated() { ix[f.path] = i }
        self.index = ix
        self.reads = reads
        self.chunk = max(chunk, 1 << 20)
        self.yields = workers <= 1
        self.budget = max(budget, maxFile)
        guard !self.files.isEmpty else { return }
        for w in 0..<max(workers, 1) {
            let t = Thread { [self] in work() }
            t.name = "replica.prefetch.\(w)"
            t.qualityOfService = .userInitiated
            t.start()
        }
    }

    /// The file, if it was read ahead (waits while it is being read); nil: the copy reads it itself.
    /// Files before it that were never taken are dropped.
    func take(_ path: String) -> Loaded? {
        var dropped: [Slot] = []                         // released after the lock: a release takes it again
        var result: Loaded?
        cond.lock()
        if let i = index[path] {
            cursor = max(cursor, i)
            for k in Array(slots.keys) where k < i { if let s = slots.removeValue(forKey: k) { dropped.append(s) } }
            if i >= next {                               // not started: the workers skip it
                next = i + 1
            } else {
                wait: while !stopped {
                    switch slots[i] {
                    case .loading?: cond.wait()
                    case .loaded(let l)?: result = l; break wait
                    case .failed?, nil: break wait
                    }
                }
                slots[i] = nil
                cursor = i + 1
            }
            cond.broadcast()
        }
        cond.unlock()
        dropped.removeAll()
        return result
    }

    /// The copy starts (`true`) or ends reading a file itself: a single reader waits meanwhile.
    func copyReading(_ on: Bool) {
        guard yields else { return }
        cond.lock(); copyReads = on; cond.broadcast(); cond.unlock()
    }

    /// Ends the workers; files read ahead and not taken are dropped.
    func stop() {
        cond.lock()
        stopped = true
        var dropped = slots
        slots.removeAll()
        cond.broadcast()
        cond.unlock()
        dropped.removeAll()
    }

    private func work() {
        while true {
            cond.lock()
            var pick: Int?
            while !stopped {
                if copyReads { cond.wait(); continue }
                if next < cursor { next = cursor }
                guard next < files.count else { break }
                let size = Int(files[next].size)
                // Within the budget; always at least one file in hand, or nothing would move.
                if held == 0 || held + size <= budget { pick = next; break }
                cond.wait()
            }
            guard let i = pick, !stopped else { cond.unlock(); return }
            next = i + 1
            held += Int(files[i].size)
            slots[i] = .loading
            cond.unlock()

            var loaded = load(i)
            let failed = loaded == nil

            cond.lock()
            if stopped || i < cursor || slots[i] == nil {
                slots[i] = nil                           // passed already: dropped once the lock is let go
            } else {
                slots[i] = loaded.map { .loaded($0) } ?? .failed
                loaded = nil                             // the slot holds it now
            }
            if failed { held -= Int(files[i].size) }
            cond.broadcast()
            cond.unlock()
            loaded = nil                                 // a release takes the lock: only once it is let go
        }
    }

    private func give(_ n: Int) {
        cond.lock(); held -= n; cond.broadcast(); cond.unlock()
    }

    private func load(_ i: Int) -> Loaded? {
        let f = files[i]
        let size = Int(f.size)
        guard let fd = try? FileIO.openRead((rootOf[f.path] ?? root).appendingPathComponent(f.path).path) else { return nil }
        defer { close(fd) }
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: size + 1, alignment: 16384)
        var off = 0
        do {
            while off < size {
                if isStopped { ptr.deallocate(); return nil }
                let n = try reads.read(fd, path: f.path, ptr + off, min(chunk, size - off), UInt64(off))
                if n == 0 { break }
                off += n
            }
            // A file that changed size since the scan is left to the copy, which reports it.
            let more = off == size ? try reads.read(fd, path: f.path, ptr + size, 1, UInt64(size)) : 0
            if off != size || more != 0 {
                ptr.deallocate(); return nil
            }
        } catch {
            ptr.deallocate(); return nil
        }
        return Loaded(ptr: ptr, count: size) { [weak self] n in self?.give(n) }
    }

    private var isStopped: Bool { cond.lock(); defer { cond.unlock() }; return stopped }
}
