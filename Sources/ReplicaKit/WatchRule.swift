import Foundation

/// "When this appears, copy it there." The rule is what turns a shuttle drive
/// being plugged in into a sealed copy on the RAID and the NAS with nobody
/// pressing a button.
public struct WatchRule: Codable, Identifiable, Equatable, Sendable {
    public enum Trigger: Codable, Equatable, Sendable {
        /// A volume whose name matches a glob, case-insensitive: "NAVETTE*", "A0??_SXS".
        case volumeName(String)
        /// Any card AlphaReplica recognises as camera or sound media.
        case anyCard
        /// A folder that receives files (an export folder, a sync target). New files are copied once they stop growing.
        case folder(path: String, settleSeconds: Int)
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var trigger: Trigger
    /// Destination ids (the app's destination list).
    public var destinationIDs: [UUID]
    /// Shuttles and folders are copied incrementally: only what is not sealed yet.
    public var incremental: Bool
    public var ejectWhenSealed: Bool

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, trigger: Trigger, destinationIDs: [UUID],
                incremental: Bool? = nil, ejectWhenSealed: Bool = false) {
        self.id = id; self.name = name; self.enabled = enabled; self.trigger = trigger; self.destinationIDs = destinationIDs
        if case .anyCard = trigger { self.incremental = incremental ?? false } else { self.incremental = incremental ?? true }
        self.ejectWhenSealed = ejectWhenSealed
    }

    /// Does a newly mounted volume trigger this rule?
    public func matches(volumeName: String, info: CardInfo) -> Bool {
        guard enabled else { return false }
        switch trigger {
        case .volumeName(let pattern):
            let p = pattern.trimmingCharacters(in: .whitespaces)
            return !p.isEmpty && fnmatch(p, volumeName, FNM_CASEFOLD) == 0
        case .anyCard:
            return info.media == .camera || info.media == .sound
        case .folder:
            return false
        }
    }

    public var folderPath: String? { if case .folder(let p, _) = trigger { return p }; return nil }

    public var summary: String {
        switch trigger {
        case .volumeName(let p): return "When a drive named “\(p)” is plugged in"
        case .anyCard: return "When any camera or sound card is inserted"
        case .folder(let p, let s): return "When files land in \((p as NSString).abbreviatingWithTildeInPath) (after \(s) s without change)"
        }
    }
}

/// Decides when a watched folder has settled: nothing new and no size change for `settle` seconds.
public struct SettleTracker: Sendable {
    public let settle: TimeInterval
    private var lastSignature: [String: UInt64] = [:]
    private var stableSince: Date?

    public init(settle: TimeInterval) { self.settle = settle }

    /// Feed the current listing (relative path → size) at time `now`. Returns true once
    /// the listing has stayed identical for `settle` seconds and is not empty.
    public mutating func observe(_ listing: [String: UInt64], at now: Date) -> Bool {
        if listing != lastSignature {
            lastSignature = listing
            stableSince = now
            return false
        }
        guard !listing.isEmpty, let since = stableSince else { return false }
        return now.timeIntervalSince(since) >= settle
    }

    public mutating func reset() { lastSignature = [:]; stableSince = nil }
}
