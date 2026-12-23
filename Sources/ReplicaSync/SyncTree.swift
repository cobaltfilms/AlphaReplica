import Foundation
import ReplicaHash
import ReplicaMHL
import ReplicaEngine

public enum SyncSide: String, Sendable, Codable { case a, b; public var other: SyncSide { self == .a ? .b : .a } }

public struct SyncFile: Sendable, Equatable {
    /// Relative path in Unicode NFC, to compare. `disk` is the path as the volume spells it.
    public var path: String
    public var disk: String
    public var size: UInt64
    public var modified: Date?
    public init(path: String, size: UInt64, modified: Date? = nil) {
        self.path = path.precomposedStringWithCanonicalMapping; disk = path; self.size = size; self.modified = modified
    }
}

/// What one side holds.
public struct SyncTree: Sendable {
    public private(set) var files: [SyncFile]
    /// Folders by `PathCollisions.key` → the path as the volume spells it.
    public private(set) var folders: [String: String] = ["": ""]
    /// Files and folders that are there but not looked at (left out, links), by key: what is at the
    /// same place on the other side is not "missing here".
    public var leftOut: Set<String> = []
    /// The volume takes two names that differ only by invisible characters for one (`SyncPath.seen`).
    public var ignoresInvisible = false
    /// What makes a place of its own on this volume.
    func key(_ path: String) -> String { ignoresInvisible ? SyncPath.seen(path) : SyncPath.key(path) }
    func isLeftOut(_ path: String) -> Bool {
        guard !leftOut.isEmpty else { return false }
        var k = SyncPath.key(path)
        while !k.isEmpty { if leftOut.contains(k) { return true }; k = SyncPath.parent(k) }
        return false
    }

    public init(files: [SyncFile], folders: [String] = []) {
        self.files = files
        for f in folders { add(folder: f) }
        for f in files { add(folder: SyncPath.parent(f.disk)) }
    }

    private mutating func add(folder: String) {
        var f = folder
        while !f.isEmpty, folders[SyncPath.key(f)] == nil { folders[SyncPath.key(f)] = f; f = SyncPath.parent(f) }
    }

    /// `path` with the part that exists here spelled as it is here.
    func spelled(_ path: String) -> String {
        if let known = folders[SyncPath.key(path)] { return known }
        return SyncPath.join(spelled(SyncPath.parent(path)), SyncPath.name(path))
    }

    /// The tree once `moves` (file index → new path) are done; folders they empty are gone.
    func moving(_ moves: [Int: String]) -> SyncTree {
        var out = files
        for (i, to) in moves { out[i].path = to.precomposedStringWithCanonicalMapping; out[i].disk = to }
        func holding(_ list: [SyncFile]) -> Set<String> {
            var s = Set<String>()
            for f in list {
                var p = SyncPath.parent(f.path)
                while !p.isEmpty, s.insert(SyncPath.key(p)).inserted { p = SyncPath.parent(p) }
            }
            return s
        }
        let before = holding(files), after = holding(out)
        let kept = folders.filter { !before.contains($0.key) || after.contains($0.key) }
        var tree = SyncTree(files: out, folders: Array(kept.values))
        tree.leftOut = leftOut; tree.ignoresInvisible = ignoresInvisible
        return tree
    }

    /// Reads a folder's names, sizes and dates. A folder that cannot be read stops it: what it holds
    /// would look missing.
    public static func scan(_ root: URL, ignore: [String] = []) throws -> SyncTree { try scan(root, SyncFilter(leaveOut: ignore)) }

    /// macOS listing several folders of a share at once slows to a crawl after some hundreds of them (measured on
    /// SMB: 9 folders a second with eight at once, a steady 105 one by one). One at a time, for the whole app.
    private static let networkListing = NSLock()

    /// Several folders are looked at together, but those of a network volume are listed one by one: only
    /// questions about files already known are asked there several at a time.
    /// - Parameters:
    ///   - memory: what a network volume held last time; not used for a disk of this Mac, listed in no time.
    ///   - listed: the files found so far, and the folder just listed; from several threads.
    public static func scan(_ root: URL, _ filter: SyncFilter, now: Date = Date(), atOnce: Int? = nil, oneByOne: Bool? = nil, memory: SyncMemory? = nil,
                            cancelled: @escaping @Sendable () -> Bool = { false }, listed: (@Sendable (_ files: Int, _ folder: String) -> Void)? = nil) throws -> SyncTree {
        // `ascmhl/` folders are files like others here (a sealed folder goes with its history).
        let patterns = MHLIgnore([".DS_Store", "Icon\r", SyncArchive.folderName] + MHLIgnore.volumeNoise + filter.leaveOut)
        let more = filter.needsMore, moreKeys: Set<URLResourceKey> = more ? [.tagNamesKey, .isUserImmutableKey, .isHiddenKey] : []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]

        /// Everything in a folder, asked from the volume.
        let gate = oneByOne ?? !isLocal(root) ? networkListing : nil
        let list: @Sendable (URL) throws -> [(SyncMemory.Item, URL)] = { dir in
            gate?.lock(); defer { gate?.unlock() }
            if cancelled() { throw CopyError.cancelled }
            return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys.union(moreKeys)), options: []).map { url in
                let v = try url.resourceValues(forKeys: keys)
                let kind: SyncMemory.Kind = v.isSymbolicLink == true ? .other : v.isDirectory == true ? .folder : v.isRegularFile == true ? .file : .other
                return (SyncMemory.Item(name: url.lastPathComponent, kind: kind, size: UInt64(max(0, v.fileSize ?? 0)),
                                        modified: v.contentModificationDate?.timeIntervalSince1970 ?? 0, created: v.creationDate?.timeIntervalSince1970 ?? 0), url)
            }
        }
        /// The same from what is known, each file asked about; nil when it no longer holds.
        let recall: @Sendable (URL, String, [SyncMemory.Item]) -> [(SyncMemory.Item, URL)]? = { dir, rel, items in
            var out: [(SyncMemory.Item, URL)] = []
            for i in items {
                let url = dir.appendingPathComponent(i.name, isDirectory: i.kind == .folder)
                guard i.kind == .file, !patterns.isIgnored(relativePath: SyncPath.join(rel, i.name), isDirectory: false) else { out.append((i, url)); continue }
                if cancelled() { return nil }
                guard let now = SyncMemory.Item.ask(dir.path + "/" + i.name, name: i.name), now.kind == .file else { return nil }
                out.append((now, url))
            }
            return out
        }
        let look: @Sendable (String) throws -> Listing.Folder = { rel in
            let dir = rel.isEmpty ? root : root.appendingPathComponent(rel, isDirectory: true)
            var found = Listing.Folder(), items: [(SyncMemory.Item, URL)]
            if let memory {
                let date = SyncMemory.date(of: dir.path)
                if let known = memory.items(rel, date: date), let still = recall(dir, rel, known) {
                    items = still
                    memory.learn(rel, date: date, items: items.map(\.0), listed: false)
                } else {
                    if cancelled() { throw CopyError.cancelled }
                    items = try list(dir)
                    memory.learn(rel, date: date, items: items.map(\.0), listed: true)
                }
            } else { items = try list(dir) }

            for (i, url) in items.sorted(by: { $0.0.name < $1.0.name }) {
                let path = SyncPath.join(rel, i.name)
                if i.kind == .other || patterns.isIgnored(relativePath: path, isDirectory: i.kind == .folder) {
                    found.out.append(SyncPath.key(path)); continue
                }
                if i.kind == .folder { found.items.append(.folder(path)); continue }
                let modified = Date(timeIntervalSince1970: i.modified)
                if !filter.rules.isEmpty {
                    var f = SyncFilter.Facts(path: path, size: i.size, modified: modified, created: Date(timeIntervalSince1970: i.created), now: now)
                    if more {
                        let v = try url.resourceValues(forKeys: moreKeys)
                        var st = stat()
                        f.permissions = lstat(url.path, &st) == 0 ? Int(st.st_mode) : 0
                        f.tags = v.tagNames ?? []; f.locked = v.isUserImmutable == true; f.hidden = v.isHidden == true
                    }
                    guard filter.rules.accepts(f) else { found.out.append(SyncPath.key(path)); continue }
                }
                found.items.append(.file(SyncFile(path: path, size: i.size, modified: modified)))
            }
            return found
        }

        let listing = Listing(), done = DispatchGroup()
        for _ in 0..<max(1, atOnce ?? (isLocal(root) ? 4 : 8)) {
            done.enter()
            // Threads of their own: they mostly wait, and would hold up the shared ones.
            let t = Thread {
                defer { done.leave() }
                while let folder = listing.next() {
                    autoreleasepool {
                        do {
                            if cancelled() { throw CopyError.cancelled }
                            let f = try look(folder)
                            let n = listing.add(folder, f)
                            listed?(n, folder)
                        } catch { listing.fail(error) }
                    }
                }
            }
            t.qualityOfService = .userInitiated
            t.start()
        }
        done.wait()
        let folders: [PathBytes: Listing.Folder]
        do { folders = try listing.result(); memory?.finish(whole: true) } catch { memory?.finish(whole: false); throw error }

        // In the order one walk would give, whichever answered first.
        var files: [SyncFile] = [], names: [String] = [], out: Set<String> = []
        func walk(_ folder: String) {
            guard let f = folders[PathBytes(folder)] else { return }
            out.formUnion(f.out)
            for x in f.items {
                switch x {
                case .file(let f): files.append(f)
                case .folder(let p): names.append(p); walk(p)
                }
            }
        }
        walk("")
        var tree = SyncTree(files: files, folders: names)
        tree.leftOut = out; tree.ignoresInvisible = isHFS(root)
        return tree
    }

    /// Mac OS Extended, unless it tells upper from lower case: that one compares names exactly.
    static func isHFS(_ url: URL) -> Bool {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return false }
        let type = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "hfs" && (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames != true
    }

    static func isLocal(_ url: URL) -> Bool {
        var fs = statfs()
        return statfs(url.path, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) != 0
    }
}

/// The folders to list, shared by the threads that list them.
private final class Listing: @unchecked Sendable {
    enum Item { case file(SyncFile), folder(String) }
    struct Folder { var items: [Item] = [], out: [String] = [] }
    private let lock = NSCondition()
    private var waiting = [""], busy = 0, files = 0, found: [PathBytes: Folder] = [:], error: Error?

    /// Waits while others may still find folders; nil when all is listed, or something failed.
    func next() -> String? {
        lock.lock(); defer { lock.unlock() }
        while waiting.isEmpty, busy > 0, error == nil { lock.wait() }
        guard error == nil, let f = waiting.popLast() else { return nil }
        busy += 1
        return f
    }
    func add(_ folder: String, _ f: Folder) -> Int {
        lock.lock(); defer { lock.unlock() }
        found[PathBytes(folder)] = f
        for x in f.items.reversed() { if case .folder(let p) = x { waiting.append(p) } else { files += 1 } }
        busy -= 1
        lock.broadcast()
        return files
    }
    func fail(_ e: Error) {
        lock.lock(); defer { lock.unlock() }
        if error == nil { error = e }
        busy -= 1
        lock.broadcast()
    }
    func result() throws -> [PathBytes: Folder] { if let error { throw error }; return found }
}

enum SyncPath {
    static func parent(_ p: String) -> String { p.lastIndex(of: "/").map { String(p[..<$0]) } ?? "" }
    static func name(_ p: String) -> String { p.lastIndex(of: "/").map { String(p[p.index(after: $0)...]) } ?? p }
    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    static func key(_ p: String) -> String { PathCollisions.key(p, caseInsensitive: true) }
    /// `key` without the characters that Mac OS Extended ignores in names (joiners, direction marks, the
    /// zero-width no-break space): measured on a volume, and as in Apple's TN1150.
    static func seen(_ p: String) -> String {
        func ignored(_ s: Unicode.Scalar) -> Bool {
            switch s.value { case 0x200C...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF: return true; default: return false }
        }
        let k = key(p)
        guard k.unicodeScalars.contains(where: ignored) else { return k }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: k.unicodeScalars.filter { !ignored($0) })
        return String(out).precomposedStringWithCanonicalMapping
    }
}

/// Tells whether two files of one size hold the same thing.
public enum SyncDigest {
    static let piece = 1 << 20

    /// xxh128 of the whole file, or (`full` false) of 1 MB at its start, middle and end when it is
    /// bigger than 3 MB: enough to recognise a renamed film without reading it all.
    public static func of(_ url: URL, size: UInt64, full: Bool) throws -> String {
        if full || size <= UInt64(3 * piece) { return try FileHasher.hash(url: url, algorithms: [.xxh128])[.xxh128]! }
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var data = Data()
        for offset in [0, size / 2, size - UInt64(piece)] {
            try h.seek(toOffset: offset)
            guard let d = try h.read(upToCount: piece), d.count == piece else { throw CocoaError(.fileReadUnknown) }
            data.append(d)
        }
        return HashAlgorithm.xxh128.digest(of: data)
    }
}
