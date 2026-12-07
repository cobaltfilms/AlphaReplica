import Foundation
import ReplicaHash
import ReplicaMHL

/// Reads what Hedge Canister knows about its tapes, so the catalogue is complete
/// from the day AlphaReplica takes over:
///
/// - `Catalogs/<tape>[ (YYMMDD)]/…` — the tape's full tree as empty stub files
///   (0 bytes, modification date kept). A tape catalogued several times has
///   several folders; the most recent date wins. `.history` folders are skipped.
/// - `Media Hash Lists/*.mhl` — legacy MHLs with `<tapeinfo><name>` and, per file,
///   its path relative to the tape root, size, date and xxhash64 — the weights the
///   tree does not carry.
///
/// Same reading as Cockpit's `canister.ts`, which this replaces on the archive Mac.
public enum CanisterImport {
    public struct Summary: Sendable {
        public var tapes: [String] = []
        public var files = 0
        public var filesWithoutSize = 0
        public var hashLists = 0
        /// Tapes AlphaReplica formatted or erased after Canister catalogued them: their Canister files are gone.
        public var skipped: [String] = []
    }

    static let noise: Set<String> = ["Icon", "Icon\r", ".DS_Store", ".neofinder.abemeda.volinfo.xml"]

    /// Comparable form of a tape name, the way Cockpit matches them: letters and digits only,
    /// parentheses and "!FAIL!" dropped, the trailing number on three digits ("ARCLTO7_29(ltfs)" ≡ "arclto7029").
    static func key(_ name: String) -> String {
        var t = name.lowercased().replacingOccurrences(of: #"\(.*?\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "!fail!", with: " ")
        t = t.map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined()
        t = t.trimmingCharacters(in: .whitespaces)
        if let r = t.range(of: #"(\d+)$"#, options: .regularExpression) {
            let n = String(t[r]); t.replaceSubrange(r, with: String(repeating: "0", count: max(0, 3 - n.count)) + n)
        }
        return t.replacingOccurrences(of: " ", with: "")
    }

    /// Tapes a hash-list file name mentions: "Canister Media Hash List - <date> - <n> folders - ARCLTO8_116.mhl",
    /// or "… - ARCLTO8_060 - PROJECTS.mhl" for a restore. Title and date are skipped.
    static func tapesMentioned(in fileName: String, keys: Set<String>) -> [String] {
        let parts = fileName.replacingOccurrences(of: ".mhl", with: "", options: [.caseInsensitive, .anchored, .backwards]).components(separatedBy: " - ")
        return parts.dropFirst(2).map { key($0.trimmingCharacters(in: .whitespaces)) }.filter { keys.contains($0) }
    }

    /// `canisterFolder` is Canister's data folder (it contains `Catalogs` and `Media Hash Lists`).
    /// One tape at a time — its tree, then only the hash lists that name it — so memory stays small
    /// on archives with 1.5 GB of lists.
    public static func run(canisterFolder: URL, into catalog: TapeCatalog, padDigits: Int? = nil,
                           only: ((String) -> Bool)? = nil, progress: ((String) -> Void)? = nil) throws -> Summary {
        var summary = Summary()
        let fm = FileManager.default
        let catalogs = canisterFolder.appendingPathComponent("Catalogs")
        let lists = canisterFolder.appendingPathComponent("Media Hash Lists")

        // The most recent catalogue folder per tape.
        var chosen: [String: (folder: String, date: String)] = [:]
        for n in (try? fm.contentsOfDirectory(atPath: catalogs.path)) ?? [] where !n.hasSuffix(".history") && !n.hasPrefix(".") {
            let tape = TapeName.normalize(n, padDigits: padDigits)
            if let only, !only(tape) { continue }
            let date = n.range(of: #"\((\d{6})\)\s*$"#, options: .regularExpression).map { String(n[$0]) } ?? ""
            if let prev = chosen[tape], prev.date > date || (prev.date == date && prev.folder > n) { continue }
            chosen[tape] = (n, date)
        }
        let byKey = Dictionary(chosen.keys.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })

        // Which lists belong to which tape: by file name, else by the <tapeinfo> header.
        var listsOf: [String: [URL]] = [:]
        for n in ((try? fm.contentsOfDirectory(atPath: lists.path)) ?? []).sorted() where n.lowercased().hasSuffix(".mhl") {
            let u = lists.appendingPathComponent(n)
            var tapes = tapesMentioned(in: n, keys: Set(byKey.keys)).compactMap { byKey[$0] }
            if tapes.isEmpty, let t = LegacyMHL.tapeName(url: u), let tape = byKey[key(t)] { tapes = [tape] }
            for t in tapes { listsOf[t, default: []].append(u) }
        }

        // When AlphaReplica formatted each tape, or erased it under another name (the tape is gone).
        var formatted = Dictionary(((try? catalog.tapes()) ?? []).compactMap { t in t.formatted.map { (t.name, $0) } }, uniquingKeysWith: { a, _ in a })
        for e in (try? catalog.erasedTapes()) ?? [] { formatted[e.name] = max(formatted[e.name] ?? .distantPast, e.erased) }
        for (tape, c) in chosen.sorted(by: { $0.key < $1.key }) {
          // A catalogue older than AlphaReplica's format of that tape lists files the format destroyed.
          if let f = formatted[tape], !isAfter(catalogueDay: c.date, folder: catalogs.appendingPathComponent(c.folder), format: f) {
              summary.skipped.append(tape)
              progress?("\(tape): skipped, formatted or erased by AlphaReplica after this catalogue")
              continue
          }
          // Foundation temporaries (mapped lists, bridged strings) are released after each tape,
          // not at the end of a 190-tape import.
          try autoreleasepool {
            var weights: [String: LegacyMHL.Weight] = [:]
            for u in listsOf[tape] ?? [] {
                // Lists naming several tapes (restores) carry only their own tape's files under <tapeinfo>.
                if (listsOf[tape]?.count ?? 0) > 0, let t = LegacyMHL.tapeName(url: u), key(t) != key(tape) { continue }
                try? LegacyMHL.scan(url: u) { path, w in weights[path] = w }
                summary.hashLists += 1
            }
            let root = catalogs.appendingPathComponent(c.folder)
            var rows: [TapeCatalog.FileRow] = []
            Stubs.walk(root) { rel, mtime in
                let name = (rel as NSString).lastPathComponent
                if noise.contains(name) { return }
                let e = weights[rel]
                if e == nil { summary.filesWithoutSize += 1 }
                rows.append(TapeCatalog.FileRow(tape: tape, path: rel, size: e?.size ?? 0, modified: e?.modified ?? mtime,
                                                xxh64: e?.xxh64, xxh128: nil))
            }
            let gen = TapeName.generation(tape)
            // A tape AlphaReplica has written to stays AlphaReplica's, and the sizes and hashes it
            // recorded are never replaced by Canister's (which may have none).
            try catalog.upsertTape(tape, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: "canister")
            try catalog.addFiles(rows, mode: .keepKnown)
            summary.tapes.append(tape)
            summary.files += rows.count
            progress?("\(tape): \(rows.count) files, \((listsOf[tape] ?? []).count) hash lists")
          }
        }
        return summary
    }

    /// Whether Canister made the catalogue after AlphaReplica's format at `format` (an instant). The
    /// folder's " (YYMMDD)" is a day on the Mac's calendar, not an instant: a day before or after the
    /// format's own day decides; on that very day the folder's modification time does, when it is
    /// that day; otherwise the catalogue counts as older (bringing back files a format destroyed is
    /// worse than missing some: an index job, `docs/bridge.md` § 7b, lists them again).
    static func isAfter(catalogueDay suffix: String, folder: URL, format: Date, calendar: Calendar = .current) -> Bool {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
        let digits = suffix.filter(\.isNumber)
        guard digits.count == 6, let yy = Int(digits.prefix(2)), let mm = Int(digits.dropFirst(2).prefix(2)), let dd = Int(digits.suffix(2)),
              let day = calendar.date(from: DateComponents(year: 2000 + yy, month: mm, day: dd)) else {
            return mtime.map { $0 > format } ?? false
        }
        let formatDay = calendar.startOfDay(for: format)
        if day != formatDay { return day > formatDay }
        if let mtime, calendar.isDate(mtime, inSameDayAs: day) { return mtime > format }
        return false
    }
}

/// Fast walk of a catalogue tree of empty stub files (fts, physical, no stat beyond lstat).
enum Stubs {
    static func walk(_ root: URL, visit: (String, Date?) -> Void) {
        let base = root.standardizedFileURL.path
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(base), nil]
        defer { free(paths[0]) }
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(fts) }
        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            let path = String(cString: ent.pointee.fts_path)
            let name = (path as NSString).lastPathComponent
            if info == FTS_D && (name.hasSuffix(".history") || (name.hasPrefix(".") && path != base)) { fts_set(fts, ent, FTS_SKIP); continue }
            guard info == FTS_F, path.count > base.count + 1, !name.hasPrefix(".") else { continue }
            let rel = String(path.dropFirst(base.count + 1))
            let st = ent.pointee.fts_statp.pointee
            visit(rel, Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)))
        }
    }
}
