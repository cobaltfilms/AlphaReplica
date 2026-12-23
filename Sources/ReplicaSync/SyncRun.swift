import Foundation
import ReplicaEngine

public struct SyncError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Two folders compared, and a plan carried out. Comparing reads and never writes.
public final class SyncRun: @unchecked Sendable {
    public let a: URL
    public let b: URL
    private let devices: [SyncSide: dev_t]
    private let lock = NSLock()
    private var stopped = false

    public init(a: URL, b: URL) throws {
        self.a = a.resolvingSymlinksInPath().standardizedFileURL
        self.b = b.resolvingSymlinksInPath().standardizedFileURL
        var devices: [SyncSide: dev_t] = [:]
        var ids: [ino_t] = []
        for (side, url) in [(SyncSide.a, self.a), (.b, self.b)] {
            var st = stat()
            guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw SyncError("\(url.path) is not there, or is not a folder.") }
            // A leftover folder where a volume is usually mounted: everything would look missing.
            var root = stat()
            if url.path.hasPrefix("/Volumes/"), stat("/Volumes", &root) == 0, root.st_dev == st.st_dev {
                throw SyncError("\(url.path): no volume is mounted there.")
            }
            devices[side] = st.st_dev
            ids.append(st.st_ino)
        }
        self.devices = devices
        if devices[.a] == devices[.b], ids[0] == ids[1] { throw SyncError("The two folders are the same one.") }
        let pa = PathCollisions.key(self.a.path, caseInsensitive: true) + "/", pb = PathCollisions.key(self.b.path, caseInsensitive: true) + "/"
        if pa.hasPrefix(pb) || pb.hasPrefix(pa) { throw SyncError("One folder is inside the other.") }
    }

    public func url(_ side: SyncSide) -> URL { side == .a ? a : b }
    /// Whether `url` is on one of the two sides (a report must not be written there).
    public func contains(_ url: URL) -> Bool {
        let p = PathCollisions.key(url.resolvingSymlinksInPath().standardizedFileURL.path, caseInsensitive: true) + "/"
        return [a, b].contains { p.hasPrefix(PathCollisions.key($0.path, caseInsensitive: true) + "/") }
    }

    public func cancel() { lock.withLock { stopped = true } }
    public var isCancelled: Bool { lock.withLock { stopped } }

    /// - Parameter fullRead: whole files are read to tell whether they are the same, not pieces.
    public func plan(_ options: SyncOptions = SyncOptions(), ignore: [String] = [], fullRead: Bool = false) throws -> SyncPlan {
        // Both sides at once: they are two volumes.
        var trees: [Result<SyncTree, Error>?] = [nil, nil]
        let box = NSLock()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let r = Result { try SyncTree.scan(i == 0 ? a : b, ignore: ignore) }
            box.withLock { trees[i] = r }
        }
        let ta = try trees[0]!.get(), tb = try trees[1]!.get()
        if isCancelled { throw CopyError.cancelled }
        let full = fullRead || options.checkSame
        let plan = SyncPlan.make(a: ta, b: tb, options: options) { [self] side, f in
            isCancelled ? nil : try? SyncDigest.of(url(side).appendingPathComponent(f.disk), size: f.size, full: full)
        }
        if isCancelled { throw CopyError.cancelled }
        return plan
    }

    public struct Failure: Sendable { public let side: SyncSide; public let path: String; public let detail: String }
    public struct Outcome: Sendable {
        public var moved = 0
        public var copied = 0
        public var bytes: UInt64 = 0
        public var failures: [Failure] = []
        public var stopped = false
    }

    private func ready(_ side: SyncSide) throws {
        var st = stat()
        guard stat(url(side).path, &st) == 0, st.st_dev == devices[side] else { throw SyncError("\(url(side).path) is no longer mounted") }
    }

    /// Renames, then copies `parallel` files at a time. Never replaces nor deletes a file. A file that
    /// fails is reported and the others go on.
    public func apply(_ plan: SyncPlan, parallel: Int = 4, retryPause: Double = 2,
                      progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> Outcome {
        for side in [SyncSide.a, .b] {
            let need = plan.bytes(from: side.other)
            if need > 0, let free = VolumeSpace.query(url(side))?.free, free < need {
                throw SyncError("\(url(side).path) needs \(ByteCount.format(need)) and has \(ByteCount.format(free)) free. Nothing was done.")
            }
        }
        var out = Outcome()
        let fm = FileManager.default
        for m in plan.moves {
            if isCancelled { out.stopped = true; return out }
            let root = url(m.side), from = root.appendingPathComponent(m.file.disk), to = root.appendingPathComponent(m.to)
            do {
                try ready(m.side)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try VerifiedFileCopy.renameExclusive(from, to)
                out.moved += 1
                // The folders this emptied; `rmdir` refuses any that still holds something.
                var up = SyncPath.parent(m.file.disk)
                while !up.isEmpty, rmdir(root.appendingPathComponent(up).path) == 0 { up = SyncPath.parent(up) }
            } catch { out.failures.append(Failure(side: m.side, path: m.file.path, detail: "not renamed: \(error)")) }
        }
        let next = Counter(), box = NSLock()
        var bytes: Int64 = 0, files = 0, failures: [Failure] = [], copied: UInt64 = 0
        DispatchQueue.concurrentPerform(iterations: min(max(1, parallel), max(1, plan.copies.count))) { _ in
            while !isCancelled, let k = next.take(below: plan.copies.count) {
                let c = plan.copies[k], side = c.from.other
                do {
                    try VerifiedFileCopy.copy(from: url(c.from).appendingPathComponent(c.file.disk), to: url(side).appendingPathComponent(c.to),
                                              size: c.file.size, modified: c.file.modified, pause: retryPause,
                                              ready: { try ready(side) },
                                              progress: { n in box.withLock { bytes += Int64(n); progress(bytes, files) } },
                                              cancelled: { self.isCancelled })
                    box.withLock { files += 1; copied += c.file.size; progress(bytes, files) }
                } catch {
                    if isCancelled { return }
                    box.withLock { failures.append(Failure(side: c.from, path: c.file.path, detail: "not copied: \(error)")) }
                }
            }
        }
        out.copied = files; out.bytes = copied; out.failures += failures.sorted { $0.path < $1.path }
        out.stopped = isCancelled
        return out
    }
}
