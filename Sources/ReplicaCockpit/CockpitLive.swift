import Foundation
import ReplicaTape

/// The planner's catalogue consulted live (docs/bridge.md § 1c, Paul, 2026-12-16: "c'est Cockpit la
/// référence"): FIND & RESTORE searches and browses the planner's volumes as it needs them, and a
/// restore fetches the files of what was ticked, with their hashes, when it is queued. Nothing of
/// it is written into AlphaReplica's catalogue.
public enum CockpitLive {
    /// An entry a search found: a folder (it stands for all it holds), a file, or a folded sequence.
    public struct Hit: Decodable, Equatable, Hashable, Sendable {
        public var volume: String
        public var path: String
        public var folder: Bool
        public var size: UInt64?
        /// A folded image sequence (`Plan.[######].dpx`): the number of frame files.
        public var images: Int?
        public init(volume: String, path: String, folder: Bool, size: UInt64? = nil, images: Int? = nil) {
            self.volume = volume; self.path = path; self.folder = folder; self.size = size; self.images = images
        }
    }

    public struct Hits: Decodable, Equatable, Sendable {
        public var hits: [Hit]
        /// The planner has more than it gave.
        public var more: Bool
        public init(hits: [Hit], more: Bool) { self.hits = hits; self.more = more }
    }

    /// What a folder holds, as the planner lists it.
    public struct Entry: Decodable, Equatable, Hashable, Sendable {
        public var name: String
        public var folder: Bool
        /// A folder's files at any depth, a sequence's frames, 1 for a file.
        public var files: Int
        public var bytes: UInt64?
        public init(name: String, folder: Bool, files: Int, bytes: UInt64?) {
            self.name = name; self.folder = folder; self.files = files; self.bytes = bytes
        }
    }

    public struct Listing: Decodable, Equatable, Sendable {
        public var volume: String
        public var path: String
        public var entries: [Entry]
        public init(volume: String, path: String, entries: [Entry]) { self.volume = volume; self.path = path; self.entries = entries }
    }

    /// The planner's side: over HTTP, or a stand-in in tests and the self-test.
    public protocol Source: CockpitCatalogue.Source {
        func search(_ text: String, volume: String?, limit: Int) async throws -> Hits
        func folder(volume: String, path: String) async throws -> Listing
        /// One page of the lines of one entry (`under` empty: the whole volume, § 1b's call).
        func page(volume: String, under: String, page: String?) async throws -> CockpitCatalogue.Page
    }

    /// The planner searches names of three characters or more (its trigram index).
    public static let minimumQuery = 3
    public static let maximumQuery = 200

    /// Every line of one entry, all its pages. The list changed while read (409): read again once.
    public static func files(from source: Source, volume: String, under: String,
                             isCancelled: @Sendable () -> Bool = { false }) async throws -> [CockpitCatalogue.Line] {
        var attempts = 0
        while true {
            attempts += 1
            do {
                var lines: [CockpitCatalogue.Line] = [], next: String? = nil, fingerprint: String?
                repeat {
                    if isCancelled() { throw CancellationError() }
                    let p = try await source.page(volume: volume, under: under, page: next)
                    if let f = fingerprint, f != p.fingerprint { throw CockpitCatalogue.Changed() }
                    fingerprint = p.fingerprint
                    lines += p.files
                    next = p.next
                } while next != nil
                return lines
            } catch is CockpitCatalogue.Changed where attempts < 2 { continue }
        }
    }

    /// The lines as catalogue rows of `tape` (what a restore checks the files against). A path that
    /// is not a valid relative path is left out (docs/bridge.md § 1b); a size the planner does not
    /// know is 0, as for a Canister catalogue without hash lists.
    public static func rows(_ lines: [CockpitCatalogue.Line], tape: String) -> [TapeCatalog.FileRow] {
        var seen = Set<String>()
        return lines.compactMap { l in
            let p = TapeTree.clean(l.path)
            guard !p.isEmpty, !p.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  !p.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
                  seen.insert(TapeCatalog.key(p)).inserted else { return nil }
            return TapeCatalog.FileRow(tape: tape, path: p, size: l.size ?? 0, modified: l.mtime,
                                       xxh64: l.xxh64?.lowercased(), xxh128: l.xxh128?.lowercased())
        }
    }

    /// Whether the planner answers the live calls (a planner that only knows § 1b answers 404 to
    /// `folder`): the root of one volume it lists is asked for.
    public static func answersLive(_ source: Source, volumes: [CockpitCatalogue.Volume]) async -> Bool {
        guard let v = volumes.first else { return false }
        do { _ = try await source.folder(volume: v.name, path: ""); return true } catch { return false }
    }
}

extension CockpitCatalogue.HTTP: CockpitLive.Source {
    public func search(_ text: String, volume: String?, limit: Int) async throws -> CockpitLive.Hits {
        var q = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: String(limit))]
        if let volume { q.append(URLQueryItem(name: "volume", value: volume)) }
        return try CockpitCatalogue.decoder.decode(CockpitLive.Hits.self, from: try await get("api/replica/catalogue/search", query: q))
    }

    public func folder(volume: String, path: String) async throws -> CockpitLive.Listing {
        var q = [URLQueryItem(name: "volume", value: volume)]
        if !path.isEmpty { q.append(URLQueryItem(name: "path", value: path)) }
        return try CockpitCatalogue.decoder.decode(CockpitLive.Listing.self, from: try await get("api/replica/catalogue/folder", query: q))
    }

    public func page(volume: String, under: String, page: String?) async throws -> CockpitCatalogue.Page {
        var q = [URLQueryItem(name: "volume", value: volume)]
        if !under.isEmpty { q.append(URLQueryItem(name: "under", value: under)) }
        if let page { q.append(URLQueryItem(name: "page", value: page)) }
        return try CockpitCatalogue.decoder.decode(CockpitCatalogue.Page.self, from: try await get("api/replica/catalogue/files", query: q))
    }
}

extension CockpitLive {
    /// Origin of a tape consulted live in the planner (FIND & RESTORE's pill): not a catalogue row.
    public static let origin = "cockpit-live"

    /// The LTFS volume name a planner's volume is read under: its name without the "(ltfs)" a
    /// NeoFinder catalogue added (Paul, 2026-12-16: `…_024(ltfs)` is the tape `…_024`). A restore
    /// asks for, and checks in the drive, that name.
    public static func ltfsName(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespaces)
        if let r = n.range(of: "(ltfs)", options: [.caseInsensitive, .backwards, .anchored]) {
            n = String(n[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return n.isEmpty ? name : n
    }

    /// A planner's LTO volume as FIND & RESTORE lists tapes.
    public static func tape(_ v: CockpitCatalogue.Volume) -> TapeCatalog.Tape {
        TapeCatalog.Tape(name: v.name, generation: v.generation, capacity: 0, used: v.bytes, fileCount: v.files, origin: origin,
                         location: "", updated: v.catalogued ?? Date(timeIntervalSince1970: 0), formatted: nil)
    }

    /// What a restore reads from a planner's volume and checks: for each ticked item, its lines
    /// (`files?under=`). A folder is read whole; the whole volume, by its top folders and root files;
    /// a file, itself; a folded sequence, its frames.
    public static func restorePlan(_ parts: [(item: RestoreSelection.Item, rows: [TapeCatalog.FileRow])])
        -> (paths: [String], files: [TapeCatalog.FileRow]) {
        var paths: [String] = [], files: [TapeCatalog.FileRow] = [], seen = Set<String>()
        for (item, rows) in parts.sorted(by: { $0.item.path < $1.item.path }) {
            if item.isFolder && item.path.isEmpty {
                let tree = TapeTree(tape: item.tape, rows: rows)
                paths += tree.folders(in: "").map(\.path) + tree.files(in: "").map(\.path)
            } else if item.isFolder {
                paths.append(item.path)
            } else {
                paths += rows.map(\.path)
            }
            for r in rows where seen.insert(TapeCatalog.key(r.path)).inserted { files.append(r) }
        }
        return (paths, files)
    }

    /// The rows a planner's folder listing shows, as FIND & RESTORE draws them: folders (with what
    /// they hold), then files and folded sequences.
    public static func rows(of listing: CockpitLive.Listing, tape: String) -> (folders: [TapeTree.Folder], files: [TapeCatalog.FileRow]) {
        func join(_ name: String) -> String { listing.path.isEmpty ? name : listing.path + "/" + name }
        let folders = listing.entries.filter(\.folder).map { TapeTree.Folder(name: $0.name, path: join($0.name), bytes: $0.bytes ?? 0, files: $0.files) }
        let files = listing.entries.filter { !$0.folder }.map {
            TapeCatalog.FileRow(tape: tape, path: join($0.name), size: $0.bytes ?? 0, modified: nil, xxh64: nil, xxh128: nil)
        }
        return (folders, files)
    }
}
