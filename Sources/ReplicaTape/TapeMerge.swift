import Foundation
import ReplicaHash
import ReplicaEngine
import ReplicaMHL

/// Two (or more) folders of one name written as one item, in one folder on the tape (Paul,
/// 2026-12-08: « si deux dossiers de même nom sont glissés, demande quoi faire : annuler, renommer
/// ou merger »).
///
/// The folders' trees are laid one over the other. A file at the same relative path in several of
/// them is written once, and only if it is the same file in each: same size and same xxh128 (the
/// engine's own hash), both read in full. Anything else at one place — two different files, a file
/// in one folder where the other has a folder, two names that differ only by case or Unicode form
/// (one name on the tape) — refuses the merge, with the list. Checked when the operator asks for
/// the merge (the sheet, `replica tape write --merge`) and once more right before the item is
/// written (`checkBeforeWriting`), since the folders may change in between.
public enum TapeMerge {
    /// How many conflicting paths a refusal names (then « … and N more »).
    public static let shownConflicts = 20

    public struct Conflict: Equatable, Sendable {
        public var path: String
        public var why: String
        public init(path: String, why: String) { self.path = path; self.why = why }
    }

    public struct Report: Equatable, Sendable {
        /// The folders compared, in order (the first is the item's `source`).
        public var sources: [URL]
        /// Files and bytes of the merged tree (a file shared by several folders counted once).
        public var files = 0
        public var bytes: UInt64 = 0
        /// Paths found in several folders holding the same file there: written once.
        public var shared: [String] = []
        /// Paths that cannot be one file on the tape, sorted.
        public var conflicts: [Conflict] = []
        /// Why the folders cannot be one item whatever their files (one inside the other, two MHL
        /// histories, a folder that cannot be read).
        public var problem: String?
        public var canMerge: Bool { problem == nil && conflicts.isEmpty }
        public init(sources: [URL]) { self.sources = sources.map(\.standardizedFileURL) }

        /// The refusal in words, the first `shownConflicts` paths and how many more; nil when it can be merged.
        public func refusal(name: String) -> String? {
            if let problem { return "“\(TapePath.printable(name))” cannot be merged: \(problem)" }
            guard !conflicts.isEmpty else { return nil }
            let n = conflicts.count
            var lines = ["“\(TapePath.printable(name))” cannot be merged: \(n) path\(n == 1 ? " is" : "s are") in both folders but not the same file. Cancel, or rename the new folder."]
            lines += conflicts.prefix(TapeMerge.shownConflicts).map { "  \(TapePath.printable($0.path)) — \($0.why)" }
            if n > TapeMerge.shownConflicts { lines.append("  … and \(n - TapeMerge.shownConflicts) more") }
            return lines.joined(separator: "\n")
        }
    }

    static func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

    /// Compares `sources` file by file (see the type). `progress` gets the bytes hashed as they are;
    /// `shouldContinue` returning false stops the comparison (the report then has a `problem`).
    public static func compare(_ sources: [URL], extraIgnorePatterns: [String] = [],
                               progress: ((UInt64) -> Void)? = nil, shouldContinue: (() -> Bool)? = nil) -> Report {
        let sources = sources.map(\.standardizedFileURL)
        var report = Report(sources: sources)
        guard sources.count >= 2 else { report.problem = "a merge needs two folders."; return report }
        let fm = FileManager.default
        for s in sources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: s.path, isDirectory: &isDir), isDir.boolValue else {
                report.problem = "\(s.path) is not a folder that can be read."; return report
            }
        }
        let real = sources.map { $0.resolvingSymlinksInPath().path }
        for i in real.indices { for j in real.indices where i < j {
            if real[i] == real[j] { report.problem = "\(sources[i].path) and \(sources[j].path) are the same folder."; return report }
            if TapePath.inside(real[i], real[j]) || TapePath.inside(real[j], real[i]) {
                report.problem = "\(sources[i].path) and \(sources[j].path) are one inside the other."; return report
            }
        } }
        // One tape folder carries one MHL history: two folders that both have their own cannot be one.
        let withHistory = sources.filter { s in
            do { return !(try MHLHistory.load(root: s)).isEmpty } catch { return true }   // unreadable: there is one
        }
        if withHistory.count > 1 {
            report.problem = "\(withHistory.map(\.path).joined(separator: " and ")) each have their own ascmhl history at the top; one folder on the tape can carry only one."
            return report
        }

        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + extraIgnorePatterns)
        struct Seen { var path: String; var size: UInt64; var root: URL }
        var files: [String: Seen] = [:]
        var dirs: [String: String] = [:]
        var toHash: [(path: String, first: URL, other: URL, size: UInt64)] = []
        var conflicts: [String: Conflict] = [:]
        func conflict(_ path: String, _ why: String) { if conflicts[key(path)] == nil { conflicts[key(path)] = Conflict(path: path, why: why) } }
        for src in sources {
            do {
                try FileScan.walk(root: src, ignore: ignore) { rel, isDir, v in
                    let k = key(rel)
                    if isDir {
                        if let f = files[k] { conflict(rel, "a file in \(f.root.path), a folder in \(src.path)"); return }
                        if let d = dirs[k], d != rel { conflict(rel, "folders named “\(TapePath.printable(d))” and “\(TapePath.printable(rel))”: one name on the tape"); return }
                        dirs[k] = rel
                        return
                    }
                    let size = UInt64(v.fileSize ?? 0)
                    if dirs[k] != nil { conflict(rel, "a folder in an earlier folder, a file in \(src.path)"); return }
                    guard let f = files[k] else {
                        files[k] = Seen(path: rel, size: size, root: src)
                        report.files += 1; report.bytes += size
                        return
                    }
                    if f.path != rel { conflict(rel, "named “\(TapePath.printable(f.path))” in \(f.root.path) and “\(TapePath.printable(rel))” in \(src.path): one name on the tape"); return }
                    if f.size != size { conflict(rel, "\(f.size) bytes in \(f.root.path), \(size) in \(src.path)"); return }
                    toHash.append((rel, f.root, src, size))
                }
            } catch {
                report.problem = "\(src.path) could not be read (\(error))."; return report
            }
        }
        // Same path, same size: the same file only if the bytes say so (both read in full).
        for c in toHash where conflicts[key(c.path)] == nil {
            if let go = shouldContinue, !go() { report.problem = "the comparison was stopped."; return report }
            do {
                let a = try FileHasher.hash(url: c.first.appendingPathComponent(c.path), algorithms: [.xxh128], progress: { progress?(UInt64($0)) }, shouldContinue: shouldContinue)[.xxh128]
                let b = try FileHasher.hash(url: c.other.appendingPathComponent(c.path), algorithms: [.xxh128], progress: { progress?(UInt64($0)) }, shouldContinue: shouldContinue)[.xxh128]
                if a != b { conflict(c.path, "same size, different contents (xxh128 \(a ?? "?") in \(c.first.path), \(b ?? "?") in \(c.other.path))") }
                else { report.shared.append(c.path) }
            } catch is CancellationError {
                report.problem = "the comparison was stopped."; return report
            } catch {
                conflict(c.path, "could not be read to compare (\(error))")
            }
        }
        report.shared.sort()
        report.conflicts = conflicts.values.sorted { $0.path < $1.path }
        return report
    }

    /// A merged item's folders compared again right before it is written; throws the refusal.
    @discardableResult
    public static func checkBeforeWriting(_ unit: TapeSession.Unit, options: CopyOptions) throws -> Report? {
        guard unit.isMerged else { return nil }
        let r = compare(unit.sources, extraIgnorePatterns: options.extraIgnorePatterns)
        if let why = r.refusal(name: unit.name) { throw TapePath.Refusal(why) }
        return r
    }

    /// The copy options of `unit`: a merged item's MHL generation names the folders it was read from.
    public static func options(_ options: CopyOptions, for unit: TapeSession.Unit) -> CopyOptions {
        guard unit.isMerged else { return options }
        var o = options
        let note = "Merged from \(unit.sources.count) folders: " + unit.sources.map(\.path).joined(separator: " ; ")
        o.mhlComment = o.mhlComment.map { $0.isEmpty ? note : "\($0) — \(note)" } ?? note
        return o
    }

    /// `unit` with `folder` merged into it, once `report` (of `unit.sources + [folder]`) allows it.
    public static func merged(_ unit: TapeSession.Unit, adding folder: URL, report: Report) throws -> TapeSession.Unit {
        guard report.sources == (unit.sources + [folder]).map(\.standardizedFileURL) else {
            throw TapePath.Refusal("The comparison was made for other folders; compare again.")
        }
        if let why = report.refusal(name: unit.name) { throw TapePath.Refusal(why) }
        var u = unit
        u.merged.append(folder.standardizedFileURL)
        u.bytes = report.bytes
        return u
    }
}
