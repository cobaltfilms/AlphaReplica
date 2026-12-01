import Foundation
import ReplicaHash

/// MHL v1 ("legacy" MHL, 1.0/1.1), as written by Hedge Canister, ShotPut, Silverstack…
/// One `<hash>` per file with `<file>`, `<size>`, `<lastmodificationdate>` and a hash
/// element (`xxhash64be`, `xxhash64`, `md5`, `sha1`). Canister adds `<tapeinfo><name>`.
public struct LegacyMHL: Sendable {
    public struct Entry: Sendable, Equatable {
        public var path: String
        public var size: UInt64
        public var modified: Date?
        /// Normalised to AlphaReplica's names: xxhash64be/xxhash64 → xxh64, md5, sha1.
        public var hashes: [HashAlgorithm: String]
    }

    public var tapeName: String?
    public var tool: String?
    public var entries: [Entry]

    public static func read(url: URL) throws -> LegacyMHL { try read(data: Data(contentsOf: url), name: url.lastPathComponent) }

    public static func read(data: Data, name: String = "mhl") throws -> LegacyMHL {
        let d = Delegate()
        let p = XMLParser(data: data)
        p.delegate = d
        guard p.parse(), d.sawRoot else { throw MHLReadError.malformed(name, p.parserError?.localizedDescription ?? "no <hashlist>") }
        return LegacyMHL(tapeName: d.tape?.isEmpty == false && d.tape != "-" ? d.tape : nil, tool: d.tool, entries: d.entries)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var sawRoot = false
        var tape: String?, tool: String?
        var entries: [Entry] = []
        var stack: [String] = []
        var text = ""
        var cur: Entry?

        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            stack.append(n); text = ""
            if n == "hashlist" { sawRoot = true }
            if n == "hash" { cur = Entry(path: "", size: 0, modified: nil, hashes: [:]) }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = stack.count >= 2 ? stack[stack.count - 2] : ""
            defer { stack.removeLast(); text = "" }
            if parent == "tapeinfo" && n == "name" { tape = v; return }
            if parent == "creatorinfo" && n == "tool" { tool = v; return }
            guard cur != nil else { return }
            switch n {
            case "file": cur!.path = LegacyMHL.decodePath(v)
            // A size no file can have (Canister lists occasionally hold garbage) is treated as unknown.
            case "size": cur!.size = UInt64(v).flatMap { $0 < (1 << 56) ? $0 : nil } ?? 0
            case "lastmodificationdate": cur!.modified = MHLDate.parse(v)
            case "xxhash64be", "xxhash64", "xxh64": cur!.hashes[.xxh64] = v.lowercased()
            case "xxh128", "xxhash128": cur!.hashes[.xxh128] = v.lowercased()
            case "md5": cur!.hashes[.md5] = v.lowercased()
            case "sha1": cur!.hashes[.sha1] = v.lowercased()
            case "hash":
                if let e = cur, !e.path.isEmpty { entries.append(e) }
                cur = nil
            default: break
            }
        }
    }
}

// MARK: - Fast scanner for very large lists

extension LegacyMHL {
    /// What the tape catalogue needs from one `<hash>` entry.
    public struct Weight: Sendable {
        public var size: UInt64
        public var modified: Date?
        public var xxh64: String?
    }

    /// The tape name from `<tapeinfo><name>` — reads only the beginning of the file.
    public static func tapeName(url: URL) -> String? {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? h.close() }
        let head = String(decoding: h.readData(ofLength: 16384), as: UTF8.self)
        guard let a = head.range(of: "<tapeinfo>"), let n1 = head.range(of: "<name>", range: a.upperBound..<head.endIndex),
              let n2 = head.range(of: "</name>", range: n1.upperBound..<head.endIndex) else { return nil }
        let v = head[n1.upperBound..<n2.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty || v == "-" ? nil : v
    }

    /// Stream a legacy MHL without an XML parser: memory-mapped bytes, `<hash>` blocks, four fields.
    /// Hundreds of MB per second; Canister's lists reach 140 MB each and 1.5 GB in all.
    public static func scan(url: URL, visit: (String, Weight) -> Void) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let n = raw.count
            func find(_ pat: StaticString, from: Int, to: Int) -> Int? {
                let p = pat.utf8Start, m = pat.utf8CodeUnitCount
                var i = from
                while i + m <= to {
                    guard let hit = memchr(base + i, Int32(p[0]), to - i - m + 1) else { return nil }
                    let j = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    if memcmp(base + j, p, m) == 0 { return j }
                    i = j + 1
                }
                return nil
            }
            func field(_ open: StaticString, _ close: StaticString, _ a: Int, _ b: Int) -> String? {
                guard let s = find(open, from: a, to: b) else { return nil }
                let start = s + open.utf8CodeUnitCount
                guard let e = find(close, from: start, to: b) else { return nil }
                return String(decoding: UnsafeBufferPointer(start: base + start, count: e - start), as: UTF8.self)
            }
            var i = 0
            while let s = find("<hash>", from: i, to: n), let e = find("</hash>", from: s, to: n) {
                i = e + 7
                guard let rawPath = field("<file>", "</file>", s, e) else { continue }
                let path = decodePath(unescape(rawPath.trimmingCharacters(in: .whitespacesAndNewlines)))
                let parsed: UInt64? = field("<size>", "</size>", s, e).flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
                let size: UInt64 = parsed.flatMap { $0 < (1 << 56) ? $0 : nil } ?? 0
                let date = field("<lastmodificationdate>", "</lastmodificationdate>", s, e).flatMap { fastDate($0) }
                let xx = (field("<xxhash64be>", "</xxhash64be>", s, e) ?? field("<xxhash64>", "</xxhash64>", s, e))?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                visit(path, Weight(size: size, modified: date, xxh64: xx))
            }
        }
    }

    /// Canister writes paths with LTFS's percent-encoding of characters a tape cannot hold
    /// ("_LOGO_NL_V2%3AFINAL"); its catalogue trees and the files on disk use the decoded name.
    public static func decodePath(_ s: String) -> String {
        guard s.contains("%") else { return s }
        return s.removingPercentEncoding ?? s
    }

    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// "2026-09-13T09:56:11Z" / "+02:00" without a formatter per call.
    static func fastDate(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let u = Array(t.utf8)
        guard u.count >= 19 else { return nil }
        func num(_ a: Int, _ b: Int) -> Int? {
            var v = 0
            for k in a..<b { let c = Int(u[k]) - 48; guard c >= 0 && c <= 9 else { return nil }; v = v * 10 + c }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 7), let d = num(8, 10), let h = num(11, 13), let mi = num(14, 16), let se = num(17, 19) else { return nil }
        var comps = DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: se)
        var offset = 0
        if let k = u[19...].firstIndex(where: { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }), u.count >= k + 6,
           let oh = num(k + 1, k + 3), let om = num(k + 4, k + 6) {
            offset = (oh * 3600 + om * 60) * (u[k] == UInt8(ascii: "-") ? -1 : 1)
        }
        comps.timeZone = TimeZone(secondsFromGMT: offset)
        return Calendar(identifier: .gregorian).date(from: comps)
    }
}
