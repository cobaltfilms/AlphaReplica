import Foundation
import ReplicaHash
import ReplicaMHL

/// Hashes a tape already carries, read when its file list is (`TapeIndexer`, without reading the
/// files themselves): the ASC MHL histories (`ascmhl/` folders, as Hedge and AlphaReplica leave in
/// each card folder) and legacy MHLs (`*.mhl`, Canister, ShotPut, Silverstack). Only a file listed
/// with the same size gets a hash, and only one it has none of: a restore then compares what it
/// reads with them. A list that cannot be read is passed over and named (`Result.unreadable`).
///
/// The lists are read in the order they lie on the tape (`ltfs.startblock`) when LTFS says: each
/// one is a small file somewhere on the tape, and reading them in that order keeps the drive from
/// winding back and forth.
public enum TapeHashHarvest {
    public struct Result: Sendable {
        /// Lists read (ASC MHL generations count once per history).
        public var lists = 0
        /// Rows that got a hash from them.
        public var filled = 0
        public var unreadable: [(path: String, why: String)] = []
    }

    /// The folders holding an `ascmhl/` history, and the legacy `.mhl` files outside any `ascmhl/`.
    static func sources(_ rows: [TapeCatalog.FileRow]) -> (histories: [String], legacy: [String]) {
        var histories: Set<String> = [], legacy: [String] = []
        for r in rows {
            let parts = r.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if let i = parts.firstIndex(where: { $0.lowercased() == MHLHistory.folderName.lowercased() }), i < parts.count - 1 {
                histories.insert(parts[..<i].joined(separator: "/"))
            } else if r.path.lowercased().hasSuffix(".mhl"), r.size > 0 {
                legacy.append(r.path)
            }
        }
        return (histories.sorted(), legacy.sorted())
    }

    /// Fills `rows` (every file of the tape, as `TapeIndexer.list` gives it) from the lists on the
    /// tape mounted at `root`. `startBlock` gives a file's place on the tape (nil: unknown).
    /// `isCancelled` is asked between lists.
    public static func fill(_ rows: inout [TapeCatalog.FileRow], root: URL, startBlock: (String) -> Int? = { _ in nil },
                            isCancelled: () -> Bool = { false }, progress: (String) -> Void = { _ in }) throws -> Result {
        var out = Result()
        let (histories, legacy) = sources(rows)
        guard !histories.isEmpty || !legacy.isEmpty else { return out }
        var index: [String: Int] = [:]
        for (i, r) in rows.enumerated() { index[TapeCatalog.key(r.path)] = i }

        func give(_ path: String, size: UInt64, xxh64: String?, xxh128: String?) {
            guard let i = index[TapeCatalog.key(path)], rows[i].size == size else { return }
            var changed = false
            if rows[i].xxh64 == nil, let h = xxh64.flatMap(hex16) { rows[i].xxh64 = h; changed = true }
            if rows[i].xxh128 == nil, let h = xxh128.flatMap(hex32) { rows[i].xxh128 = h; changed = true }
            if changed { out.filled += 1 }
        }

        // A history: its folder's first generation file stands for its place on the tape.
        struct Source { var path: String; var isHistory: Bool; var block: Int? }
        var all: [Source] = []
        for h in histories {
            let first = rows.first { $0.path.hasPrefix((h.isEmpty ? "" : h + "/") + MHLHistory.folderName + "/") }?.path
            all.append(Source(path: h, isHistory: true, block: first.flatMap(startBlock)))
        }
        for l in legacy { all.append(Source(path: l, isHistory: false, block: startBlock(l))) }
        all.sort { a, b in
            if let x = a.block, let y = b.block, x != y { return x < y }
            if (a.block == nil) != (b.block == nil) { return a.block != nil }
            return a.path < b.path
        }

        var last = Date.distantPast
        for (n, s) in all.enumerated() {
            if isCancelled() { throw CancellationError() }
            if Date().timeIntervalSince(last) >= 1 { last = Date(); progress("reading the hash lists on the tape (\(n + 1) of \(all.count))") }
            if s.isHistory {
                let folder = s.path.isEmpty ? root : root.appendingPathComponent(s.path, isDirectory: true)
                do {
                    let history = try MHLHistory.load(root: folder)
                    for (p, e) in history.latestEntries() {
                        give(s.path.isEmpty ? p : s.path + "/" + p, size: e.size, xxh64: e.hash(.xxh64), xxh128: e.hash(.xxh128))
                    }
                    out.lists += 1
                } catch { out.unreadable.append((s.path.isEmpty ? MHLHistory.folderName : s.path + "/" + MHLHistory.folderName, "\(error)")) }
            } else {
                let here = (s.path as NSString).deletingLastPathComponent
                var entries: [(String, LegacyMHL.Weight)] = []
                do { try LegacyMHL.scan(url: root.appendingPathComponent(s.path)) { p, w in entries.append((p, w)) } }
                catch { out.unreadable.append((s.path, "\(error)")); continue }
                // A list names its files from its own folder (ShotPut, Hedge) or from the tape's root (Canister).
                for (p, w) in entries {
                    let clean = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let beside = here.isEmpty ? clean : here + "/" + clean
                    if index[TapeCatalog.key(beside)] != nil { give(beside, size: w.size, xxh64: w.xxh64, xxh128: nil) }
                    else { give(clean, size: w.size, xxh64: w.xxh64, xxh128: nil) }
                }
                out.lists += 1
            }
        }
        return out
    }

    static func hex16(_ s: String) -> String? { let t = s.lowercased(); return t.count == 16 && t.allSatisfy(\.isHexDigit) ? t : nil }
    static func hex32(_ s: String) -> String? { let t = s.lowercased(); return t.count == 32 && t.allSatisfy(\.isHexDigit) ? t : nil }
}

/// An xxh64 from another tool's list, compared with the one AlphaReplica computed (canonical:
/// big-endian hex, what `xxhsum` prints and MHL v1's `<xxhash64be>` holds). MHL v1 has a second
/// element, `<xxhash64>`, written in the other byte order by some tools, and some wrote the value in
/// decimal; Canister's lists, and Cockpit, which reads them, do not keep which one a value came from
/// (Paul, 2026-12-16: « fais ce qu'il faut »). The three forms of one 64-bit value are accepted;
/// any other value is a mismatch. A false match stays a 2⁻⁶⁴ chance per form.
public enum XXH64Forms {
    public enum Match: Equatable, Sendable { case canonical, byteSwapped, decimal, none }

    public static func match(expected: String, computed: String) -> Match {
        let want = expected.trimmingCharacters(in: .whitespaces).lowercased(), got = computed.lowercased()
        if want == got { return .canonical }
        guard got.count == 16, let value = UInt64(got, radix: 16) else { return .none }
        if want.count == 16, let w = UInt64(want, radix: 16), w == value.byteSwapped { return .byteSwapped }
        if want.allSatisfy(\.isNumber), want.count <= 20, let d = UInt64(want), d == value { return .decimal }
        return .none
    }

    public static func same(expected: String, computed: String) -> Bool { match(expected: expected, computed: computed) != .none }
}
