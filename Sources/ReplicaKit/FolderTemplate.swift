import Foundation

/// Destination folder templates: `{project}/{shootday}_{date:yyMMdd}/{media}/{card}`.
///
/// Every token resolves to one path component's worth of text — slashes in a
/// value are replaced, so a card called "A/B" cannot create a folder level.
/// Slashes in the template itself create folders.
public struct FolderTemplate: Equatable, Codable, Sendable {
    public var pattern: String
    public init(_ pattern: String) { self.pattern = pattern }

    public static let tokens: [(token: String, meaning: String)] = [
        ("{project}", "Project name"),
        ("{shootday}", "Shoot day, e.g. DAY04"),
        ("{date:yyMMdd}", "Shoot date, any date format"),
        ("{media}", "CAMERA, SOUND or DATA"),
        ("{card}", "Card label, e.g. A012"),
        ("{camera}", "Camera letter from the label, e.g. A"),
        ("{source}", "Volume or folder name"),
        ("{dit}", "Operator"),
        ("{counter}", "Running number, 001"),
    ]

    public struct Context: Sendable {
        public var project: String
        public var shootDay: String
        public var shootDate: Date
        public var media: String
        public var card: String
        public var source: String
        public var dit: String
        public var counter: Int
        public init(project: String = "", shootDay: String = "", shootDate: Date = Date(), media: String = "CAMERA",
                    card: String = "", source: String = "", dit: String = "", counter: Int = 1) {
            self.project = project; self.shootDay = shootDay; self.shootDate = shootDate; self.media = media
            self.card = card; self.source = source; self.dit = dit; self.counter = counter
        }
    }

    public enum Problem: Equatable, Sendable { case unknownToken(String), unclosedBrace, empty, escapesDestination }

    /// Tokens in the pattern that are not understood.
    public func problems() -> [Problem] {
        var out: [Problem] = []
        if pattern.trimmingCharacters(in: .whitespaces).isEmpty { out.append(.empty) }
        var rest = Substring(pattern)
        while let open = rest.firstIndex(of: "{") {
            guard let close = rest[open...].firstIndex(of: "}") else { out.append(.unclosedBrace); break }
            let name = String(rest[rest.index(after: open)..<close])
            if !Self.knows(name) { out.append(.unknownToken("{\(name)}")) }
            rest = rest[rest.index(after: close)...]
        }
        if pattern.split(separator: "/").contains("..") { out.append(.escapesDestination) }
        return out
    }

    static func knows(_ name: String) -> Bool {
        ["project", "shootday", "media", "card", "camera", "source", "dit", "counter"].contains(name) || name.hasPrefix("date:") || name == "date"
    }

    /// The relative folder path, e.g. "PEX/DAY04_261201/CAMERA/A012".
    public func resolve(_ c: Context) -> String {
        var out = ""
        var rest = Substring(pattern)
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            guard let close = rest[open...].firstIndex(of: "}") else { out += rest[open...]; rest = ""; break }
            let name = String(rest[rest.index(after: open)..<close])
            out += Self.sanitize(value(name, c) ?? "{\(name)}")
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        // Collapse empty components ("PEX//A012" when a token was empty) and dot-only ones.
        return out.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }.joined(separator: "/")
    }

    /// The shoot-day folder (`PEX/DAY04_261203`): the template cut after its first folder level that
    /// holds `{shootday}`, else `{date…}`. nil when it has neither, or when that level is the card's
    /// own folder: a file put there would sit inside the sealed copy.
    public func dayFolder(_ c: Context) -> String? {
        let levels = Self.levels(of: pattern)
        guard let i = levels.firstIndex(where: { $0.contains("{shootday}") })
                ?? levels.firstIndex(where: { $0.contains("{date}") || $0.contains("{date:") }),
              i < levels.count - 1 else { return nil }
        let day = FolderTemplate(levels[...i].joined(separator: "/")).resolve(c)
        guard !day.isEmpty, resolve(c).hasPrefix(day + "/") else { return nil }
        return day
    }

    /// The template's folder levels; a slash inside a token (`{date:yy/MM}`) does not start one.
    static func levels(of pattern: String) -> [String] {
        var out: [String] = [], cur = "", depth = 0
        for ch in pattern {
            if ch == "{" { depth += 1 } else if ch == "}" { depth = max(0, depth - 1) }
            if ch == "/" && depth == 0 { out.append(cur); cur = "" } else { cur.append(ch) }
        }
        out.append(cur)
        return out
    }

    func value(_ name: String, _ c: Context) -> String? {
        switch name {
        case "project": return c.project
        case "shootday": return c.shootDay
        case "media": return c.media
        case "card": return c.card
        case "camera": return c.card.first.map { String($0).uppercased() } ?? ""
        case "source": return c.source
        case "dit": return c.dit
        case "counter": return String(format: "%03d", c.counter)
        case "date": return Self.format(c.shootDate, "yyyy-MM-dd")
        default:
            if name.hasPrefix("date:") { return Self.format(c.shootDate, String(name.dropFirst(5))) }
            return nil
        }
    }

    public static func format(_ d: Date, _ f: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = f
        return df.string(from: d)
    }

    /// One folder name from any text (a card label typed or read from a card): sanitised, trimmed,
    /// and never empty, "." or ".." — "Untitled" instead — so it cannot climb out of a destination.
    public static func safeComponent(_ s: String) -> String {
        let t = sanitize(s).trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t.allSatisfy({ $0 == "." }) ? "Untitled" : t
    }

    /// Characters no destination filesystem (APFS, exFAT, SMB, LTFS) is happy with.
    static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        return String(s.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) })
    }
}

public enum ShootDate {
    /// The shoot date for `now`: before `rolloverHour` (e.g. 4 am) it is still yesterday's shoot.
    public static func date(for now: Date, rolloverHour: Int, calendar: Calendar = .current) -> Date {
        let hour = calendar.component(.hour, from: now)
        let day = calendar.startOfDay(for: now)
        return hour < rolloverHour ? calendar.date(byAdding: .day, value: -1, to: day)! : day
    }
}

public enum AutoLabel {
    /// Label for a card: its reel name when it has one, else camera letter + running number ("A013").
    public static func label(for info: CardInfo, volumeName: String, cameraLetter: String, nextCounter: Int) -> String {
        if let r = info.reelName, !r.isEmpty { return r }
        if CardDetector.isReelLike(volumeName) { return volumeName }
        if info.media == .sound { return String(format: "SND%03d", nextCounter) }
        return String(format: "%@%03d", cameraLetter.uppercased(), nextCounter)
    }
}
