// Taken from AlphaShared (Sources/AlphaSub/Core/ReleaseNotesText.swift, review of the public feed 2026-12-01), with
// the block reading of its ReleaseNotesView's MarkdownNotes moved here so it can be tested. Kept in step with it.
import Foundation

/// The text of release notes, as it may be shown.
///
/// Notes are feed data: an appcast's `notes`, the body of a GitHub release.
/// Whoever can edit either writes them, and the update window shows them
/// unasked. Markdown gives them emphasis, code spans and links — and a link is
/// the one part that does something: SwiftUI hands a clicked link to whatever
/// handles its scheme, under text that need not be the address.
/// "[What's new](smb://…)" mounts a share, "file:" opens what is at a path,
/// other schemes drive other applications.
///
/// Only an `https` link stays a link. Anything else keeps its text and does
/// nothing.
public enum ReleaseNotesText {

    /// May a link in release notes be followed? Only `https`, to a host, with
    /// no user or password in front of it.
    public static func allowsLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty
            && url.user == nil && url.password == nil
    }

    /// One block of notes with its inline Markdown interpreted (emphasis,
    /// code spans, links), and every link `allowsLink` refuses made plain
    /// text. Text that is not valid Markdown is returned as it is.
    public static func inline(_ markdown: String) -> AttributedString {
        guard let text = try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(markdown) }
        return text.transformingAttributes(\.link) { link in
            if let url = link.value, !allowsLink(url) { link.value = nil }
        }
    }

    // MARK: Blocks

    /// The block layer of the Markdown release notes use: headings, bullet and
    /// numbered lists, rules, paragraphs. `AttributedString(markdown:)` only
    /// reads the inline layer, which would leave every "##" and "-" on screen.
    public enum Block: Equatable, Sendable {
        case heading(level: Int, String)
        case bullet(indent: Int, String)
        case numbered(marker: String, String)
        case paragraph(String)
        case rule
        case blank
    }

    public static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        for rawLine in text.components(separatedBy: "\n") {
            let leading = rawLine.prefix { $0 == " " || $0 == "\t" }.count
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                // A run of blank lines is one gap, and none opens or closes the notes.
                if out.isEmpty { continue }
                if case .blank = out.last { continue }
                out.append(.blank)
            } else if line.count >= 3, line.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" }) {
                out.append(.rule)
            } else if line.hasPrefix("#") {
                let hashes = line.prefix { $0 == "#" }.count
                out.append(.heading(level: hashes, String(line.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                out.append(.bullet(indent: leading >= 2 ? 1 : 0, String(line.dropFirst(2))))
            } else if let dot = line.firstIndex(of: "."), dot > line.startIndex,
                      line[line.startIndex..<dot].allSatisfy(\.isNumber),
                      line.index(after: dot) < line.endIndex,
                      line[line.index(after: dot)] == " " {
                out.append(.numbered(marker: String(line[...dot]), String(line[line.index(dot, offsetBy: 2)...])))
            } else {
                out.append(.paragraph(line))
            }
        }
        if case .blank = out.last { out.removeLast() }
        return out
    }

    /// The notes without a leading "## AlphaReplica 0.2.1" (any case, levels 1-3):
    /// the window already names each version above its notes. Section headings
    /// such as "## Fixes" stay.
    public static func droppingVersionHeading(_ body: String, product: String) -> String {
        var lines = body.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        guard let first = lines.first else { return "" }
        let t = first.trimmingCharacters(in: .whitespaces)
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...3).contains(hashes) else { return lines.joined(separator: "\n") }
        let title = t.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
        guard title.lowercased().hasPrefix(product.lowercased()) else { return lines.joined(separator: "\n") }
        let rest = title.dropFirst(product.count)
        // "AlphaReplica 0.2.1", "AlphaReplica" — not "AlphaReplicas".
        guard rest.isEmpty || rest.first == " " else { return lines.joined(separator: "\n") }
        lines.removeFirst()
        while let n = lines.first, n.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        return lines.joined(separator: "\n")
    }
}
