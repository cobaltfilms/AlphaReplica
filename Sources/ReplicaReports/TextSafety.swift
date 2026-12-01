import Foundation

/// File names come from cards and drives, so they are outside input wherever they are shown.
public enum TextSafety {
    /// One CSV cell that a spreadsheet never runs as a formula: a value starting with
    /// = + - @ tab or CR gets a leading apostrophe (OWASP's advice), and the cell is quoted when needed.
    public static func csvCell(_ s: String) -> String {
        var v = s
        if let first = v.unicodeScalars.first, ["=", "+", "-", "@", "\t", "\r"].contains(first) { v = "'" + v }
        guard v.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return v }
        return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Text for a terminal: control characters (ESC, CR, BEL, C1) and bidirectional overrides are
    /// shown as \u{…} instead of being obeyed, so a file name cannot rewrite or hide what is printed.
    public static func terminal(_ s: String) -> String {
        var out = ""
        for u in s.unicodeScalars {
            let v = u.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) {
                out += "\\u{\(String(v, radix: 16, uppercase: true))}"
            } else {
                out.unicodeScalars.append(u)
            }
        }
        return out
    }
}
