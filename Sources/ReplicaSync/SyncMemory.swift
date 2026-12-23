import Foundation
import ReplicaHash

/// What the folders of a network volume held when they were last listed.
///
/// macOS lists the folders of a share one after the other, some 30 a second, however many are asked for
/// at once; asking about a path that is known goes a hundred times faster. A folder whose date did not
/// change holds the same names: only its files are asked about, each time, since a file can change
/// without its folder's date changing. A folder that changed is listed again.
///
/// It only saves time: lost or damaged, everything is listed again.
public final class SyncMemory: @unchecked Sendable {
    enum Kind: UInt8 { case file, folder, other }
    struct Item: Equatable {
        var name: String, kind: Kind, size: UInt64 = 0, modified = 0.0, created = 0.0
        /// As lstat tells it; nil when nothing is there, or it cannot be asked.
        static func ask(_ path: String, name: String) -> Item? {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            func date(_ t: timespec) -> Double { Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }
            let type = st.st_mode & S_IFMT
            return Item(name: name, kind: type == S_IFDIR ? .folder : type == S_IFREG ? .file : .other,
                        size: type == S_IFREG ? UInt64(max(0, st.st_size)) : 0, modified: date(st.st_mtimespec), created: date(st.st_birthtimespec))
        }
    }
    struct Folder: Equatable {
        /// The folder's own date (ns), read before it was listed; 0: not to be relied on.
        var date: Int64
        var listed: Double
        var items: [Item]
    }

    /// A change within the same tick of the server's clock would not show in the folder's date.
    static let settled = 60.0
    /// After one to two weeks a folder is listed again whatever its date says (not all on one day).
    static let week = 7 * 86400.0

    private let lock = NSLock()
    private var known: [PathBytes: Folder] = [:], seen: [PathBytes: Folder] = [:]
    /// False once a folder was found to hold other names under the same date: some volumes (FAT) do not
    /// date their folders.
    public private(set) var isTrusted = true
    /// Folders asked from the volume, and folders whose names were remembered, this time.
    private(set) var asked = 0, recalled = 0
    let now: Date
    let relist: Bool

    /// - Parameter relist: lists everything, and learns from it.
    public init(now: Date = Date(), relist: Bool = false) { self.now = now; self.relist = relist }

    static func date(of folder: String) -> Int64? {
        var st = stat()
        guard stat(folder, &st) == 0 else { return nil }
        return Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }
    /// What `folder` held, if that can be relied on.
    func items(_ folder: String, date: Int64?) -> [Item]? {
        lock.withLock {
            guard isTrusted, !relist, let date, date != 0, let f = known[PathBytes(folder)], f.date == date else { return nil }
            let age = now.timeIntervalSince1970 - f.listed, spread = Double(folder.utf8.reduce(UInt32(7)) { $0 &* 31 &+ UInt32($1) } % 1000) / 1000
            return age >= 0 && age < Self.week * (1 + spread) ? f.items : nil
        }
    }
    /// - Parameter date: read before the folder was listed.
    func learn(_ folder: String, date: Int64?, items: [Item], listed: Bool) {
        lock.withLock {
            if listed { asked += 1 } else { recalled += 1 }
            let k = PathBytes(folder), old = known[k], t = now.timeIntervalSince1970
            if listed, let old, let date, old.date == date, old.items.map({ PathBytes($0.name) }).sorted() != items.map({ PathBytes($0.name) }).sorted() { isTrusted = false }
            let safe = date.map { Double($0) / 1e9 < Date().timeIntervalSince1970 - Self.settled } ?? false
            seen[k] = Folder(date: safe ? date! : 0, listed: listed ? t : old?.listed ?? t, items: items)
        }
    }
    /// - Parameter whole: the listing went to its end: what was not met is gone. Else it is kept for next time.
    func finish(whole: Bool) {
        lock.withLock {
            known = whole ? seen : known.merging(seen) { $1 }
            seen = [:]
        }
    }
    public var count: Int { lock.withLock { known.count } }

    // MARK: On disk

    private static let mark = Data("ARTREE01".utf8)

    public func data() -> Data {
        lock.withLock {
            var d = Self.mark
            func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            func put(_ s: String) { let u = Array(s.utf8); put(UInt32(u.count)); d.append(contentsOf: u) }
            put(UInt8(isTrusted ? 1 : 0)); put(UInt32(known.count))
            for (k, f) in known {
                put(k.text); put(f.date); put(f.listed.bitPattern); put(UInt32(f.items.count))
                for i in f.items { put(i.name); put(i.kind.rawValue); put(i.size); put(i.modified.bitPattern); put(i.created.bitPattern) }
            }
            return d + Data(HashAlgorithm.xxh128.digest(of: d).utf8)
        }
    }
    /// Nil when it is not one, or damaged.
    public init?(data: Data, now: Date = Date(), relist: Bool = false) {
        self.now = now; self.relist = relist
        let sum = 32
        guard data.count > Self.mark.count + sum, data.prefix(Self.mark.count) == Self.mark,
              Data(HashAlgorithm.xxh128.digest(of: Data(data.dropLast(sum))).utf8) == Data(data.suffix(sum)) else { return nil }
        let ok: Bool = data.withUnsafeBytes { raw in
            var at = Self.mark.count
            let end = raw.count - sum
            func int<T: FixedWidthInteger>(_: T.Type) -> T? {
                guard at + MemoryLayout<T>.size <= end else { return nil }
                defer { at += MemoryLayout<T>.size }
                return T(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: T.self))
            }
            func text() -> String? {
                guard let n = int(UInt32.self).map(Int.init), at + n <= end else { return nil }
                defer { at += n }
                return String(decoding: raw[at..<(at + n)], as: UTF8.self)
            }
            guard let trusted = int(UInt8.self), let folders = int(UInt32.self) else { return false }
            isTrusted = trusted == 1
            for _ in 0..<folders {
                guard let path = text(), let date = int(Int64.self), let listed = int(UInt64.self), let n = int(UInt32.self) else { return false }
                var f = Folder(date: date, listed: Double(bitPattern: listed), items: [])
                for _ in 0..<n {
                    guard let name = text(), let k = int(UInt8.self).flatMap(Kind.init), let size = int(UInt64.self), let m = int(UInt64.self), let c = int(UInt64.self) else { return false }
                    f.items.append(Item(name: name, kind: k, size: size, modified: Double(bitPattern: m), created: Double(bitPattern: c)))
                }
                known[PathBytes(path)] = f
            }
            return at == end
        }
        guard ok else { return nil }
    }
}

/// A path told apart by its bytes: two that differ only in Unicode form are one `String` key, and can be
/// two folders on a server.
struct PathBytes: Hashable, Comparable {
    let text: String
    init(_ s: String) { text = s }
    static func == (a: PathBytes, b: PathBytes) -> Bool { a.text.utf8.elementsEqual(b.text.utf8) }
    static func < (a: PathBytes, b: PathBytes) -> Bool { a.text.utf8.lexicographicallyPrecedes(b.text.utf8) }
    func hash(into h: inout Hasher) { for x in text.utf8 { h.combine(x) } }
}
