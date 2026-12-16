import Foundation

/// A tape's folders, as the catalogue knows them: what Find & restore shows when a tape is opened
/// (Paul, 2026-12-08: the folders on the tape, never every file loose). Built once per tape from
/// its catalogue rows; every folder carries the size and file count of all it holds.
public struct TapeTree: Sendable {
    public struct Folder: Equatable, Hashable, Sendable {
        public var name: String
        /// Relative to the tape root, without a leading or trailing slash.
        public var path: String
        public var bytes: UInt64
        public var files: Int
        public init(name: String, path: String, bytes: UInt64, files: Int) {
            self.name = name; self.path = path; self.bytes = bytes; self.files = files
        }
    }

    public let tape: String
    /// Every folder by path ("" is the tape root).
    private var folders: [String: Folder] = [:]
    private var childFolders: [String: [String]] = [:]
    private var childFiles: [String: [TapeCatalog.FileRow]] = [:]

    public init(tape: String, rows: [TapeCatalog.FileRow]) {
        self.tape = tape
        folders[""] = Folder(name: tape, path: "", bytes: 0, files: 0)
        for row in rows {
            let parts = row.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { continue }
            var parent = ""
            folders[""]!.bytes += row.size
            folders[""]!.files += 1
            for name in parts.dropLast() {
                let path = parent.isEmpty ? name : parent + "/" + name
                if folders[path] == nil {
                    folders[path] = Folder(name: name, path: path, bytes: 0, files: 0)
                    childFolders[parent, default: []].append(path)
                }
                folders[path]!.bytes += row.size
                folders[path]!.files += 1
                parent = path
            }
            var r = row
            r.path = parts.joined(separator: "/")
            childFiles[parent, default: []].append(r)
        }
        // Sorted once (Finder order), not at every look.
        for (k, v) in childFolders { childFolders[k] = v.sorted { Self.name($0).localizedStandardCompare(Self.name($1)) == .orderedAscending } }
        for (k, v) in childFiles { childFiles[k] = v.sorted { Self.name($0.path).localizedStandardCompare(Self.name($1.path)) == .orderedAscending } }
    }

    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    public static func clean(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    /// The folder at `path` (nil: the tape holds no such folder).
    public func folder(_ path: String) -> Folder? { folders[Self.clean(path)] }

    /// The folders directly inside `path`, in Finder order.
    public func folders(in path: String) -> [Folder] {
        (childFolders[Self.clean(path)] ?? []).compactMap { folders[$0] }
    }

    /// The files directly inside `path`, in Finder order.
    public func files(in path: String) -> [TapeCatalog.FileRow] { childFiles[Self.clean(path)] ?? [] }

    /// The file at `path` (nil: not a file the tape holds).
    public func file(_ path: String) -> TapeCatalog.FileRow? {
        let p = Self.clean(path)
        return childFiles[(p as NSString).deletingLastPathComponent]?.first { $0.path == p }
    }

    /// Every file at any depth under `path` ("" : the whole tape).
    public func allFiles(under path: String) -> [TapeCatalog.FileRow] {
        let p = Self.clean(path)
        var out = childFiles[p] ?? []
        for sub in childFolders[p] ?? [] { out += allFiles(under: sub) }
        return out
    }
}

/// What is ticked in Find & restore: whole tapes, folders and files, on any number of tapes. A
/// folder ticked covers everything inside it (what was ticked inside is folded into it).
public struct RestoreSelection: Equatable, Sendable {
    public struct Item: Hashable, Sendable {
        public var tape: String
        /// Relative to the tape root ("" with `isFolder`: the whole tape).
        public var path: String
        public var isFolder: Bool
        public init(tape: String, path: String, isFolder: Bool) {
            self.tape = tape; self.path = TapeTree.clean(path); self.isFolder = isFolder
        }
    }

    public enum State: Equatable, Sendable {
        case off
        case on
        /// Inside a ticked folder: restored with it.
        case inherited
        /// A folder with something ticked inside.
        case partial
    }

    public private(set) var items: Set<Item> = []
    public init() {}

    public var isEmpty: Bool { items.isEmpty }
    public var tapes: [String] { Set(items.map(\.tape)).sorted() }

    static func inside(_ p: String, _ folder: String) -> Bool { folder.isEmpty || p.hasPrefix(folder + "/") }

    public func state(tape: String, path: String, isFolder: Bool) -> State {
        let p = TapeTree.clean(path)
        let here = items.filter { $0.tape == tape }
        if here.contains(Item(tape: tape, path: p, isFolder: isFolder)) { return .on }
        if here.contains(where: { $0.isFolder && $0.path != p && Self.inside(p, $0.path) }) { return .inherited }
        if isFolder && here.contains(where: { Self.inside($0.path, p) && $0.path != p }) { return .partial }
        return .off
    }

    /// Ticks or unticks one row. A row inside a ticked folder is left as it is (untick the folder).
    public mutating func toggle(tape: String, path: String, isFolder: Bool) {
        let item = Item(tape: tape, path: path, isFolder: isFolder)
        switch state(tape: tape, path: path, isFolder: isFolder) {
        case .on: items.remove(item)
        case .inherited: break
        case .off, .partial:
            if isFolder { items = items.filter { !($0.tape == tape && $0.path != item.path && Self.inside($0.path, item.path)) } }
            items.insert(item)
        }
    }

    public mutating func set(_ new: [Item]) { items = []; for i in new where [.off, .partial].contains(state(tape: i.tape, path: i.path, isFolder: i.isFolder)) { toggle(tape: i.tape, path: i.path, isFolder: i.isFolder) } }
    public mutating func removeAll() { items = [] }
    public mutating func removeAll(onTape tape: String) { items = items.filter { $0.tape != tape } }

    /// What to read from `tape`: the paths handed to the restore (a whole tape: its top folders and
    /// root files, from `tree`), and every file they cover, from the catalogue.
    public func restore(onTape tape: String, tree: TapeTree) -> (paths: [String], files: [TapeCatalog.FileRow]) {
        var paths: [String] = [], files: [TapeCatalog.FileRow] = []
        for i in items.filter({ $0.tape == tape }).sorted(by: { $0.path < $1.path }) {
            if i.isFolder {
                if i.path.isEmpty {
                    paths += tree.folders(in: "").map(\.path) + tree.files(in: "").map(\.path)
                } else {
                    paths.append(i.path)
                }
                files += tree.allFiles(under: i.path)
            } else {
                paths.append(i.path)
                if let f = tree.file(i.path) { files.append(f) }
            }
        }
        return (paths, files)
    }
}

/// A search in the catalogue, told as folders and files: a folder whose name matches is shown once
/// (with all it holds), not as every file inside it.
public enum TapeSearch {
    public struct FolderHit: Equatable, Hashable, Sendable {
        public var tape: String
        public var path: String
        public var name: String { (path as NSString).lastPathComponent }
        public init(tape: String, path: String) { self.tape = tape; self.path = path }
    }

    public struct Hits: Equatable, Sendable {
        public var folders: [FolderHit] = []
        public var files: [TapeCatalog.FileRow] = []
        public init() {}
    }

    /// `rows`: catalogue rows whose path contains `query`. Each row goes to the shallowest folder on its
    /// path whose name matches (or whose path does, for a query with a slash), else it is a file hit.
    public static func group(_ rows: [TapeCatalog.FileRow], query: String) -> Hits {
        let q = query.trimmingCharacters(in: .whitespaces)
        var hits = Hits()
        guard !q.isEmpty else { return hits }
        let needle = TapeTree.clean(q)
        var seen = Set<FolderHit>()
        // Case is not told apart; accents are (as the catalogue's search: SQLite folds ASCII case only).
        func matches(_ s: String) -> Bool { s.range(of: needle, options: .caseInsensitive) != nil }
        for r in rows {
            let parts = r.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var folder: String?
            var path = ""
            for name in parts.dropLast() {
                path = path.isEmpty ? name : path + "/" + name
                if needle.contains("/") ? matches(path) : matches(name) { folder = path; break }
            }
            if let folder {
                let h = FolderHit(tape: r.tape, path: folder)
                if seen.insert(h).inserted { hits.folders.append(h) }
            } else {
                hits.files.append(r)
            }
        }
        return hits
    }
}
