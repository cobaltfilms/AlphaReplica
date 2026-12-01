import Foundation
import ReplicaHash

/// Re-hash a folder against its ASC MHL history. Read-only: it never writes a
/// generation, so it is safe on a write-protected card or a client's drive.
public struct MHLVerificationReport: Sendable {
    public var verified: [String] = []
    public var mismatched: [(path: String, algorithm: HashAlgorithm, expected: String, found: String)] = []
    public var missing: [String] = []
    /// Present on disk, absent from every generation.
    public var unrecorded: [String] = []
    public var chainProblems: [String] = []
    public var unreadable: [(path: String, error: String)] = []

    public var isClean: Bool {
        mismatched.isEmpty && missing.isEmpty && chainProblems.isEmpty && unreadable.isEmpty
    }
}

public enum MHLVerifier {
    /// Preference when a file was recorded with several algorithms: the fastest.
    static let preference: [HashAlgorithm] = [.xxh128, .xxh3, .xxh64, .md5, .sha1, .c4]

    public static func verify(root: URL, progress: ((String) -> Void)? = nil) throws -> MHLVerificationReport {
        let history = try MHLHistory.load(root: root)
        var report = MHLVerificationReport()
        report.chainProblems = history.chainProblems()
        let expected = history.latestEntries()
        var patterns = MHLIgnore.defaultPatterns
        for g in history.generations { patterns.append(contentsOf: g.list.ignorePatterns) }
        let ignore = MHLIgnore(Array(Set(patterns)))

        let onDisk = try FileScan.relativeFiles(root: root, ignore: ignore)
        let onDiskSet = Set(onDisk)
        for path in expected.keys.sorted() where !onDiskSet.contains(path) { report.missing.append(path) }
        for path in onDisk where expected[path] == nil { report.unrecorded.append(path) }

        for path in onDisk {
            guard let entry = expected[path] else { continue }
            guard let algo = preference.first(where: { entry.hash($0) != nil }) else { continue }
            progress?(path)
            do {
                let found = try FileHasher.hash(url: root.appendingPathComponent(path), algorithms: [algo])[algo]!
                let want = entry.hash(algo)!
                if found.lowercased() == want.lowercased() { report.verified.append(path) }
                else { report.mismatched.append((path, algo, want, found)) }
            } catch {
                report.unreadable.append((path, "\(error)"))
            }
        }
        return report
    }
}

public enum FileScan {
    /// Regular files under `root`, relative "/"-separated paths, sorted. Symlinks are not followed.
    public static func relativeFiles(root: URL, ignore: MHLIgnore) throws -> [String] {
        var out: [String] = []
        try walk(root: root, ignore: ignore) { rel, isDir, _ in if !isDir { out.append(rel) } }
        return out.sorted()
    }

    /// Depth-first walk calling `visit(relativePath, isDirectory, resourceValues)` for every
    /// non-ignored entry. Ignored directories are not descended into.
    public static func walk(root: URL, ignore: MHLIgnore,
                            visit: (String, Bool, URLResourceValues) throws -> Void) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey, .creationDateKey, .totalFileAllocatedSizeKey]
        func recurse(_ dir: URL, _ rel: String) throws {
            let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [])
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                let r = rel.isEmpty ? name : rel + "/" + name
                let v = try url.resourceValues(forKeys: Set(keys))
                if v.isSymbolicLink == true { continue }
                let isDir = v.isDirectory == true
                if ignore.isIgnored(relativePath: r, isDirectory: isDir) { continue }
                if isDir {
                    try visit(r, true, v)
                    try recurse(url, r)
                } else if v.isRegularFile == true {
                    try visit(r, false, v)
                }
            }
        }
        try recurse(root, "")
    }
}
