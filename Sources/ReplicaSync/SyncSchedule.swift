import Foundation

/// When a saved sync runs by itself.
public struct SyncSchedule: Codable, Sendable, Equatable {
    public var enabled = true
    public var times: [Time] = []
    /// As soon as both folders are there (a drive plugged in, a share mounted).
    public var whenBothAppear = false
    /// When files change on either side, once they have been still for `settle` seconds.
    public var whenFilesChange = false
    public var settle = 60
    /// Minutes after AlphaReplica opens. Nil: no.
    public var afterLaunch: Int?
    /// A time missed (Mac off or asleep, a disk away) runs as soon as it can.
    public var catchUp = true
    public init() {}
    public var isEmpty: Bool { times.isEmpty && !whenBothAppear && !whenFilesChange && afterLaunch == nil }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = SyncSchedule()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? z.enabled
        times = try c.decodeIfPresent([Time].self, forKey: .times) ?? []
        whenBothAppear = try c.decodeIfPresent(Bool.self, forKey: .whenBothAppear) ?? false
        whenFilesChange = try c.decodeIfPresent(Bool.self, forKey: .whenFilesChange) ?? false
        settle = try c.decodeIfPresent(Int.self, forKey: .settle) ?? z.settle
        afterLaunch = try c.decodeIfPresent(Int.self, forKey: .afterLaunch)
        catchUp = try c.decodeIfPresent(Bool.self, forKey: .catchUp) ?? z.catchUp
    }

    public enum Unit: String, Codable, Sendable, CaseIterable { case minutes, day, week, month, year }
    public struct Time: Codable, Sendable, Equatable {
        public var every: Unit
        /// `minutes`: how many.
        public var minutes: Int?
        /// The others: "02:00", this Mac's time.
        public var at: String?
        /// `week`, and `month` with `nth`: 1 Sunday … 7 Saturday.
        public var weekdays: [Int]?
        /// `month`, `year`: the day; one the month does not have is its last.
        public var day: Int?
        /// `month`: the first (1) … fourth (4) or last (-1) of `weekdays[0]`, in place of `day`.
        public var nth: Int?
        /// `year`: the month.
        public var month: Int?
        public init(every: Unit, minutes: Int? = nil, at: String? = nil, weekdays: [Int]? = nil, day: Int? = nil, nth: Int? = nil, month: Int? = nil) {
            self.every = every; self.minutes = minutes; self.at = at; self.weekdays = weekdays; self.day = day; self.nth = nth; self.month = month
        }

        var clock: (hour: Int, minute: Int)? {
            let p = (at ?? "").split(separator: ":").map { Int($0) }
            guard p.count == 2, let h = p[0], let m = p[1], (0..<24).contains(h), (0..<60).contains(m) else { return nil }
            return (h, m)
        }
        public var problem: String? {
            if every == .minutes { return (minutes ?? 0) >= 1 ? nil : "minutes must be 1 or more" }
            if clock == nil { return "at must be a time as 02:00" }
            let days = weekdays ?? []
            if !days.allSatisfy({ (1...7).contains($0) }) { return "weekdays are 1 (Sunday) to 7 (Saturday)" }
            switch every {
            case .week: return days.isEmpty ? "which days of the week?" : nil
            case .month:
                if let nth { return [1, 2, 3, 4, -1].contains(nth) && days.count == 1 ? nil : "nth is 1 to 4 or -1, with one weekday" }
                return (1...31).contains(day ?? 0) ? nil : "day must be 1 to 31"
            case .year: return (1...31).contains(day ?? 0) && (1...12).contains(month ?? 0) ? nil : "a year needs a month and a day"
            default: return nil
            }
        }

        /// The first time strictly after `d`.
        public func next(after d: Date, _ cal: Calendar = .current) -> Date? {
            guard problem == nil else { return nil }
            if every == .minutes { return d.addingTimeInterval(Double(minutes!) * 60) }
            let (h, m) = clock!
            // Day by day from that day on: at most a little over a year.
            var day = cal.startOfDay(for: d)
            for _ in 0..<800 {
                if falls(on: day, cal), let t = cal.date(bySettingHour: h, minute: m, second: 0, of: day), t > d { return t }
                guard let n = cal.date(byAdding: .day, value: 1, to: day) else { return nil }
                day = n
            }
            return nil
        }
        private func falls(on date: Date, _ cal: Calendar) -> Bool {
            let c = cal.dateComponents([.day, .month, .weekday], from: date)
            let last = cal.range(of: .day, in: .month, for: date)?.count ?? 31
            switch every {
            case .minutes, .day: return true
            case .week: return weekdays!.contains(c.weekday!)
            case .month:
                guard let nth else { return c.day == min(day!, last) }
                guard c.weekday == weekdays![0] else { return false }
                return nth == -1 ? c.day! + 7 > last : (c.day! - 1) / 7 + 1 == nth
            case .year: return c.month == month && c.day == min(day!, last)
            }
        }
    }

    public var problems: [String] { times.compactMap(\.problem) + (settle < 1 ? ["settle must be 1 second or more"] : []) }

    public func next(after d: Date, _ cal: Calendar = .current) -> Date? { enabled ? times.compactMap { $0.next(after: d, cal) }.min() : nil }

    /// Whether a time came since `last` (the last run, or when the schedule was made). Without
    /// `catchUp`, only one that came in the last `window` seconds counts.
    public func isDue(last: Date, now: Date, window: TimeInterval = 120, _ cal: Calendar = .current) -> Bool {
        guard enabled else { return false }
        return times.contains { t in
            guard let n = t.next(after: last, cal), n <= now else { return false }
            if catchUp || t.every == .minutes { return true }
            return t.next(after: max(last, now.addingTimeInterval(-window)), cal).map { $0 <= now } ?? false
        }
    }
}
