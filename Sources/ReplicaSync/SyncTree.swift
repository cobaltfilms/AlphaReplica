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
        tree.leftOut = leftOut
        return tree
    }

    /// Reads a folder's names, sizes and dates. A folder that cannot be read stops it: what it holds
    /// would look missing.
    public static func scan(_ root: URL, ignore: [String] = []) throws -> SyncTree { try scan(root, SyncFilter(leaveOut: ignore)) }

    public static func scan(_ root: URL, _ filter: SyncFilter, now: Date = Date(), cancelled: () -> Bool = { false }) throws -> SyncTree {
        // `ascmhl/` folders are files like others here (a sealed folder goes with its history).
        let patterns = MHLIgnore([".DS_Store", "Icon\r", SyncArchive.folderName] + MHLIgnore.volumeNoise + filter.leaveOut)
        var keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let more = filter.needsMore
        if more { keys.formUnion([.tagNamesKey, .isUserImmutableKey, .isHiddenKey]) }
        var files: [SyncFile] = [], folders: [String] = [], out: Set<String> = []
        func look(_ dir: URL, _ rel: String) throws {
            if cancelled() { throw CopyError.cancelled }
            let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [])
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let path = SyncPath.join(rel, url.lastPathComponent)
                let v = try url.resourceValues(forKeys: keys), isFolder = v.isDirectory == true
                if v.isSymbolicLink == true || (!isFolder && v.isRegularFile != true) || patterns.isIgnored(relativePath: path, isDirectory: isFolder) {
                    out.insert(SyncPath.key(path)); continue
                }
                if isFolder { folders.append(path); try look(url, path); continue }
                let size = UInt64(v.fileSize ?? 0)
                if !filter.rules.isEmpty {
                    var f = SyncFilter.Facts(path: path, size: size, modified: v.contentModificationDate, created: v.creationDate, now: now)
                    if more {
                        var st = stat()
                        f.permissions = lstat(url.path, &st) == 0 ? Int(st.st_mode) : 0
                        f.tags = v.tagNames ?? []; f.locked = v.isUserImmutable == true; f.hidden = v.isHidden == true
                    }
                    guard filter.rules.accepts(f) else { out.insert(SyncPath.key(path)); continue }
                }
                files.append(SyncFile(path: path, size: size, modified: v.contentModificationDate))
            }
        }
        try look(root, "")
        var tree = SyncTree(files: files, folders: folders)
        tree.leftOut = out
        return tree
    }
}

enum SyncPath {
    static func parent(_ p: String) -> String { p.lastIndex(of: "/").map { String(p[..<$0]) } ?? "" }
    static func name(_ p: String) -> String { p.lastIndex(of: "/").map { String(p[p.index(after: $0)...]) } ?? p }
    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    static func key(_ p: String) -> String { PathCollisions.key(p, caseInsensitive: true) }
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
