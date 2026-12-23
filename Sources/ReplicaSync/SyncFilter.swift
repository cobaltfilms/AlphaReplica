import Foundation

/// Which files a sync looks at: names and folders left out, then rules on what is left.
public struct SyncFilter: Codable, Sendable, Equatable {
    /// Names (`*.db`) and paths from the top (`System_Backups`, `Films/Private`).
    public var leaveOut: [String] = []
    public var rules = Group()
    public init(leaveOut: [String] = [], rules: Group = Group()) { self.leaveOut = leaveOut; self.rules = rules }

    public enum Match: String, Codable, Sendable, CaseIterable { case all, any, none }
    public struct Group: Codable, Sendable, Equatable {
        public var match: Match = .all
        public var conditions: [Condition] = []
        public var groups: [Group] = []
        public init(_ match: Match = .all, _ conditions: [Condition] = [], groups: [Group] = []) { self.match = match; self.conditions = conditions; self.groups = groups }
        public var isEmpty: Bool { conditions.isEmpty && groups.allSatisfy(\.isEmpty) }
        var all: [Condition] { conditions + groups.flatMap(\.all) }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            match = try c.decodeIfPresent(Match.self, forKey: .match) ?? .all
            conditions = try c.decodeIfPresent([Condition].self, forKey: .conditions) ?? []
            groups = try c.decodeIfPresent([Group].self, forKey: .groups) ?? []
        }

        func accepts(_ f: Facts) -> Bool {
            // An empty group says nothing.
            let answers = conditions.lazy.map { $0.holds(f) }, inner = groups.filter { !$0.isEmpty }
            if conditions.isEmpty && inner.isEmpty { return true }
            switch match {
            case .all: return answers.allSatisfy { $0 } && inner.allSatisfy { $0.accepts(f) }
            case .any: return answers.contains(true) || inner.contains { $0.accepts(f) }
            case .none: return !answers.contains(true) && !inner.contains { $0.accepts(f) }
            }
        }
    }

    public enum Field: String, Codable, Sendable, CaseIterable {
        case name, folder, `extension`, size, modified, created, tag, permissions, locked, hidden
        public var ops: [Op] {
            switch self {
            case .name, .folder: return [.contains, .containsNot, .startsWith, .endsWith, .is, .isNot, .matches]
            case .extension, .tag: return [.is, .isNot]
            case .permissions: return [.is, .isNot]
            case .size: return [.under, .over]
            case .modified, .created: return [.after, .before, .inLastDays, .notInLastDays]
            case .locked, .hidden: return [.is]
            }
        }
    }
    public enum Op: String, Codable, Sendable, CaseIterable {
        case `is`, isNot = "is-not", contains, containsNot = "contains-not", startsWith = "starts-with", endsWith = "ends-with", matches
        case under, over, after, before, inLastDays = "in-last-days", notInLastDays = "not-in-last-days"
    }

    public struct Condition: Codable, Sendable, Equatable {
        public var field: Field, op: Op
        /// Words separated by commas (`mov, mkv`), a size (`200 GB`), a date (`2020-01-31`), days (`30`),
        /// octal permissions (`644`), or `yes`/`no`.
        public var value: String
        public init(_ field: Field, _ op: Op, _ value: String) { self.field = field; self.op = op; self.value = value }

        /// Why it cannot be used, nil when it can.
        public var problem: String? {
            guard field.ops.contains(op) else { return "\(field.rawValue) does not take \(op.rawValue)" }
            let v = value.trimmingCharacters(in: .whitespaces)
            if v.isEmpty { return "\(field.rawValue) \(op.rawValue): what?" }
            switch field {
            case .size: return SyncFilter.bytes(v) == nil ? "“\(v)” is not a size (as 200 GB)" : nil
            case .modified, .created:
                if op == .inLastDays || op == .notInLastDays { return Double(v).map { $0 > 0 } == true ? nil : "“\(v)” is not a number of days" }
                return SyncFilter.day(v) == nil ? "“\(v)” is not a date (as 2020-01-31)" : nil
            case .permissions: return Int(v, radix: 8) == nil ? "“\(v)” is not octal permissions (as 644)" : nil
            case .locked, .hidden: return ["yes", "no"].contains(v.lowercased()) ? nil : "\(field.rawValue) is yes or no"
            default: return nil
            }
        }

        func holds(_ f: Facts) -> Bool {
            let v = value.trimmingCharacters(in: .whitespaces)
            func fold(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            let words = v.split(separator: ",").map { fold($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
            func text(_ s: String) -> Bool {
                let s = fold(s)
                switch op {
                case .is: return words.contains(s)
                case .isNot: return !words.contains(s)
                case .contains: return words.contains { s.contains($0) }
                case .containsNot: return !words.contains { s.contains($0) }
                case .startsWith: return words.contains { s.hasPrefix($0) }
                case .endsWith: return words.contains { s.hasSuffix($0) }
                case .matches: return words.contains { fnmatch($0, s, 0) == 0 }
                default: return false
                }
            }
            switch field {
            case .name: return text(SyncPath.name(f.path))
            case .folder: return text(SyncPath.parent(f.path))
            case .extension:
                let e = fold((f.path as NSString).pathExtension)
                return words.contains { $0 == e || $0 == "." + e } == (op == .is)
            case .tag: return f.tags.contains { words.contains(fold($0)) } == (op == .is)
            case .permissions: return (f.permissions & 0o777 == Int(v, radix: 8) ?? -1) == (op == .is)
            case .locked: return f.locked == (v.lowercased() == "yes")
            case .hidden: return f.hidden == (v.lowercased() == "yes")
            case .size:
                guard let n = SyncFilter.bytes(v) else { return false }
                return op == .over ? f.size > n : f.size < n
            case .modified, .created:
                guard let d = field == .modified ? f.modified : f.created else { return false }
                if op == .inLastDays || op == .notInLastDays {
                    return (f.now.timeIntervalSince(d) <= (Double(v) ?? 0) * 86400) == (op == .inLastDays)
                }
                guard let day = SyncFilter.day(v) else { return false }
                return op == .after ? d >= day : d < day
            }
        }
    }

    /// What a rule can ask about a file.
    struct Facts {
        var path: String, size: UInt64 = 0, modified: Date?, created: Date?
        var tags: [String] = [], permissions = 0, locked = false, hidden = false, now = Date()
    }

    /// The pattern that leaves out just this path.
    public static func pattern(for path: String) -> String {
        "/" + path.map { "\\*?[]".contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    public var problems: [String] { rules.all.compactMap(\.problem) }
    /// Rules that need more than a name, a size and dates (one more question to the volume per file).
    var needsMore: Bool { rules.all.contains { [.tag, .permissions, .locked, .hidden].contains($0.field) } }

    /// "200 GB", "1.5tb", "300" (bytes). Decimal, as Finder counts.
    static func bytes(_ s: String) -> UInt64? {
        let t = s.lowercased().replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: " ", with: "")
        let digits = t.prefix { $0.isNumber || $0 == "." }, unit = t.dropFirst(digits.count)
        guard let n = Double(digits), n >= 0, let k = ["": 1.0, "b": 1, "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12][String(unit)], n * k < 1e18 else { return nil }
        return UInt64(n * k)
    }
    static func day(_ s: String) -> Date? {
        let p = s.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, p[0] > 1900 else { return nil }
        let c = DateComponents(calendar: Calendar(identifier: .gregorian), year: p[0], month: p[1], day: p[2])
        return c.isValidDate ? c.date : nil
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        leaveOut = try c.decodeIfPresent([String].self, forKey: .leaveOut) ?? []
        rules = try c.decodeIfPresent(Group.self, forKey: .rules) ?? Group()
    }
}
