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
/// (one name on the tape, compared scalar by scalar) — refuses the merge, with the list. With one
/// `ascmhl/` history among the folders, every file it records must be in the merged tree, and the
/// same file there. Checked in full when the operator asks for the merge (the sheet, `replica tape
/// write --merge`); at the session's start only names, kinds and sizes are looked at again
/// (`TapeSession.recheckMerged`, no file read); the engine then hashes each shared file in every
/// folder while it writes it (`CopyJobSpec.mergedSources`): a copy that differs fails the item.
public enum TapeMerge {
    /// How many conflicting paths a refusal names (then « … and N more »).
    public static let shownConflicts = 20

    public struct Conflict: Equatable, Sendable {
        public var path: String
        public var why: String
        public init(path: String, why: String) { self.path = path; self.why = why }
    }

    /// How far a comparison is: entries walked, then bytes read of those to read.
    public struct Progress: Equatable, Sendable {
        public var entries = 0
        public var read: UInt64 = 0
        public var toRead: UInt64 = 0
        public init(entries: Int = 0, read: UInt64 = 0, toRead: UInt64 = 0) { self.entries = entries; self.read = read; self.toRead = toRead }
    }

    public struct Report: Equatable, Sendable {
        /// The folders compared, in order (the first is the item's `source`).
        public var sources: [URL]
        /// Files and bytes of the merged tree (a file shared by several folders counted once).
        public var files = 0
        public var bytes: UInt64 = 0
        /// Paths found in several folders holding the same file there: written once. Without
        /// `contentsRead`, the same size only.
        public var shared: [String] = []
        /// Paths that cannot be one file on the tape, sorted.
        public var conflicts: [Conflict] = []
        /// Why the folders cannot be one item whatever their files (one inside the other, two MHL
        /// histories, a folder that cannot be read, the comparison stopped).
        public var problem: String?
        /// The comparison was stopped before its end (`problem` says so).
        public var stopped = false
        /// Shared files were read in full and hashed (a merge needs it); false: names, kinds and sizes only.
        public var contentsRead = true
        public var canMerge: Bool { problem == nil && conflicts.isEmpty }
        public init(sources: [URL]) { self.sources = sources.map(\.standardizedFileURL) }

        /// The refusal in words, the first `shownConflicts` paths and how many more; nil when it can be merged.
        public func refusal(name: String) -> String? {
            if let problem { return "“\(TapePath.printable(name))” cannot be merged: \(problem)" }
            guard !conflicts.isEmpty else { return nil }
            let n = conflicts.count
            var lines = ["“\(TapePath.printable(name))” cannot be merged: \(n) path\(n == 1 ? " is" : "s are") in both folders but not the same file. Cancel, or rename the new folder."]
            lines += conflicts.prefix(TapeMerge.shownConflicts).map { "  \(TapeMerge.shown($0.path)) — \($0.why)" }
            if n > TapeMerge.shownConflicts { lines.append("  … and \(n - TapeMerge.shownConflicts) more") }
            return lines.joined(separator: "\n")
        }
    }

    static func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
    /// Two spellings, compared scalar by scalar (Swift's `==` calls NFC and NFD equal).
    static func sameSpelling(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }
    /// A name for a message: decomposed characters shown, so two Unicode forms can be told apart.
    static func shown(_ s: String) -> String {
        let p = TapePath.printable(s)
        if sameSpelling(p, p.precomposedStringWithCanonicalMapping) { return p }
        return p.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16, uppercase: true))}" }.joined()
    }

    /// The path of the folder as the file system knows it (`F_GETPATH`): links resolved, each name in
    /// the case it has on disk. Falls back to the path with links resolved.
    static func truePath(_ url: URL) -> String {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return url.resolvingSymlinksInPath().path }
        defer { close(fd) }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1 else { return url.resolvingSymlinksInPath().path }
        return String(cString: buf)
    }

    /// Compares `sources` (see the type). `readContents` false: names, kinds and sizes only, no file
    /// read (the session's look before the drive). `progress` gets how far it is; `shouldContinue`
    /// returning false stops the comparison (the report then has `stopped` and a `problem`).
    public static func compare(_ sources: [URL], extraIgnorePatterns: [String] = [], readContents: Bool = true,
                               progress: ((Progress) -> Void)? = nil, shouldContinue: (() -> Bool)? = nil) -> Report {
        let sources = sources.map(\.standardizedFileURL)
        var report = Report(sources: sources)
        report.contentsRead = readContents
        func stopped() -> Report { report.stopped = true; report.problem = "the comparison was stopped."; return report }
        guard sources.count >= 2 else { report.problem = "a merge needs two folders."; return report }
        let fm = FileManager.default
        for s in sources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: s.path, isDirectory: &isDir), isDir.boolValue else {
                report.problem = "\(s.path) is not a folder that can be read."; return report
            }
        }
        // Each folder by the path the file system gives it (links resolved, the letter case on disk):
        // one folder reached twice, under a link or another case of its path, is one folder.
        let real = sources.map(truePath)
        for i in real.indices { for j in real.indices where i < j {
            if real[i] == real[j] { report.problem = "\(sources[i].path) and \(sources[j].path) are the same folder."; return report }
            if TapePath.inside(real[i], real[j]) || TapePath.inside(real[j], real[i]) {
                report.problem = "\(sources[i].path) and \(sources[j].path) are one inside the other."; return report
            }
        } }
        // One tape folder continues one MHL history: two folders that both have their own cannot be one.
        var withHistory: [URL] = []
        var history: (root: URL, entries: [String: MHLFileEntry])?
        for s in sources {
            do {
                let h = try MHLHistory.load(root: s)
                if !h.isEmpty { withHistory.append(s); if history == nil { history = (s, h.latestEntries()) } }
            } catch { withHistory.append(s) }   // unreadable: there is one, which cannot be checked
        }
        if withHistory.count > 1 {
            report.problem = "\(withHistory.map(\.path).joined(separator: " and ")) \(withHistory.count == 2 ? "both" : "all") carry their own ASC MHL history; one item can only continue one history — Rename instead."
            return report
        }

        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + extraIgnorePatterns)
        struct Seen { var path: String; var size: UInt64; var root: URL }
        var files: [String: Seen] = [:]
        var dirs: [String: Seen] = [:]
        var spellings: (files: [String], dirs: [String]) = ([], [])
        var toHash: [(path: String, first: URL, other: URL, size: UInt64)] = []
        var conflicts: [String: Conflict] = [:]
        var p = Progress()
        func conflict(_ path: String, _ why: String) { if conflicts[key(path)] == nil { conflicts[key(path)] = Conflict(path: path, why: why) } }
        for src in sources {
            do {
                try FileScan.walk(root: src, ignore: ignore) { rel, isDir, v in
                    if let go = shouldContinue, !go() { throw CancellationError() }
                    p.entries += 1
                    if p.entries % 256 == 0 { progress?(p) }
                    let k = key(rel)
                    if isDir {
                        if let f = files[k] { conflict(rel, "a file in \(f.root.path), a folder in \(src.path)"); return }
                        if let d = dirs[k] {
                            if !sameSpelling(d.path, rel) {
                                conflict(rel, "folders named “\(shown(d.path))” in \(d.root.path) and “\(shown(rel))” in \(src.path): one name on the tape")
                            }
                            return
                        }
                        dirs[k] = Seen(path: rel, size: 0, root: src)
                        spellings.dirs.append(rel)
                        return
                    }
                    let size = UInt64(v.fileSize ?? 0)
                    if let d = dirs[k] { conflict(rel, "a folder in \(d.root.path), a file in \(src.path)"); return }
                    guard let f = files[k] else {
                        files[k] = Seen(path: rel, size: size, root: src)
                        spellings.files.append(rel)
                        report.files += 1; report.bytes += size
                        return
                    }
                    if !sameSpelling(f.path, rel) { conflict(rel, "named “\(shown(f.path))” in \(f.root.path) and “\(shown(rel))” in \(src.path): one name on the tape"); return }
                    if f.size != size { conflict(rel, "\(f.size) bytes in \(f.root.path), \(size) in \(src.path)"); return }
                    if readContents { toHash.append((rel, f.root, src, size)) } else { report.shared.append(rel) }
                }
            } catch is CancellationError {
                return stopped()
            } catch {
                report.problem = "\(src.path) could not be read (\(error))."; return report
            }
        }
        // The names the tape sees (NFC, letter case ignored), every spelling of every folder: two
        // that land on one name cannot both be written (as the engine refuses them on any copy).
        for b in PathCollisions.blocked(files: spellings.files, directories: spellings.dirs, caseInsensitive: true) {
            let words = b.detail.components(separatedBy: ", so they would").first ?? b.detail
            conflict(b.path, "\(words): one name on the tape")
        }
        // The one history: every file it records is in the merged tree, and the same file there.
        var toCheck: [(path: String, root: URL, record: MHLFileEntry, historyRoot: URL)] = []
        if let h = history {
            for (path, rec) in h.entries.sorted(by: { $0.key < $1.key }) {
                guard let f = files[key(path)] else {
                    conflict(path, "recorded in the ascmhl history of \(h.root.path), in no folder now: the merged item could not continue that history")
                    continue
                }
                if f.root == h.root { continue }   // its own folder's file: the engine checks it, as for any item
                if f.size != rec.size {
                    conflict(f.path, "\(f.size) bytes in \(f.root.path), \(rec.size) as recorded in the ascmhl history of \(h.root.path)")
                    continue
                }
                if readContents { toCheck.append((f.path, f.root, rec, h.root)) }
            }
        }
        p.toRead = toHash.reduce(0) { $0 + 2 * $1.size } + toCheck.reduce(0) { $0 + $1.record.size }
        progress?(p)
        func read(_ n: Int) { p.read += UInt64(n); progress?(p) }
        // Same path, same size: the same file only if the bytes say so (both read in full).
        for c in toHash where conflicts[key(c.path)] == nil {
            if let go = shouldContinue, !go() { return stopped() }
            do {
                let a = try FileHasher.hash(url: c.first.appendingPathComponent(c.path), algorithms: [.xxh128], progress: read, shouldContinue: shouldContinue)[.xxh128]
                let b = try FileHasher.hash(url: c.other.appendingPathComponent(c.path), algorithms: [.xxh128], progress: read, shouldContinue: shouldContinue)[.xxh128]
                if a != b { conflict(c.path, "same size, different contents (xxh128 \(a ?? "?") in \(c.first.path), \(b ?? "?") in \(c.other.path))") }
                else { report.shared.append(c.path) }
            } catch is CancellationError {
                return stopped()
            } catch {
                conflict(c.path, "could not be read to compare (\(error))")
            }
        }
        // A recorded file the merged tree takes from another folder: the history's hash must hold.
        for c in toCheck where conflicts[key(c.path)] == nil {
            if let go = shouldContinue, !go() { return stopped() }
            guard let rec = c.record.hashes.first(where: { $0.algorithm == .xxh128 }) ?? c.record.hashes.first else { continue }
            do {
                let got = try FileHasher.hash(url: c.root.appendingPathComponent(c.path), algorithms: [rec.algorithm], progress: read, shouldContinue: shouldContinue)[rec.algorithm]
                if got?.lowercased() != rec.value.lowercased() {
                    conflict(c.path, "taken from \(c.root.path) (\(rec.algorithm.name) \(got ?? "?")), another file than the one the ascmhl history of \(c.historyRoot.path) records (\(rec.value))")
                }
            } catch is CancellationError {
                return stopped()
            } catch {
                conflict(c.path, "could not be read to compare with the ascmhl history (\(error))")
            }
        }
        report.shared.sort()
        report.conflicts = conflicts.values.sorted { $0.path < $1.path }
        return report
    }

    /// The copy options of `unit`: a merged item's MHL generation names the folders it was read from.
    public static func options(_ options: CopyOptions, for unit: TapeSession.Unit) -> CopyOptions {
        guard unit.isMerged else { return options }
        var o = options
        let note = "Merged from \(unit.sources.count) folders: " + unit.sources.map(\.path).joined(separator: " ; ")
        o.mhlComment = o.mhlComment.map { $0.isEmpty ? note : "\($0) — \(note)" } ?? note
        return o
    }

    /// `unit` with `folder` merged into it, once `report` (of `unit.sources + [folder]`, files read) allows it.
    public static func merged(_ unit: TapeSession.Unit, adding folder: URL, report: Report) throws -> TapeSession.Unit {
        guard report.sources == (unit.sources + [folder]).map(\.standardizedFileURL) else {
            throw TapePath.Refusal("The comparison was made for other folders; compare again.")
        }
        if let why = report.refusal(name: unit.name) { throw TapePath.Refusal(why) }
        guard report.contentsRead else { throw TapePath.Refusal("The folders' shared files were not compared; compare again.") }
        var u = unit
        u.merged.append(folder.standardizedFileURL)
        u.bytes = report.bytes
        return u
    }
}

extension TapeSession {
    /// At the session's start, after the cheap checks and before any drive is touched: each merged
    /// item's folders looked at again — names, kinds, sizes, the history's records; no file read
    /// (the engine hashes the shared ones while it writes them). An item that no longer merges is
    /// refused with the list. Returns false when the session was stopped meanwhile.
    func recheckMerged(_ units: inout [Unit], refused: inout [(unit: String, why: String)], options: CopyOptions,
                       onEvent: (Event) -> Void) -> Bool {
        guard units.contains(where: \.isMerged) else { return true }   // a session without one: as before
        var stop = false
        units.removeAll { u in
            guard u.isMerged, !stop else { return false }
            onEvent(.status("Looking again at the \(u.sources.count) folders of \(u.name): names and sizes"))
            let r = TapeMerge.compare(u.sources, extraIgnorePatterns: options.extraIgnorePatterns, readContents: false,
                                      shouldContinue: { !self.cancelled })
            if r.stopped || cancelled { stop = true; return false }
            guard let why = r.refusal(name: u.name) else { return false }
            refused.append((u.name, why))
            onEvent(.status("Refused \(u.name): \(why)"))
            return true
        }
        return !stop && !cancelled
    }
}
