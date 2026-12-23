import Foundation
import ReplicaEngine

/// Where files go when a sync replaces or removes them: a hidden folder at the top of the side they
/// were on, so that archiving is a rename and takes no time and no room elsewhere.
///
/// `.alphareplica-archive/<UTC stamp>/<replaced|removed>/<path as it was>`
public struct SyncArchive: Sendable {
    public static let folderName = ".alphareplica-archive"
    public enum Why: String, Codable, Sendable { case replaced, removed }

    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        /// Its path inside the archive folder.
        public var id: String
        public var side: SyncSide
        public var path: String
        public var why: Why
        public var archived: Date
        public var size: UInt64
        public var modified: Date?
        public init(id: String, side: SyncSide, path: String, why: Why, archived: Date, size: UInt64, modified: Date? = nil) { self.id = id; self.side = side; self.path = path; self.why = why; self.archived = archived; self.size = size; self.modified = modified }
    }

    public let side: SyncSide
    public let root: URL
    var folder: URL { root.appendingPathComponent(Self.folderName, isDirectory: true) }
    public init(side: SyncSide, root: URL) { self.side = side; self.root = root }

    private static func stamps() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }
    static func stamp(_ d: Date = Date()) -> String { stamps().string(from: d) }

    public func url(_ e: Entry) -> URL { folder.appendingPathComponent(e.id) }

    /// Moves `path` (as the volume spells it) into the archive. Returns where it is now.
    func put(_ path: String, _ why: Why, stamp: String) throws -> URL {
        var st = stat()
        if lstat(folder.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFDIR { throw SyncError("\(folder.path) is not a folder: nothing can be archived") }
        for n in 0..<100 {
            let to = folder.appendingPathComponent(n == 0 ? stamp : "\(stamp)-\(n)").appendingPathComponent(why.rawValue).appendingPathComponent(path)
            if lstat(to.path, &st) == 0 { continue }
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try VerifiedFileCopy.renameExclusive(root.appendingPathComponent(path), to)
            return to
        }
        throw SyncError("\(path) could not be archived")
    }

    /// What it holds, newest first. Anything not laid out as above is not ours: not listed, never purged.
    public func list() -> [Entry] {
        let fm = FileManager.default, dates = Self.stamps()
        var out: [Entry] = []
        for run in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let date = dates.date(from: String(run.prefix(15))), run.count == 15 || run.dropFirst(15).first == "-" else { continue }
            for why in [Why.replaced, .removed] {
                let top = folder.appendingPathComponent(run).appendingPathComponent(why.rawValue)
                guard let e = fm.enumerator(atPath: top.path) else { continue }
                while let path = e.nextObject() as? String {
                    guard let at = e.fileAttributes, at[.type] as? FileAttributeType == .typeRegular else { continue }
                    out.append(Entry(id: "\(run)/\(why.rawValue)/\(path)", side: side, path: path, why: why, archived: date,
                                     size: at[.size] as? UInt64 ?? 0, modified: at[.modificationDate] as? Date))
                }
            }
        }
        return out.sorted { ($0.archived, $1.path) > ($1.archived, $0.path) }
    }

    /// Entries past their time: older than `days`, or beyond the newest `versions` of one path. 0: no limit.
    static func expired(_ list: [Entry], versions: Int, days: Int, now: Date) -> [Entry] {
        var seen: [String: Int] = [:], out: [Entry] = []
        for e in list.sorted(by: { ($0.archived, $0.id) > ($1.archived, $1.id) }) {
            let n = seen[SyncPath.key(e.path), default: 0] + 1
            seen[SyncPath.key(e.path)] = n
            if (versions > 0 && n > versions) || (days > 0 && now.timeIntervalSince(e.archived) > Double(days) * 86400) { out.append(e) }
        }
        return out
    }

    /// Deletes for good what is past its time. Returns how many files.
    @discardableResult
    public func purge(versions: Int, days: Int, now: Date = Date()) -> Int {
        var n = 0
        for e in Self.expired(list(), versions: versions, days: days, now: now) {
            chflags(url(e).path, 0)
            guard unlink(url(e).path) == 0 else { continue }
            n += 1
            prune(e.id)
        }
        return n
    }
    /// The folders of the archive that `id` leaves empty.
    func prune(_ id: String) {
        var up = SyncPath.parent(id)
        while !up.isEmpty, rmdir(folder.appendingPathComponent(up).path) == 0 { up = SyncPath.parent(up) }
    }
}
