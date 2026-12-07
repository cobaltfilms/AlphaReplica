import Foundation
import ReplicaHash

/// What a mounted tape holds: its file list read from the LTFS index (names, sizes, dates; no file
/// is read), and, when asked, every file read for its xxh64 and xxh128.
///
/// One implementation for the two uses: a write session reads the list of a non-blank tape the
/// catalogue does not know before appending to it, and an `index` job (`docs/bridge.md` § 7b) lists
/// a tape, hashes it if asked, and records it in the catalogue.
public final class TapeIndexer {
    public enum Phase: String, Sendable { case indexing, hashing }

    public struct Progress: Sendable {
        public var phase: Phase
        /// Files listed (indexing) or hashed (hashing).
        public var filesDone: Int
        public var filesTotal: Int
        /// Bytes hashed so far and to hash (hashing only).
        public var bytesDone: UInt64
        public var bytesTotal: UInt64
        public var currentFile: String?
    }

    public struct Result: Sendable {
        public var tape: String
        public var files: Int
        public var bytes: UInt64
        /// Files read and hashed by this run.
        public var hashed: Int
        public var rows: [TapeCatalog.FileRow]
    }

    public let root: URL
    public let tape: String
    private let lock = NSLock()
    private var stopped = false

    public init(root: URL, tape: String) { self.root = root; self.tape = tape }

    public func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// The tape's files as catalogue rows, sorted by path. Hidden files and AlphaReplica's own folder
    /// (the tape's index) are left out; links are neither followed nor listed. Hashes come from the
    /// tape's own index (`AlphaReplica/<TAPE>.jsonl`) when it lists the file with the same size.
    public func list(progress: (Progress) -> Void = { _ in }) throws -> [TapeCatalog.FileRow] {
        let known = Self.ownIndex(root: root, tape: tape)
        let base = root.standardizedFileURL.path
        var rows: [TapeCatalog.FileRow] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let e = FileManager.default.enumerator(at: URL(fileURLWithPath: base, isDirectory: true), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var last = Date.distantPast
        while let u = e?.nextObject() as? URL {
            if isCancelled { throw CancellationError() }
            let path = u.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let rel = String(path.dropFirst(base.count + 1))
            if rel == "AlphaReplica" { e?.skipDescendants(); continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let size = UInt64(max(0, v.fileSize ?? 0))
            let k = known[rel].flatMap { $0.size == size ? $0 : nil }
            rows.append(TapeCatalog.FileRow(tape: tape, path: rel, size: size, modified: v.contentModificationDate.map(Self.toSecond),
                                            xxh64: k?.xxh64, xxh128: k?.xxh128))
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(phase: .indexing, filesDone: rows.count, filesTotal: 0, bytesDone: 0, bytesTotal: 0, currentFile: rel))
            }
        }
        progress(Progress(phase: .indexing, filesDone: rows.count, filesTotal: rows.count, bytesDone: 0, bytesTotal: 0, currentFile: nil))
        return rows.sorted { $0.path < $1.path }
    }

    /// Reads every file of `rows` and sets its xxh64 and xxh128, in the order the files lie on the
    /// tape when LTFS says (`ltfs.startblock`), else by path. Returns how many were hashed; on a
    /// cancel, the rows hashed so far keep their hashes and the error is thrown.
    @discardableResult
    public func hash(_ rows: inout [TapeCatalog.FileRow], progress: (Progress) -> Void = { _ in }) throws -> Int {
        let order = rows.indices.sorted { a, b in
            let sa = startBlock(rows[a].path), sb = startBlock(rows[b].path)
            if let sa, let sb, sa != sb { return sa < sb }
            return rows[a].path < rows[b].path
        }
        let total = rows.reduce(UInt64(0)) { $0 + $1.size }, count = rows.count
        final class Counter { var done: UInt64 = 0, files = 0, last = Date.distantPast }
        let c = Counter()
        try withoutActuallyEscaping(progress) { progress in
            for i in order {
                if isCancelled { throw CancellationError() }
                let rel = rows[i].path
                let h = try FileHasher.hash(url: root.appendingPathComponent(rel), algorithms: [.xxh64, .xxh128],
                                            progress: { n in
                                                c.done += UInt64(n)
                                                if Date().timeIntervalSince(c.last) >= 0.5 {
                                                    c.last = Date()
                                                    progress(Progress(phase: .hashing, filesDone: c.files, filesTotal: count, bytesDone: c.done, bytesTotal: total, currentFile: rel))
                                                }
                                            },
                                            shouldContinue: { [weak self] in !(self?.isCancelled ?? true) })
                rows[i].xxh64 = h[.xxh64]
                rows[i].xxh128 = h[.xxh128]
                c.files += 1
            }
        }
        progress(Progress(phase: .hashing, filesDone: c.files, filesTotal: count, bytesDone: c.done, bytesTotal: total, currentFile: nil))
        return c.files
    }

    /// An index job's work once the tape is mounted read-only: list it, hash it when asked, and record
    /// it in `catalog` as indexed by AlphaReplica (`TapeCatalog.recordIndex`). A cancel during the
    /// hashing still records the list, with the hashes read so far.
    public func run(hash: Bool, catalog: TapeCatalog?, generation: Int? = nil,
                    progress: (Progress) -> Void = { _ in }) throws -> Result {
        var rows = try list(progress: progress)
        var hashed = 0
        var stop: Error?
        if hash {
            // Hashes from the tape's own index are not proof of what is on it now: read every file.
            for i in rows.indices { rows[i].xxh64 = nil; rows[i].xxh128 = nil }
            do { hashed = try self.hash(&rows, progress: progress) }
            catch { stop = error; hashed = rows.filter { $0.xxh128 != nil }.count }
        }
        let gen = generation ?? TapeName.generation(tape)
        try catalog?.recordIndex(tape, rows: rows, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0)
        if let stop { throw stop }
        return Result(tape: tape, files: rows.count, bytes: rows.reduce(0) { $0 + $1.size }, hashed: hashed, rows: rows)
    }

    /// The list alone (a session before appending).
    public static func list(root: URL, tape: String) throws -> [TapeCatalog.FileRow] {
        try TapeIndexer(root: root, tape: tape).list()
    }

    func startBlock(_ rel: String) -> Int? {
        LTFSDriver.attribute(root.appendingPathComponent(rel), "ltfs.startblock").flatMap { Int($0) }
    }

    static func toSecond(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down)) }

    /// The tape's own JSONL index, by path; empty when the tape has none or it cannot be read.
    static func ownIndex(root: URL, tape: String) -> [String: TapeCatalog.FileRow] {
        let u = root.appendingPathComponent("AlphaReplica", isDirectory: true).appendingPathComponent("\(TapeName.safeFileName(tape)).jsonl")
        guard let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { return [:] }
        var out: [String: TapeCatalog.FileRow] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let path = o["path"] as? String, let size = (o["size"] as? NSNumber)?.uint64Value else { continue }
            func hex(_ k: String, _ n: Int) -> String? {
                (o[k] as? String).flatMap { $0.count == n && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
            }
            out[path] = TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: hex("xxh64", 16), xxh128: hex("xxh128", 32))
        }
        return out
    }
}
