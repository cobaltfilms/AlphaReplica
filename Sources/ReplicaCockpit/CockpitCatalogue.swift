import Foundation
import ReplicaTape

/// The planner's catalogue of its LTO tapes and archive disks (docs/bridge.md § 1b), read so a tape
/// AlphaReplica never wrote nor indexed (a Canister-era tape) can be restored from FIND & RESTORE
/// with the hashes the planner knows. Read-only on the planner's side; the bridge's address and token.
public struct CockpitCatalogue: Sendable {
    public struct Volume: Decodable, Equatable, Sendable {
        public var name: String
        /// "lto" or "disk"; anything else is passed over.
        public var kind: String
        public var generation: Int?
        public var files: Int
        public var bytes: UInt64
        public var fingerprint: String
        /// When the planner last read the volume's content.
        public var catalogued: Date?
        public init(name: String, kind: String, generation: Int?, files: Int, bytes: UInt64, fingerprint: String, catalogued: Date?) {
            self.name = name; self.kind = kind; self.generation = generation; self.files = files; self.bytes = bytes
            self.fingerprint = fingerprint; self.catalogued = catalogued
        }
    }

    public struct Line: Decodable, Equatable, Sendable {
        public var path: String
        public var size: UInt64?
        public var mtime: Date?
        public var xxh64: String?
        public var xxh128: String?
        public init(path: String, size: UInt64?, mtime: Date?, xxh64: String?, xxh128: String?) {
            self.path = path; self.size = size; self.mtime = mtime; self.xxh64 = xxh64; self.xxh128 = xxh128
        }
    }

    public struct Page: Decodable, Sendable {
        public var volume: String
        public var fingerprint: String
        public var files: [Line]
        public var next: String?
        public init(volume: String, fingerprint: String, files: [Line], next: String?) {
            self.volume = volume; self.fingerprint = fingerprint; self.files = files; self.next = next
        }
    }

    /// Where the pages come from: the planner over HTTP, or a test double.
    public protocol Source: Sendable {
        func volumes() async throws -> [Volume]
        func page(volume: String, page: String?) async throws -> Page
    }

    /// The planner over HTTP (`GET api/replica/catalogue`, `GET api/replica/catalogue/files`).
    public struct HTTP: Source {
        public var baseURL: URL
        public var token: String?
        public var session: URLSession
        /// The longest answer taken (a page of 5,000 lines is about 1 MB).
        public static let maxAnswer = 32 << 20

        public init(baseURL: URL, token: String?, session: URLSession = .shared) {
            self.baseURL = baseURL; self.token = token; self.session = session
        }

        func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
            var c = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
            if !query.isEmpty { c.queryItems = query }
            var r = URLRequest(url: c.url!)
            r.timeoutInterval = 60
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token, !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, resp) = try await session.data(for: r)
            if let h = resp as? HTTPURLResponse, h.url?.host != baseURL.host {
                throw CockpitBridge.Refusal(code: h.statusCode, message: "redirected to another server (\(h.url?.host ?? "?")): not followed")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                if code == 409 { throw Changed() }
                if code == 503 {
                    let wait = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                    throw StillCounting(retryAfter: wait)
                }
                throw CockpitBridge.Refusal(code: code, message: String(decoding: data.prefix(200), as: UTF8.self))
            }
            guard data.count <= Self.maxAnswer else { throw ImportError("the planner's answer is larger than \(Self.maxAnswer >> 20) MB") }
            return data
        }

        public func volumes() async throws -> [Volume] {
            struct Envelope: Decodable { var volumes: [Volume] }
            return try CockpitCatalogue.decoder.decode(Envelope.self, from: try await get("api/replica/catalogue")).volumes
        }

        public func page(volume: String, page: String?) async throws -> Page {
            var q = [URLQueryItem(name: "volume", value: volume)]
            if let page { q.append(URLQueryItem(name: "page", value: page)) }
            return try CockpitCatalogue.decoder.decode(Page.self, from: try await get("api/replica/catalogue/files", query: q))
        }
    }

    /// The volume's list changed while it was being read (409, or another fingerprint on a page).
    public struct Changed: Error, CustomStringConvertible { public var description: String { "its catalogue changed while it was read" } }

    /// 503: the planner is still counting a volume's files (its first list after a new catalogue);
    /// nothing is imported, nothing removed. Try again after `retryAfter` seconds.
    public struct StillCounting: Error, CustomStringConvertible {
        public var retryAfter: Int?
        public var description: String {
            "Cockpit is still counting its catalogue; try again in \(retryAfter.map { max(1, ($0 + 59) / 60) } ?? 2) min"
        }
    }

    public struct ImportError: Error, CustomStringConvertible {
        public var description: String
        public init(_ d: String) { description = d }
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            if let date = CockpitBridge.parseISO8601(text) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected an ISO 8601 date, got \(text)")
        }
        return d
    }
}

/// Imports the planner's catalogue into AlphaReplica's (docs/bridge.md § 1b). Only LTO tapes for
/// now: disks are counted and passed over (FIND & RESTORE restores from a drive).
public enum CockpitCatalogueImport {
    public static let source = "cockpit"
    public static let origin = "cockpit"
    /// Lines a page may hold (the contract's 5,000, with room).
    static let maxLines = 10_000

    public struct Summary: Sendable {
        /// Tapes read and recorded, with what that did.
        public var imported: [(tape: String, files: Int, outcome: TapeCatalog.ImportOutcome)] = []
        /// Tapes whose fingerprint was the one imported last: not read again.
        public var unchanged = 0
        /// Tapes not imported on purpose (formatted or erased by AlphaReplica since the planner read them).
        public var skipped: [(tape: String, why: String)] = []
        /// Tapes that could not be imported; left as they were.
        public var failed: [(tape: String, why: String)] = []
        /// Tapes of origin cockpit the planner no longer lists, removed from the catalogue.
        public var removed: [String] = []
        /// Disks listed by the planner (not imported yet).
        public var disks = 0
        public var files: Int { imported.reduce(0) { $0 + $1.files } }
    }

    /// Reads the list, then every LTO tape whose fingerprint changed, one tape at a time; each tape is
    /// recorded only once read whole and checked. `progress` is told what happens, line by line.
    /// A cancel stops between pages; what was recorded stays.
    public static func run(from planner: CockpitCatalogue.Source, into catalog: TapeCatalog,
                           isCancelled: @escaping @Sendable () -> Bool = { false },
                           progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Summary {
        var s = Summary()
        let volumes = try await planner.volumes()
        try checkList(volumes)
        let tapes = volumes.filter { $0.kind == "lto" }
        s.disks = volumes.filter { $0.kind == "disk" }.count
        let known = try catalog.importedFingerprints(source: source)
        let local = Dictionary(try catalog.tapes().map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let erased = Dictionary(try catalog.erasedTapes().map { ($0.name, $0.erased) }, uniquingKeysWith: { a, _ in a })
        progress("Cockpit lists \(tapes.count) tape\(tapes.count == 1 ? "" : "s")\(s.disks > 0 ? " and \(s.disks) disk\(s.disks == 1 ? "" : "s") (disks are not imported yet)" : "")")
        for v in tapes.sorted(by: { $0.name < $1.name }) {
            if isCancelled() { throw CancellationError() }
            if let why = skipReason(v, formatted: local[v.name]?.formatted, erased: erased[v.name]) {
                s.skipped.append((v.name, why)); progress("\(v.name): skipped, \(why)"); continue
            }
            if known[v.name] == v.fingerprint, local[v.name] != nil { s.unchanged += 1; continue }
            do {
                let rows = try await read(v, from: planner, isCancelled: isCancelled, progress: progress)
                let outcome = try catalog.recordImportedVolume(v.name, rows: rows, generation: v.generation ?? TapeName.generation(v.name),
                                                               origin: origin, source: source, fingerprint: v.fingerprint)
                s.imported.append((v.name, rows.count, outcome))
                progress("\(v.name): \(rows.count) files\(outcome == .completed ? " (written by AlphaReplica: completed, nothing changed)" : "")")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                s.failed.append((v.name, "\(error)")); progress("\(v.name): not imported, \(error)")
            }
        }
        // An empty list is more likely a planner's fault than every tape retired: nothing removed then.
        if !volumes.isEmpty { s.removed = try catalog.removeImportedVolumes(origin: origin, source: source, keeping: Set(tapes.map(\.name))) }
        for t in s.removed { progress("\(t): no longer in Cockpit's catalogue, removed") }
        return s
    }

    /// Why a tape is not imported: AlphaReplica formatted or erased it after the planner read it (its
    /// files are gone). Without a date from the planner, any format AlphaReplica recorded counts.
    static func skipReason(_ v: CockpitCatalogue.Volume, formatted: Date?, erased: Date?) -> String? {
        if let e = erased, v.catalogued.map({ $0 < e }) ?? true { return "AlphaReplica erased it after Cockpit catalogued it" }
        if let f = formatted, v.catalogued.map({ $0 < f }) ?? true { return "AlphaReplica formatted it after Cockpit catalogued it" }
        return nil
    }

    static func checkList(_ volumes: [CockpitCatalogue.Volume]) throws {
        var names: Set<String> = []
        for v in volumes {
            guard TapeName.isSafe(v.name) else { throw CockpitCatalogue.ImportError("the planner lists a volume with an unusable name “\(v.name)”") }
            guard names.insert(v.name).inserted else { throw CockpitCatalogue.ImportError("the planner lists \(v.name) twice") }
            guard v.fingerprint.count <= 200, v.files >= 0 else { throw CockpitCatalogue.ImportError("the planner's entry for \(v.name) is malformed") }
        }
    }

    /// Every page of one tape, checked; read again from the start once if its list changed meanwhile.
    static func read(_ v: CockpitCatalogue.Volume, from planner: CockpitCatalogue.Source,
                     isCancelled: @Sendable () -> Bool, progress: @Sendable (String) -> Void) async throws -> [TapeCatalog.FileRow] {
        do { return try await readOnce(v, from: planner, isCancelled: isCancelled, progress: progress) }
        catch is CockpitCatalogue.Changed {
            progress("\(v.name): its catalogue changed while it was read, reading it again")
            return try await readOnce(v, from: planner, isCancelled: isCancelled, progress: progress)
        }
    }

    static func readOnce(_ v: CockpitCatalogue.Volume, from planner: CockpitCatalogue.Source,
                         isCancelled: @Sendable () -> Bool, progress: @Sendable (String) -> Void) async throws -> [TapeCatalog.FileRow] {
        var rows: [TapeCatalog.FileRow] = []
        rows.reserveCapacity(v.files)
        var bytes: UInt64 = 0
        var token: String? = nil
        var seenTokens: Set<String> = []
        // Every page but the last holds a line: never more pages than lines, plus one.
        let maxPages = v.files + 2
        var pages = 0
        var last = Date()
        repeat {
            if isCancelled() { throw CancellationError() }
            let p = try await planner.page(volume: v.name, page: token)
            pages += 1
            guard p.volume == v.name else { throw CockpitCatalogue.ImportError("the planner answered for \(p.volume)") }
            guard p.fingerprint == v.fingerprint else { throw CockpitCatalogue.Changed() }
            guard p.files.count <= maxLines else { throw CockpitCatalogue.ImportError("a page holds \(p.files.count) lines") }
            for l in p.files {
                try checkPath(l.path)
                rows.append(TapeCatalog.FileRow(tape: v.name, path: l.path, size: l.size ?? 0, modified: l.mtime,
                                                xxh64: hex(l.xxh64, 16, l.path, "xxh64"), xxh128: hex(l.xxh128, 32, l.path, "xxh128")))
                bytes &+= l.size ?? 0
            }
            guard rows.count <= v.files else { throw CockpitCatalogue.ImportError("more lines than the \(v.files) announced") }
            if let n = p.next {
                guard seenTokens.insert(n).inserted, pages < maxPages else { throw CockpitCatalogue.ImportError("the pages do not end") }
            }
            token = p.next
            if Date().timeIntervalSince(last) >= 2 { last = Date(); progress("\(v.name): \(rows.count) of \(v.files) files read") }
        } while token != nil
        guard rows.count == v.files, bytes == v.bytes else {
            throw CockpitCatalogue.ImportError("\(rows.count) files of \(bytes) bytes read, the list announced \(v.files) of \(v.bytes)")
        }
        return rows
    }

    /// A path relative to the volume root: not empty, no leading "/", no "." or "..", no empty name,
    /// no control character. A planner's path is outside input: a restore builds a destination from it.
    static func checkPath(_ path: String) throws {
        let bad = path.isEmpty || path.hasPrefix("/")
            || path.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
            || path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
        if bad { throw CockpitCatalogue.ImportError("unusable path “\(path.unicodeScalars.map { $0.value < 0x20 ? "?" : String($0) }.joined())”") }
    }

    static func hex(_ s: String?, _ n: Int, _ path: String, _ what: String) -> String? {
        guard let s else { return nil }
        // A malformed hash is dropped, not trusted: the file is then restored unverified, never refused.
        return s.count == n && s.allSatisfy(\.isHexDigit) ? s.lowercased() : nil
    }
}
