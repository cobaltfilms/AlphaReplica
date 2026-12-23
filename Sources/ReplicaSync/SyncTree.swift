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
        return SyncTree(files: out, folders: Array(kept.values))
    }

    /// Reads a folder's names, sizes and dates. A folder that cannot be read stops it: what it holds
    /// would look missing.
    public static func scan(_ root: URL, ignore: [String] = []) throws -> SyncTree {
        // `ascmhl/` folders are files like others here (a sealed folder goes with its history).
        let patterns = MHLIgnore([".DS_Store", "Icon\r"] + MHLIgnore.volumeNoise + ignore)
        var files: [SyncFile] = [], folders: [String] = []
        try FileScan.walk(root: root, ignore: patterns) { rel, isFolder, v in
            if isFolder { folders.append(rel) }
            else { files.append(SyncFile(path: rel, size: UInt64(v.fileSize ?? 0), modified: v.contentModificationDate)) }
        }
        return SyncTree(files: files, folders: folders)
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
