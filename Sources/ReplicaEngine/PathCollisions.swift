import Foundation

/// Source names a destination cannot keep apart.
///
/// A case-sensitive source (an ext4 or case-sensitive APFS drive, some SMB servers) can hold
/// `A001.MOV` and `a001.mov`; an exFAT card can hold `Café.mov` in two Unicode forms (NFC and
/// NFD). On a case-insensitive destination the first pair is one file, and APFS/HFS+ treat the
/// second pair as one name everywhere. Copying both would make the second overwrite the first,
/// so both are refused before anything is written, with a message that names them.
public enum PathCollisions {
    /// The name a destination sees: Unicode-normalised (NFC), and case-folded when it is case-insensitive.
    public static func key(_ path: String, caseInsensitive: Bool) -> String {
        let nfc = path.precomposedStringWithCanonicalMapping
        return caseInsensitive ? nfc.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping : nfc
    }

    /// Files that cannot be copied faithfully because the file itself, or one of its folders,
    /// lands on the same name as another source entry: raw path → explanation.
    /// Both members of a colliding pair are reported (their raw spellings differ).
    public static func blocked(files: [String], directories: [String], caseInsensitive: Bool) -> [(path: String, detail: String)] {
        // Every entry (file, folder, and each folder above a file) by the name the destination sees.
        // Raw spellings are compared scalar by scalar: Swift's String equality would call NFC and NFD equal.
        var spellings: [String: [[UInt32]]] = [:]
        var display: [[UInt32]: String] = [:]
        func note(_ raw: String) {
            let scalars = raw.unicodeScalars.map(\.value)
            let k = key(raw, caseInsensitive: caseInsensitive)
            if !(spellings[k]?.contains(scalars) ?? false) { spellings[k, default: []].append(scalars) }
            display[scalars] = raw
        }
        for d in directories { note(d) }
        for f in files {
            note(f)
            let comps = f.split(separator: "/", omittingEmptySubsequences: false)
            for i in 1..<max(comps.count, 1) { note(comps[0..<i].joined(separator: "/")) }
        }
        let colliding = spellings.filter { $0.value.count > 1 }
        guard !colliding.isEmpty else { return [] }

        var out: [(String, String)] = []
        for f in files {
            let comps = f.split(separator: "/", omittingEmptySubsequences: false)
            // The file itself first, then its folders from the deepest up.
            var candidates = [f]
            for i in stride(from: comps.count - 1, through: 1, by: -1) { candidates.append(comps[0..<i].joined(separator: "/")) }
            for c in candidates {
                guard let group = colliding[key(c, caseInsensitive: caseInsensitive)] else { continue }
                let mine = c.unicodeScalars.map(\.value)
                let others = group.filter { $0 != mine }.compactMap { display[$0] }.map { "“\(escaped($0))”" }
                let why = caseInsensitive ? "differ only by letter case or Unicode form" : "differ only by Unicode form (NFC/NFD)"
                out.append((f, "“\(escaped(c))” and \(others.joined(separator: ", ")) \(why), so they would be one name on this destination; neither was copied"))
                break
            }
        }
        return out
    }

    /// Show decomposed characters so the two spellings can be told apart in a log.
    static func escaped(_ s: String) -> String {
        if Array(s.unicodeScalars) == Array(s.precomposedStringWithCanonicalMapping.unicodeScalars) { return s }
        return s.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16, uppercase: true))}" }.joined()
    }

    /// Whether the volume holding `url` (or the nearest folder above it that exists) tells
    /// `A` from `a`. Unknown counts as case-insensitive: the safe answer for a copy tool.
    public static func isCaseSensitive(_ url: URL) -> Bool {
        var u = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: u.path) {
            let up = u.deletingLastPathComponent()
            if up.path == u.path { break }
            u = up
        }
        return (try? u.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false
    }
}
