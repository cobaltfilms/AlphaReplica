import Foundation

/// What both sides held when they were last known to agree, pair by pair. It is what tells "removed
/// here" from "never copied", and "changed on one side" from "changed on both".
public struct SyncBaseline: Sendable, Equatable {
    public struct State: Sendable, Equatable {
        public var path: String, size: UInt64, modified: Double
        public init(path: String, size: UInt64, modified: Double) {
            self.path = path.precomposedStringWithCanonicalMapping; self.size = size; self.modified = modified
        }
        init(_ f: SyncFile) { self.init(path: f.path, size: f.size, modified: f.modified?.timeIntervalSince1970 ?? 0) }
        func isStill(_ f: SyncFile) -> Bool { size == f.size && abs(modified - (f.modified?.timeIntervalSince1970 ?? 0)) < 0.001 }
    }
    public struct Entry: Sendable, Equatable {
        public var a: State, b: State
        /// The contents differ and a person said to leave it so.
        public var differs = false
        subscript(_ s: SyncSide) -> State { get { s == .a ? a : b } set { if s == .a { a = newValue } else { b = newValue } } }
        var onePlace: Bool { SyncPath.key(a.path) == SyncPath.key(b.path) }
    }

    /// Which volumes these were: another disk mounted at the same place has no last known state.
    public var volumes: [String]
    private var list: [Int: Entry] = [:]
    private var byPath: [SyncSide: [String: Int]] = [.a: [:], .b: [:]]
    private var next = 0

    public init(volumes: [String] = []) { self.volumes = volumes }
    public var count: Int { list.count }
    public var entries: [Entry] { list.sorted { $0.key < $1.key }.map(\.value) }
    func entry(_ s: SyncSide, _ path: String) -> Entry? { byPath[s]![SyncPath.key(path)].flatMap { list[$0] } }

    /// These two are the same thing now; whatever was known of either is replaced.
    public mutating func learn(_ a: State, _ b: State, differs: Bool = false) {
        forget(.a, a.path); forget(.b, b.path)
        list[next] = Entry(a: a, b: b, differs: differs)
        byPath[.a]![SyncPath.key(a.path)] = next; byPath[.b]![SyncPath.key(b.path)] = next
        next += 1
    }
    public mutating func forget(_ s: SyncSide, _ path: String) {
        guard let i = byPath[s]![SyncPath.key(path)], let e = list.removeValue(forKey: i) else { return }
        byPath[.a]![SyncPath.key(e.a.path)] = nil; byPath[.b]![SyncPath.key(e.b.path)] = nil
    }
    /// A file took another path on side `s`; the pair stays one.
    mutating func moved(_ s: SyncSide, from: String, to: String) {
        guard var e = entry(s, from) else { return }
        forget(s, from)
        e[s].path = to.precomposedStringWithCanonicalMapping
        learn(e.a, e.b, differs: e.differs)
    }

    // MARK: On disk

    private struct Columns: Codable {
        var version = 1
        var volumes: [String]
        var pathA: [String] = [], sizeA: [UInt64] = [], dateA: [Double] = []
        /// Empty: the same path as on A.
        var pathB: [String] = [], sizeB: [UInt64] = [], dateB: [Double] = [], differs: [Bool] = []
    }
    public func data() throws -> Data {
        var c = Columns(volumes: volumes)
        for e in entries {
            c.pathA.append(e.a.path); c.sizeA.append(e.a.size); c.dateA.append(e.a.modified)
            c.pathB.append(e.b.path == e.a.path ? "" : e.b.path); c.sizeB.append(e.b.size); c.dateB.append(e.b.modified); c.differs.append(e.differs)
        }
        let p = PropertyListEncoder(); p.outputFormat = .binary
        return try p.encode(c)
    }
    public init(data: Data) throws {
        let c = try PropertyListDecoder().decode(Columns.self, from: data), n = c.pathA.count
        guard c.version == 1, [c.sizeA.count, c.dateA.count, c.pathB.count, c.sizeB.count, c.dateB.count, c.differs.count].allSatisfy({ $0 == n }) else {
            throw SyncError("the state of the last sync is damaged")
        }
        self.init(volumes: c.volumes)
        for i in 0..<n {
            learn(State(path: c.pathA[i], size: c.sizeA[i], modified: c.dateA[i]),
                  State(path: c.pathB[i].isEmpty ? c.pathA[i] : c.pathB[i], size: c.sizeB[i], modified: c.dateB[i]), differs: c.differs[i])
        }
    }
}
