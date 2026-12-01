import Foundation
import ReplicaHash

/// The `ascmhl/` folder at the root of a copied card: numbered generations
/// plus `ascmhl_chain.xml`, which pins each generation by its C4 so a
/// tampered or truncated hash list is detectable.
public final class MHLHistory {
    public struct Generation {
        public let sequence: Int
        public let fileName: String
        public let list: MHLHashList
        /// The C4 the chain recorded for this file (nil if the chain did not list it).
        public let chainC4: String?
    }

    public static let folderName = "ascmhl"
    public static let chainFileName = "ascmhl_chain.xml"

    public let root: URL
    public private(set) var generations: [Generation] = []

    public var folder: URL { root.appendingPathComponent(Self.folderName, isDirectory: true) }
    public var isEmpty: Bool { generations.isEmpty }

    private init(root: URL) { self.root = root }

    /// Generation numbers ascmhl writes on four digits; anything outside is not a real history.
    public static let sequenceRange = 1..<100_000

    /// Load the history under `root`. A missing `ascmhl/` gives an empty history.
    ///
    /// A card's history is outside input: every generation the chain names must be a plain
    /// `*.mhl` file inside `ascmhl/` (never a path that leads elsewhere) with a sequence number
    /// in `sequenceRange`; anything else throws, and the caller decides to go on without it.
    /// "Inside" is meant literally: `ascmhl/`, the chain and every generation must be a real
    /// folder and real files, never a symbolic link (a drive formatted APFS or HFS+ can carry
    /// one that points anywhere on the Mac that reads it).
    public static func load(root: URL) throws -> MHLHistory {
        let h = MHLHistory(root: root)
        let chainURL = h.folder.appendingPathComponent(chainFileName)
        guard FileManager.default.fileExists(atPath: chainURL.path) else { return h }
        guard kind(h.folder) == S_IFDIR else {
            throw MHLReadError.malformed(folderName, "it is a link, not a folder on this volume")
        }
        guard kind(chainURL) == S_IFREG else {
            throw MHLReadError.malformed(chainFileName, "it is a link, not a file inside ascmhl/")
        }
        let entries = try ChainXML.read(url: chainURL)
        for e in entries.sorted(by: { $0.sequence < $1.sequence }) {
            guard sequenceRange.contains(e.sequence) else {
                throw MHLReadError.malformed(chainFileName, "generation number \(e.sequence) is out of range")
            }
            guard isPlainGenerationName(e.path) else {
                throw MHLReadError.malformed(chainFileName, "“\(e.path.unicodeScalars.map { $0.value < 0x20 ? "?" : String($0) }.joined())” is not a file name inside ascmhl/")
            }
            let url = h.folder.appendingPathComponent(e.path)
            // A missing generation is reported by the read below; one that is there must be a real file.
            if let k = kind(url), k != S_IFREG {
                throw MHLReadError.malformed(e.path, "it is a link, not a file inside ascmhl/")
            }
            let list = try MHLReader.read(url: url)
            h.generations.append(Generation(sequence: e.sequence, fileName: e.path, list: list, chainC4: e.c4))
        }
        return h
    }

    /// What `url` itself is (S_IFREG, S_IFDIR, S_IFLNK…), without following a link; nil when nothing is there.
    static func kind(_ url: URL) -> mode_t? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return st.st_mode & S_IFMT
    }

    /// "0003_A012_2026-12-01_101500Z.mhl": one name, no folder, no control character.
    static func isPlainGenerationName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\") && name != "." && name != ".."
            && !name.hasPrefix(".") && name.lowercased().hasSuffix(".mhl")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// The most recent recorded entry for each file path across all generations.
    public func latestEntries() -> [String: MHLFileEntry] {
        var out: [String: MHLFileEntry] = [:]
        for g in generations {
            for f in g.list.files {
                if var existing = out[f.path] {
                    // Keep the newest hash per algorithm, merging algorithms seen in different generations.
                    for h in f.hashes {
                        if let i = existing.hashes.firstIndex(where: { $0.algorithm == h.algorithm }) { existing.hashes[i] = h }
                        else { existing.hashes.append(h) }
                    }
                    existing.size = f.size
                    existing.lastModificationDate = f.lastModificationDate ?? existing.lastModificationDate
                    out[f.path] = existing
                } else {
                    out[f.path] = f
                }
            }
        }
        return out
    }

    /// Append a generation: writes `NNNN_<rootname>_<UTC stamp>Z.mhl` and rewrites the chain.
    @discardableResult
    public func append(_ list: MHLHashList) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (seq, overflow) = (generations.last?.sequence ?? 0).addingReportingOverflow(1)
        guard !overflow, Self.sequenceRange.contains(seq) else {
            throw MHLReadError.malformed(Self.chainFileName, "no generation number left after \(generations.last?.sequence ?? 0)")
        }
        let base = root.lastPathComponent.isEmpty ? "root" : root.lastPathComponent
        let name = String(format: "%04d_%@_%@.mhl", seq, base, MHLDate.generationStamp(list.creator.creationDate))
        let url = folder.appendingPathComponent(name)
        let data = Data(MHLWriter.xml(list).utf8)
        try data.write(to: url, options: .atomic)
        let c4 = HashAlgorithm.c4.digest(of: data)
        generations.append(Generation(sequence: seq, fileName: name, list: list, chainC4: c4))
        let chain = generations.map { ChainXML.Entry(sequence: $0.sequence, path: $0.fileName, c4: $0.chainC4 ?? "") }
        try Data(ChainXML.xml(chain).utf8).write(to: folder.appendingPathComponent(Self.chainFileName), options: .atomic)
        return url
    }

    /// Generations whose file no longer matches the C4 the chain recorded.
    public func chainProblems() -> [String] {
        var out: [String] = []
        for g in generations {
            let url = folder.appendingPathComponent(g.fileName)
            guard let data = try? Data(contentsOf: url) else { out.append("\(g.fileName): missing"); continue }
            guard let expected = g.chainC4 else { out.append("\(g.fileName): not in chain"); continue }
            if HashAlgorithm.c4.digest(of: data) != expected { out.append("\(g.fileName): altered since it was written") }
        }
        return out
    }
}

enum ChainXML {
    struct Entry { let sequence: Int; let path: String; let c4: String? }

    static func xml(_ entries: [Entry]) -> String {
        var o = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\">\n"
        for e in entries {
            o += "  <hashlist sequencenr=\"\(e.sequence)\">\n"
            o += "    <path>\(MHLWriter.esc(e.path))</path>\n"
            if let c = e.c4 { o += "    <c4>\(c)</c4>\n" }
            o += "  </hashlist>\n"
        }
        return o + "</ascmhldirectory>\n"
    }

    static func read(url: URL) throws -> [Entry] {
        let d = Delegate()
        let p = XMLParser(data: try MHLReader.boundedData(url))
        p.delegate = d
        guard p.parse() else { throw MHLReadError.malformed(url.lastPathComponent, p.parserError?.localizedDescription ?? "parse error") }
        return d.entries
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var entries: [Entry] = []
        var seq = 0, path = "", c4: String?, text = ""
        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            text = ""
            if n == "hashlist" { seq = Int(a["sequencenr"] ?? "") ?? 0; path = ""; c4 = nil }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch n {
            case "path": path = v
            case "c4": c4 = v
            case "hashlist": entries.append(Entry(sequence: seq, path: path, c4: c4))
            default: break
            }
            text = ""
        }
    }
}
