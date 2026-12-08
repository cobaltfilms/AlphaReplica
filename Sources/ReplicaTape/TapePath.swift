import Foundation

/// Where a unit lands on a tape, and which folders may be archived at all.
///
/// A unit's `pathOnTape` can come from Cockpit (or any planning tool speaking the bridge
/// JSON), so it is checked like any outside input: plain folder names under the tape root,
/// never "..", never absolute, never a control character. The folder it resolves to must
/// stay inside the mounted tape, even through a symbolic link already on the tape.
public enum TapePath {
    public struct Refusal: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(_ d: String) { description = d }
    }

    /// `pathOnTape` if it is a plain relative path ("Film/MASTER"); throws otherwise.
    @discardableResult
    public static func validate(_ path: String) throws -> String {
        let shown = printable(path)
        guard !path.isEmpty else { throw Refusal("The tape path is empty.") }
        guard !path.hasPrefix("/") else { throw Refusal("The tape path “\(shown)” is absolute; it must be relative to the tape.") }
        guard !path.unicodeScalars.contains(where: isControl) else { throw Refusal("The tape path “\(shown)” contains control characters.") }
        for c in path.split(separator: "/", omittingEmptySubsequences: false) {
            if c.isEmpty { throw Refusal("The tape path “\(shown)” has an empty folder name.") }
            if c == "." || c == ".." { throw Refusal("The tape path “\(shown)” uses “\(c)”; only plain folder names are allowed.") }
        }
        // AlphaReplica keeps the tape's own index at AlphaReplica/<TAPE>.jsonl: an item is never put
        // there itself (a folder below it is fine).
        if path.compare(reserved, options: [.caseInsensitive]) == .orderedSame {
            throw Refusal("The tape path “\(shown)” is AlphaReplica's own folder on the tape; choose another name.")
        }
        return path
    }

    /// The tape folder AlphaReplica writes the tape's own index into.
    public static let reserved = "AlphaReplica"

    /// The unit's folder on the tape mounted at `root`. Refuses anything that would land outside the tape.
    public static func destination(for path: String, root: URL) throws -> URL {
        let rel = try validate(path)
        let base = root.standardizedFileURL.path
        // Built from `base`, not standardized again: Foundation drops "/private" from a path that
        // exists (the tape's root) and keeps it on one that does not yet (the item's folder), so a
        // tape under /private/tmp looked like it led outside itself. `rel` is plain (validated).
        let dest = URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent(rel, isDirectory: true)
        guard inside(dest.path, base) else { throw Refusal("The tape path “\(printable(path))” leads outside the tape.") }
        // A folder already on the tape may be a symbolic link: what exists of the path must resolve inside the tape too.
        // A link that leads nowhere (yet) counts as existing: it is checked, not walked past.
        func exists(_ u: URL) -> Bool { var st = stat(); return lstat(u.path, &st) == 0 }
        var existing = dest
        while !exists(existing) && existing.path != base {
            existing = existing.deletingLastPathComponent()
        }
        if existing.path != base, (try? FileManager.default.destinationOfSymbolicLink(atPath: existing.path)) != nil,
           !FileManager.default.fileExists(atPath: existing.path) {
            throw Refusal("The tape path “\(printable(path))” goes through a link that leads nowhere.")
        }
        guard inside(existing.resolvingSymlinksInPath().path, root.standardizedFileURL.resolvingSymlinksInPath().path, orEqual: true) else {
            throw Refusal("The tape path “\(printable(path))” goes through a link that leads outside the tape.")
        }
        return dest
    }

    /// A folder to archive, as a planning tool names it: an absolute path without control characters or "..".
    public static func source(_ path: String) throws -> URL {
        let shown = printable(path)
        guard path.hasPrefix("/") else { throw Refusal("The folder “\(shown)” is not an absolute path.") }
        guard !path.unicodeScalars.contains(where: isControl) else { throw Refusal("The folder “\(shown)” contains control characters.") }
        guard !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw Refusal("The folder “\(shown)” uses “.” or “..”; give its plain absolute path.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// Whether `source` is inside one of `roots`. An empty list allows every folder (the behaviour before the list existed).
    public static func isAllowed(source: URL, roots: [String]) -> Bool {
        let wanted = roots.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return true }
        let s = source.standardizedFileURL.resolvingSymlinksInPath().path
        return wanted.contains { r in
            inside(s, URL(fileURLWithPath: r, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path, orEqual: true)
        }
    }

    static func inside(_ path: String, _ base: String, orEqual: Bool = false) -> Bool {
        if orEqual && path == base { return true }
        return path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    static func isControl(_ u: Unicode.Scalar) -> Bool { u.value < 0x20 || (0x7F...0x9F).contains(u.value) }

    /// For messages: control characters made visible.
    static func printable(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.flatMap { isControl($0) ? Array("\\u{\(String($0.value, radix: 16))}".unicodeScalars) : [$0] }))
    }
}

/// An item's name is its identity (in the TAPE list, a session's result, a composition's report),
/// and its tape path is where it lands: two items of one name, or whose tape paths are the same or
/// one inside the other, would be told apart by nothing, or the second would land in the first's
/// sealed folder. Compared in NFC and whatever the case (a tape path on a case-insensitive Mac
/// volume, LTFS on macOS too).
public enum TapeItems {
    static func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
    static func components(_ path: String) -> [String] { path.split(separator: "/").map { key(String($0)) } }

    /// Why `unit` cannot go beside `others`, nil when it can.
    public static func conflict(_ unit: TapeSession.Unit, with others: [TapeSession.Unit]) -> String? {
        firstConflict(unit, with: others)?.why
    }

    /// The first of `others` `unit` cannot go beside, and why.
    public static func firstConflict(_ unit: TapeSession.Unit, with others: [TapeSession.Unit]) -> (other: TapeSession.Unit, why: String)? {
        let name = key(unit.name), path = components(unit.pathOnTape)
        for o in others {
            if key(o.name) == name {
                return (o, "“\(TapePath.printable(unit.name))” is already in the list (\(o.sources.map(\.path).joined(separator: " + "))): two items of one name cannot be told apart. Rename one folder, or archive them one after the other.")
            }
            let p = components(o.pathOnTape)
            if p == path {
                return (o, "“\(TapePath.printable(unit.name))” would land on the tape at \(TapePath.printable(unit.pathOnTape)), where “\(TapePath.printable(o.name))” lands already.")
            }
            if p.starts(with: path) || path.starts(with: p) {
                let (outer, inner) = p.count < path.count ? (o, unit) : (unit, o)
                return (o, "“\(TapePath.printable(inner.name))” would land on the tape inside “\(TapePath.printable(outer.name))” (\(TapePath.printable(inner.pathOnTape)) in \(TapePath.printable(outer.pathOnTape))): an item's folder holds only that item.")
            }
        }
        return nil
    }

    /// Every conflict within one list, each item against the ones before it.
    public static func conflicts(in units: [TapeSession.Unit]) -> [String] {
        units.indices.compactMap { i in conflict(units[i], with: Array(units[..<i])) }
    }
}
