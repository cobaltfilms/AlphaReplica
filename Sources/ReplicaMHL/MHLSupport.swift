import Foundation
import ReplicaHash

/// Ignore patterns in the gitignore-like syntax ASC MHL uses (`ascmhl` reads
/// them with pathspec's gitwildmatch). Supported here: a bare pattern matches
/// any path component (`.DS_Store`, `._*`), a trailing slash restricts it to
/// directories, a pattern containing a slash is matched against the whole
/// relative path.
public struct MHLIgnore: Sendable {
    public static let defaultPatterns = [".DS_Store", "ascmhl", "ascmhl/"]

    /// What a card or drive carries that is never media. Added on top of the
    /// MHL defaults when AlphaReplica scans a source.
    public static let volumeNoise = ["._*", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems",
                                     ".DocumentRevisions-V100", "System Volume Information", "$RECYCLE.BIN",
                                     "*.replica-partial"]

    public let patterns: [String]
    public init(_ patterns: [String]) { self.patterns = patterns }

    public func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        let comps = relativePath.split(separator: "/").map(String.init)
        for raw in patterns {
            var p = raw
            let dirOnly = p.hasSuffix("/")
            if dirOnly { p.removeLast() }
            if p.isEmpty { continue }
            if p.contains("/") {
                let anchored = p.hasPrefix("/") ? String(p.dropFirst()) : p
                if (!dirOnly || isDirectory), fnmatch(anchored, relativePath, FNM_PATHNAME) == 0 { return true }
                continue
            }
            for (i, c) in comps.enumerated() {
                let isLast = i == comps.count - 1
                // A directory-only pattern matches an intermediate component (always a
                // directory) or the last one when it is a directory.
                if dirOnly && isLast && !isDirectory { continue }
                if fnmatch(p, c, 0) == 0 { return true }
            }
        }
        return false
    }
}

/// Dates the way ascmhl writes them: local time with a numeric offset —
/// `+00:00`, never `Z` — and fractional seconds on hash dates only.
public enum MHLDate {
    private static func make(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = format
        return f
    }
    private static let seconds = make("yyyy-MM-dd'T'HH:mm:ssxxx")
    private static let fractional = make("yyyy-MM-dd'T'HH:mm:ss.SSSSSSxxx")
    private static let fileStamp: DateFormatter = {
        let f = make("yyyy-MM-dd_HHmmss'Z'")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
    private static let lock = NSLock()

    public static func string(_ d: Date) -> String { lock.withLock { seconds.string(from: d) } }
    public static func fractionalString(_ d: Date) -> String { lock.withLock { fractional.string(from: d) } }
    public static func generationStamp(_ d: Date) -> String { lock.withLock { fileStamp.string(from: d) } }

    public static func parse(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        // Microsecond fractions are more digits than ISO8601DateFormatter accepts.
        if let dot = s.firstIndex(of: "."), let tz = s[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let frac = Double("0" + s[dot..<tz]) ?? 0
            if let d = iso.date(from: String(s[..<dot]) + String(s[tz...])) { return d.addingTimeInterval(frac) }
        }
        return nil
    }
}

/// ASC MHL directory hashes: a directory's *content* hash is the hash of its
/// children's content hashes (sorted as strings, fed as raw bytes); its
/// *structure* hash is the hash of, per child, hash(name bytes + child hash
/// bytes) — the file's content hash, or a sub-directory's structure hash.
public struct MHLDirectoryHashContext {
    public let algorithm: HashAlgorithm
    private(set) var contentHashes: [String] = []
    private(set) var structureHashes: [String] = []

    public init(_ algorithm: HashAlgorithm) { self.algorithm = algorithm }

    public mutating func appendFile(name: String, contentHash: String) {
        contentHashes.append(contentHash)
        structureHashes.append(algorithm.digest(of: Array(name.utf8) + (algorithm.bytes(fromDigest: contentHash) ?? [])))
    }

    public mutating func appendDirectory(name: String, contentHash: String, structureHash: String) {
        contentHashes.append(contentHash)
        structureHashes.append(algorithm.digest(of: Array(name.utf8) + (algorithm.bytes(fromDigest: structureHash) ?? [])))
    }

    public var contentHash: String { Self.hashOfList(contentHashes, algorithm) }
    public var structureHash: String { Self.hashOfList(structureHashes, algorithm) }

    static func hashOfList(_ list: [String], _ a: HashAlgorithm) -> String {
        let h = a.makeHasher()
        for s in list.sorted() {
            let b = a.bytes(fromDigest: s) ?? []
            b.withUnsafeBytes { h.update($0) }
        }
        return h.finalize()
    }
}

public enum MHLDirectoryHasher {
    /// Compute directory and root hashes for `files` (paths relative to the root),
    /// for every algorithm all files share. `directories` lists every directory
    /// relative path that exists (so empty ones get a hash too) with its mtime.
    public static func compute(files: [MHLFileEntry], directories: [String: Date?], hashDate: Date)
        -> (directories: [MHLDirectoryEntry], rootContent: [MHLHash], rootStructure: [MHLHash]) {
        guard let first = files.first else {
            // An empty root: every algorithm's hash of nothing. Use xxh128 only.
            let a = HashAlgorithm.xxh128
            let empty = MHLDirectoryHashContext(a)
            let dirs = directories.keys.sorted().map {
                MHLDirectoryEntry(path: $0, lastModificationDate: directories[$0] ?? nil,
                                  content: [MHLHash(algorithm: a, value: empty.contentHash, hashDate: hashDate)],
                                  structure: [MHLHash(algorithm: a, value: empty.structureHash, hashDate: hashDate)])
            }
            return (dirs, [MHLHash(algorithm: a, value: empty.contentHash, hashDate: hashDate)],
                    [MHLHash(algorithm: a, value: empty.structureHash, hashDate: hashDate)])
        }
        var algorithms = first.hashes.map(\.algorithm)
        for f in files { algorithms = algorithms.filter { a in f.hash(a) != nil } }

        // Tree of children per directory ("" is the root).
        var childFiles: [String: [(String, MHLFileEntry)]] = [:]
        var childDirs: [String: Set<String>] = [:]
        var allDirs = Set(directories.keys)
        for f in files {
            let parent = parentPath(f.path)
            childFiles[parent, default: []].append((lastComponent(f.path), f))
            var d = parent
            while !d.isEmpty { allDirs.insert(d); d = parentPath(d) }
        }
        for d in allDirs { childDirs[parentPath(d), default: []].insert(d) }

        var contentOf: [String: [HashAlgorithm: String]] = [:]
        var structureOf: [String: [HashAlgorithm: String]] = [:]
        // Deepest first, so children are done before their parent.
        let ordered = allDirs.sorted { depth($0) != depth($1) ? depth($0) > depth($1) : $0 < $1 }
        func reduce(_ dir: String) {
            for a in algorithms {
                var ctx = MHLDirectoryHashContext(a)
                for (name, f) in childFiles[dir] ?? [] { ctx.appendFile(name: name, contentHash: f.hash(a)!) }
                for sub in childDirs[dir] ?? [] {
                    ctx.appendDirectory(name: lastComponent(sub), contentHash: contentOf[sub]![a]!, structureHash: structureOf[sub]![a]!)
                }
                contentOf[dir, default: [:]][a] = ctx.contentHash
                structureOf[dir, default: [:]][a] = ctx.structureHash
            }
        }
        for d in ordered { reduce(d) }
        reduce("")

        let dirEntries = ordered.reversed().map { d in
            MHLDirectoryEntry(path: d, lastModificationDate: directories[d] ?? nil,
                              content: algorithms.map { MHLHash(algorithm: $0, value: contentOf[d]![$0]!, hashDate: hashDate) },
                              structure: algorithms.map { MHLHash(algorithm: $0, value: structureOf[d]![$0]!, hashDate: hashDate) })
        }
        let rc = algorithms.map { MHLHash(algorithm: $0, value: contentOf[""]![$0]!, hashDate: hashDate) }
        let rs = algorithms.map { MHLHash(algorithm: $0, value: structureOf[""]![$0]!, hashDate: hashDate) }
        return (Array(dirEntries), rc, rs)
    }

    static func parentPath(_ p: String) -> String {
        guard let i = p.lastIndex(of: "/") else { return "" }
        return String(p[..<i])
    }
    static func lastComponent(_ p: String) -> String {
        guard let i = p.lastIndex(of: "/") else { return p }
        return String(p[p.index(after: i)...])
    }
    static func depth(_ p: String) -> Int { p.isEmpty ? 0 : p.split(separator: "/").count }
}
