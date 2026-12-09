import Foundation

/// Measures, before a batch, how fast each source reads and how fast each destination writes — with
/// one writer and with several — so OFFLOAD and COPY can run as many copies at once as the drives and
/// the network take (Paul, 2026-12-09: several drives to a NAS over 10 GbE, one at a time used a tenth
/// of the link). The figures feed `ParallelPlanner`.
public enum SpeedProbe {
    /// What a destination took: one stream, and `streams` streams at once.
    public struct WriteSpeed: Sendable, Equatable {
        public var single: Double
        public var parallel: Double
        public var streams: Int
        public init(single: Double, parallel: Double, streams: Int) {
            self.single = single; self.parallel = parallel; self.streams = streams
        }
        /// Several copies at once are not markedly slower than one, all together. A single spinning
        /// drive seeks between writers and loses speed: it keeps one copy at a time. A NAS that takes
        /// as much with four as with one takes several copies that each send less than that (Paul,
        /// 2026-12-09: 303 MB/s with one, 316 with four, drives reading 74–128 MB/s — 0.3.1 wrongly ran
        /// them one at a time).
        public var takesSeveral: Bool { parallel >= single * 0.85 }
        /// The most it takes, all writers together.
        public var capacity: Double { max(single, parallel) }
    }

    /// The hidden name of the probe's scratch files, removed as soon as they are measured (and, if
    /// AlphaReplica was stopped in the middle, at the next probe).
    public static let scratchPrefix = ".replica-speedtest-"

    // MARK: Devices

    /// What a volume shares its speed with: the whole disk for a local volume (two partitions, or two
    /// folders, of one drive read one after the other), the server for a share (its link is shared).
    public static func deviceKey(_ url: URL) -> String {
        var st = statfs()
        guard statfs(url.path, &st) == 0 else { return url.standardizedFileURL.path }
        let from = withUnsafeBytes(of: st.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return deviceKey(mountedFrom: from)
    }

    /// `/dev/disk6s2` → `disk6`; `//user@192.0.2.10/RAID` → `//192.0.2.10`; anything else as it is.
    public static func deviceKey(mountedFrom from: String) -> String {
        if from.hasPrefix("/dev/") {
            let name = from.dropFirst(5)
            guard name.hasPrefix("disk") else { return String(name) }
            let digits = name.dropFirst(4).prefix { $0.isNumber }
            return digits.isEmpty ? String(name) : "disk" + digits
        }
        if from.hasPrefix("//") {
            var host = from.dropFirst(2).prefix { $0 != "/" }
            if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
            return "//" + host.lowercased()
        }
        return from
    }

    // MARK: Reading

    /// Bytes per second read from `source`: its biggest files (or as many small ones as it takes),
    /// uncached, from a third of the way in, for about `seconds`. Nil when there is too little to read
    /// to say (a nearly empty source).
    public static func readSpeed(_ source: URL, seconds: Double = 2, maxBytes: UInt64 = 1 << 30) -> Double? {
        let files = largestFiles(in: source, limit: 24)
        guard !files.isEmpty else { return nil }
        let block = 8 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 4096)
        defer { buf.deallocate() }
        let start = Date()
        var total: UInt64 = 0
        outer: for (path, size) in files {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            _ = fcntl(fd, F_NOCACHE, 1)
            // Past the head of the file, which a scan may just have read (and the cache kept).
            var offset = size > UInt64(block) * 4 ? (size / 3) & ~UInt64(4095) : 0
            while offset < size {
                let n = pread(fd, buf, block, off_t(offset))
                if n <= 0 { break }
                total += UInt64(n); offset += UInt64(n)
                if total >= maxBytes || Date().timeIntervalSince(start) >= seconds { break outer }
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        guard total >= 32 << 20 else { return nil }
        return Double(total) / max(elapsed, 0.001)
    }

    /// Regular, visible files, biggest first (looking at no more than a few thousand entries).
    static func largestFiles(in root: URL, limit: Int) -> [(String, UInt64)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [(String, UInt64)] = []
        var seen = 0
        for case let u as URL in e {
            seen += 1
            if seen > 4000 { break }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let s = v.fileSize, s > 0 else { continue }
            found.append((u.path, UInt64(s)))
        }
        return Array(found.sorted { $0.1 > $1.1 }.prefix(limit))
    }

    // MARK: Writing

    /// Bytes per second written to `folder`'s volume, flushed to the medium: first one stream, then
    /// `streams` at once, about `seconds` each. The scratch files go at the root of the volume when it
    /// can be written (so nothing is left in a folder that will be archived), else in `folder`; they are
    /// removed straight away. Nil when nothing can be written there.
    public static func writeSpeed(_ folder: URL, streams: Int = 4, seconds: Double = 2.5,
                                  maxBytesPerStream: UInt64 = 1 << 30) -> WriteSpeed? {
        guard let dir = scratchFolder(for: folder) else { return nil }
        removeScratch(in: dir)
        // Leave room: never more than a tenth of the free space, all streams together.
        var cap = maxBytesPerStream
        if let free = VolumeSpace.query(dir)?.free { cap = min(cap, free / 10 / UInt64(max(streams, 1))) }
        guard cap >= 64 << 20 else { return nil }
        guard let one = write(dir, streams: 1, seconds: seconds, maxBytesPerStream: cap) else { return nil }
        let many = streams > 1 ? write(dir, streams: streams, seconds: seconds, maxBytesPerStream: cap) ?? one : one
        return WriteSpeed(single: one, parallel: many, streams: streams)
    }

    /// The root of `folder`'s volume when it can be written, else `folder`.
    static func scratchFolder(for folder: URL) -> URL? {
        let root = (try? folder.resourceValues(forKeys: [.volumeURLKey]))?.volume
        for d in [root, folder].compactMap({ $0 }) where access(d.path, W_OK) == 0 { return d }
        return nil
    }

    /// Scratch files a probe that was stopped left behind.
    static func removeScratch(in dir: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for n in names where n.hasPrefix(scratchPrefix) { unlink(dir.appendingPathComponent(n).path) }
    }

    private static func write(_ dir: URL, streams: Int, seconds: Double, maxBytesPerStream: UInt64) -> Double? {
        let block = 8 << 20
        // Random bytes: a NAS that compresses or deduplicates would make zeros look fast.
        let buf = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 4096)
        defer { buf.deallocate() }
        arc4random_buf(buf, block)
        let shared = UnsafeRawPointer(buf)
        let written = Locked([UInt64](repeating: 0, count: streams))
        let failed = Locked(false)
        let start = Date()
        DispatchQueue.concurrentPerform(iterations: streams) { i in
            let path = dir.appendingPathComponent(scratchPrefix + UUID().uuidString).path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { failed.with { $0 = true }; return }
            defer { close(fd); unlink(path) }
            _ = fcntl(fd, F_NOCACHE, 1)
            var n: UInt64 = 0
            while n < maxBytesPerStream && Date().timeIntervalSince(start) < seconds {
                let w = Foundation.write(fd, shared, block)
                if w <= 0 { failed.with { $0 = true }; return }
                n += UInt64(w)
            }
            // On the medium, not in a cache: what a copy waits for too.
            if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
            written.with { $0[i] = n }
        }
        let elapsed = Date().timeIntervalSince(start)
        let total = written.get.reduce(0, +)
        guard !failed.get, total > 0 else { return nil }
        return Double(total) / max(elapsed, 0.001)
    }
}
