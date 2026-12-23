import Foundation

/// When two names are the same one written differently.
///
/// Two libraries kept by hand drift apart: `5 %` and `5%`, `A – B` and `A - B`, `Maybe_Not` and
/// `Maybe Not`, a double space, a missing accent, a year added, a typing mistake. `key` settles what
/// is only a matter of writing. `resembles` finds the rest, which only the contents (or a person) can
/// settle: `popolo` / `populo` is a mistake, `EN` / `ES` or `1080p` / `720p` is not.
public enum SyncNames {
    /// The words of a name: letters and digits, case and accents left out. Signs that make a
    /// different name (`C`, `C++`, `C#`) are words of their own; other punctuation only separates.
    static func words(_ name: String) -> [String] {
        let folded = name.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var out: [String] = [], word = ""
        func end() { if !word.isEmpty { out.append(word); word = "" } }
        for s in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(s) { word.unicodeScalars.append(s) }
            else { end(); if "%+#&$@".unicodeScalars.contains(s) { out.append(String(s)) } }
        }
        end()
        return out
    }

    /// Words put together, two numbers side by side kept apart (`1 01` is not `10 1`).
    private static func join(_ words: [String]) -> String {
        var out = ""
        for w in words {
            if let l = out.last, let f = w.first, l.isNumber, f.isNumber { out += " " }
            out += w
        }
        return out
    }

    /// The same for two names that differ only by case, accents, punctuation or spaces.
    public static func key(_ name: String) -> String {
        let k = join(words(name))
        return k.isEmpty ? name.precomposedStringWithCanonicalMapping : k
    }

    /// `key` for a file: its extension must be the same too.
    public static func fileKey(_ name: String) -> String {
        let n = name as NSString
        return key(n.deletingPathExtension) + "." + n.pathExtension.lowercased()
    }

    /// Why two names of different keys look like one: a year on one side only (or one apart), or a
    /// typing mistake in long words. Nil when they do not.
    public static func resembles(_ a: String, _ b: String) -> String? {
        let (ta, ya) = year(a), (tb, yb) = year(b)
        let wa = words(ta), wb = words(tb)
        guard !wa.isEmpty, !wb.isEmpty else { return nil }
        if join(wa) == join(wb) {
            switch (ya, yb) {
            case (nil, _?), (_?, nil): return "one name has a year, the other has none"
            case let (x?, y?) where x != y: return abs(x - y) == 1 ? "the years are one apart" : nil
            default: return nil
            }
        }
        guard ya == yb, wa.count == wb.count else { return nil }
        for (x, y) in zip(wa, wb) where x != y {
            // Short words and anything with a digit (languages, episodes, sizes) are not mistakes.
            let short = min(x.count, y.count)
            guard short >= 5, !(x + y).contains(where: \.isNumber), distance(Array(x), Array(y)) <= (short >= 8 ? 2 : 1) else { return nil }
        }
        return "the names differ by a letter or two"
    }

    /// A name without its year in brackets, and that year.
    static func year(_ name: String) -> (rest: String, year: Int?) {
        guard let r = name.range(of: #"[\(\[](19|20)\d\d[\)\]]"#, options: .regularExpression) else { return (name, nil) }
        return (name.replacingCharacters(in: r, with: " "), Int(name[r].dropFirst().dropLast()))
    }

    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var diagonal = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let d = min(diagonal + (a[i] == b[j] ? 0 : 1), row[j] + 1, row[j + 1] + 1)
                diagonal = row[j + 1]
                row[j + 1] = d
            }
        }
        return row[b.count]
    }
}
