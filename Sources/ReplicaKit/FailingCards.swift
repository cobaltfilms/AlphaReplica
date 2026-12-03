import Foundation
import IOKit
import ReplicaEngine

/// Who a card is, so that a failing one is recognised when it is inserted again.
public struct CardIdentity: Codable, Equatable, Sendable, CustomStringConvertible {
    /// The card's own registers (CID), readable when it sits in the Mac's SD slot. They survive
    /// formatting, unlike everything a file system holds. USB readers do not pass them on.
    public struct SD: Codable, Equatable, Sendable {
        public var manufacturer: Int
        public var oem: Int
        public var product: String
        public var serial: UInt32
        public var made: String
        public init(manufacturer: Int, oem: Int, product: String, serial: UInt32, made: String) {
            self.manufacturer = manufacturer; self.oem = oem; self.product = product; self.serial = serial; self.made = made
        }
    }
    public var sd: SD?
    /// The volume's number (a FAT or exFAT serial): a new one each time the card is formatted.
    public var volumeUUID: String?
    public var capacity: UInt64?
    public var volumeName: String?

    public init(sd: SD? = nil, volumeUUID: String? = nil, capacity: UInt64? = nil, volumeName: String? = nil) {
        self.sd = sd; self.volumeUUID = volumeUUID; self.capacity = capacity; self.volumeName = volumeName
    }

    /// Something to recognise it by.
    public var isKnown: Bool { sd != nil || volumeUUID != nil }

    public func sameCard(as other: CardIdentity) -> Bool {
        if let a = sd, let b = other.sd { return a == b }
        if let a = volumeUUID, let b = other.volumeUUID {
            return a == b && (capacity == nil || other.capacity == nil || capacity == other.capacity)
        }
        return false
    }

    public var description: String {
        if let s = sd {
            return String(format: "SD card %@, serial %08X (maker 0x%02X, %@)", s.product, s.serial, s.manufacturer, s.made)
        }
        return "volume \(volumeName ?? "?")" + (volumeUUID.map { " (\($0))" } ?? "")
    }

    // MARK: Reading it

    /// The identity of the card behind a mounted volume.
    public static func of(volume: URL) -> CardIdentity {
        let v = try? volume.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeTotalCapacityKey, .volumeNameKey])
        var id = CardIdentity(volumeUUID: v?.volumeUUIDString, capacity: v?.volumeTotalCapacity.map { UInt64($0) }, volumeName: v?.volumeName)
        var st = statfs()
        if statfs(volume.path, &st) == 0 {
            let dev = withUnsafePointer(to: &st.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            if dev.hasPrefix("/dev/") { id.sd = sdCard(bsdName: String(dev.dropFirst(5))) }
        }
        return id
    }

    /// The CID of the card behind a disk (disk11 or disk11s1), when the Mac's SD slot reports it.
    public static func sdCard(bsdName: String) -> SD? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let found = IORegistryEntrySearchCFProperty(media, kIOServicePlane, "Card Characteristics" as CFString, kCFAllocatorDefault, options),
              let c = found as? [String: Any] else { return nil }
        return sd(from: c)
    }

    /// Parsed from the SD slot's "Card Characteristics" (the serial is reported sign-extended to 64 bits).
    public static func sd(from c: [String: Any]) -> SD? {
        guard let serial = (c["Serial Number"] as? NSNumber)?.uint64Value else { return nil }
        return SD(manufacturer: (c["Manufacturer ID"] as? NSNumber)?.intValue ?? -1,
                  oem: (c["Application ID"] as? NSNumber)?.intValue ?? -1,
                  product: (c["Product Name"] as? String) ?? "",
                  serial: UInt32(truncatingIfNeeded: serial),
                  made: (c["Manufacturing Date"] as? String) ?? "")
    }
}

/// Cards found failing: kept so that one put back in a camera by mistake is refused at the next offload.
public struct FailingCards: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id = UUID()
        public var date: Date
        public var label: String
        public var identity: CardIdentity
        public var verdict: SourceHealth.Verdict
        public var findings: [String]
        public init(date: Date = Date(), label: String, identity: CardIdentity, verdict: SourceHealth.Verdict, findings: [String]) {
            self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))   // what the file keeps
            self.label = label; self.identity = identity; self.verdict = verdict; self.findings = findings
        }
    }

    public var entries: [Entry] = []
    public init(entries: [Entry] = []) { self.entries = entries }

    /// The most recent record of this card.
    public func match(_ identity: CardIdentity) -> Entry? {
        entries.filter { $0.identity.sameCard(as: identity) }.max { $0.date < $1.date }
    }

    /// Records a card (or updates its record: a failing verdict is never downgraded to suspect).
    public mutating func record(_ e: Entry) {
        guard e.identity.isKnown else { return }
        if let i = entries.firstIndex(where: { $0.identity.sameCard(as: e.identity) }) {
            var kept = e
            kept.id = entries[i].id
            if entries[i].verdict == .unreliable { kept.verdict = .unreliable }
            kept.findings = Array(NSOrderedSet(array: entries[i].findings + e.findings)) as? [String] ?? e.findings
            entries[i] = kept
        } else {
            entries.append(e)
        }
    }

    public mutating func forget(_ id: UUID) { entries.removeAll { $0.id == id } }

    // MARK: File

    public static let fileName = "failing-cards.json"

    /// A file that cannot be read is set aside (renamed), never overwritten.
    public static func load(from folder: URL) -> FailingCards {
        let url = folder.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return FailingCards() }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        if let list = try? d.decode(FailingCards.self, from: data) { return list }
        let aside = folder.appendingPathComponent("failing-cards.unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: url, to: aside)
        return FailingCards()
    }

    public func save(to folder: URL) {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? e.encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }
}
