import Foundation
import ReplicaBatch

/// One copy Cockpit hands over to a workstation: the same films for several people, each on a disk,
/// most files being common to several disks (docs/bridge.md § 13).
public struct CockpitCopy: Codable, Equatable, Sendable, Identifiable {
    /// Where Cockpit read the files: a share, and the folder of it the paths start from.
    public struct Source: Codable, Equatable, Sendable {
        public var server: String
        public var share: String
        public var root: String
        public init(server: String, share: String, root: String) { self.server = server; self.share = share; self.root = root }
    }
    public struct Disk: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        /// Who it is for.
        public var recipient: String?
        /// The numbers stuck on it.
        public var labels: [String]?
        /// The volume Cockpit expects, when it knows it.
        public var volumeUUID: String?
        public var bytes: UInt64
        public init(id: String, name: String, recipient: String? = nil, labels: [String]? = nil, volumeUUID: String? = nil, bytes: UInt64 = 0) {
            self.id = id; self.name = name; self.recipient = recipient; self.labels = labels; self.volumeUUID = volumeUUID; self.bytes = bytes
        }
        public var shownName: String {
            guard let r = recipient, !r.isEmpty, r.localizedCaseInsensitiveCompare(name) != .orderedSame else { return name }
            return "\(name) · \(r)"
        }
    }
    public struct Item: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case file, folder, sequence }
        public var kind: Kind
        /// From the source's root. For a sequence, the folder that holds its files.
        public var path: String
        /// The folder of the disk it goes in; empty: the disk itself.
        public var folder: String
        public var name: String
        public var bytes: UInt64
        /// A sequence: what its files' names start with, and how many there were.
        public var prefix: String?
        public var count: Int?
        /// The disks it goes on.
        public var disks: [String]
        public init(kind: Kind, path: String, folder: String, name: String, bytes: UInt64, prefix: String? = nil, count: Int? = nil, disks: [String]) {
            self.kind = kind; self.path = path; self.folder = folder; self.name = name; self.bytes = bytes
            self.prefix = prefix; self.count = count; self.disks = disks
        }
    }
    public var id: String
    public var name: String
    public var author: String?
    public var source: Source
    /// Only those nobody has taken yet.
    public var disks: [Disk]
    public var items: [Item]
    public init(id: String, name: String, author: String? = nil, source: Source, disks: [Disk], items: [Item]) {
        self.id = id; self.name = name; self.author = author; self.source = source; self.disks = disks; self.items = items
    }

    static let frameExtensions: Set<String> = ["tif", "tiff", "dpx", "exr", "wav", "aif", "aiff"]
    /// `name` is a file of the sequence `prefix`, as Cockpit counts them: the prefix, “.” or “_”, one
    /// number or channel, and the extension of a sequence.
    static func isFrame(_ name: String, of prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let n = name as NSString
        guard frameExtensions.contains(n.pathExtension.lowercased()) else { return false }
        let rest = n.deletingPathExtension.dropFirst(prefix.count)
        guard let first = rest.first, first == "." || first == "_" else { return false }
        let number = rest.dropFirst()
        return !number.isEmpty && !number.contains { $0 == "." || $0 == "_" }
    }

    /// The copy for `disks` (their id, and the folder that is the disk here), as a batch of COPY.
    ///
    /// Files that go on the same disks are one job: read once, written everywhere. A disk that has
    /// files of its own gets them from a second job, once the first is over. The disk's own top folder
    /// is the destination, so that each has one MHL history for all it holds.
    ///
    /// Reads the source (sizes, the files of a sequence) and writes nothing. Throws `BatchRefused` when
    /// what Cockpit saw is not what is there now: what is on the disk must be what was prepared.
    public func batch(root: URL, disks chosen: [(id: String, path: String)]) throws -> Batch {
        var problems: [BatchProblem] = []
        struct Key: Hashable { var from: String, label: String, disks: [String] }
        var order: [Key] = [], includes: [Key: [String]] = [:]
        let fm = FileManager.default
        for item in items {
            let on = chosen.map(\.id).filter(item.disks.contains)
            guard !on.isEmpty else { continue }
            func problem(_ m: String) { problems.append(BatchProblem(field: item.name, m)) }
            let isSequence = item.kind == .sequence
            // Cockpit is another program: a path it sends never leads out of the source or the disk.
            let checked: [(String, mayBeEmpty: Bool)] = [(item.path, false), (item.folder, true), (item.name, false)]
            if let why = checked.lazy.compactMap({ $0.0.isEmpty && $0.mayBeEmpty ? nil : Batch.relativeProblem($0.0) }).first {
                problem("the path Cockpit gives \(why)"); continue
            }
            var parent = item.path.split(separator: "/").map(String.init)
            let last = isSequence ? nil : parent.popLast()
            let folder = item.folder.split(separator: "/").map(String.init)
            if let last, last != item.name { problem("Cockpit gives it another name than its file’s (\(last))"); continue }

            var names: [String]
            let there = parent.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            if isSequence {
                let prefix = item.prefix ?? item.name
                names = ((try? fm.contentsOfDirectory(atPath: there.path)) ?? []).filter { Self.isFrame($0, of: prefix) }.sorted()
                if names.isEmpty { problem("is not in \(there.path) any more"); continue }
                if let n = item.count, n != names.count {
                    problem("has \(names.count) files, and had \(n) when Cockpit prepared the copy: prepare it again"); continue
                }
            } else {
                names = [item.name]
                let u = there.appendingPathComponent(item.name)
                guard let a = try? fm.attributesOfItem(atPath: u.path) else { problem("is not in \(there.path) any more"); continue }
                if item.kind == .file, let size = (a[.size] as? NSNumber)?.uint64Value, size != item.bytes {
                    problem("is \(size) bytes, and was \(item.bytes) when Cockpit prepared the copy: prepare it again"); continue
                }
            }
            // The folders of the disk are most often the source's own: one job then does them all.
            let same = parent.count >= folder.count && Array(parent.suffix(folder.count)) == folder
            let from = same ? parent.dropLast(folder.count).reduce(root) { $0.appendingPathComponent($1, isDirectory: true) } : there
            if same && !folder.isEmpty { names = names.map { item.folder + "/" + $0 } }
            let key = Key(from: from.path, label: same ? "" : item.folder, disks: on)
            if includes[key] == nil { order.append(key) }
            includes[key, default: []] += names
        }
        if order.isEmpty && problems.isEmpty { problems.append(BatchProblem("Cockpit gives nothing to copy on these disks")) }
        guard problems.isEmpty else { throw BatchRefused(problems) }

        // What most disks share first.
        order = order.enumerated().sorted { ($1.element.disks.count, $0.offset) < ($0.element.disks.count, $1.offset) }.map(\.element)
        let path = Dictionary(chosen.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        let shown = Dictionary(disks.map { ($0.id, $0.shownName) }, uniquingKeysWith: { a, _ in a })
        var batch = Batch()
        batch.name = name
        batch.note = "From Cockpit, for " + chosen.map { shown[$0.id] ?? $0.id }.joined(separator: ", ")
        for (i, k) in order.enumerated() {
            var j = BatchJob(id: "\(i + 1)", from: k.from, label: k.label, include: includes[k], to: k.disks.compactMap { path[$0] })
            j.title = "\(name) → " + k.disks.map { shown[$0] ?? $0 }.joined(separator: ", ")
            // Cockpit says of a sealed disk that it was read back.
            j.verify = .readBack
            j.after = order[..<i].enumerated().filter { _, o in
                !Set(o.disks).isDisjoint(with: k.disks) && (o.label.isEmpty || k.label.isEmpty || BatchPlan.overlap(o.label.lowercased(), k.label.lowercased()))
            }.map { "\($0.offset + 1)" }
            batch.jobs.append(j)
        }
        return batch
    }
}

extension Batch {
    /// The same batch without one of its disks; nil when nothing is left. Reads nothing.
    public func without(disk path: String) -> Batch? {
        var b = self
        b.jobs = jobs.compactMap { j in
            var j = j
            j.to.removeAll { $0 == path }
            return j.to.isEmpty ? nil : j
        }
        let left = Set(b.jobs.map(\.id))
        for i in b.jobs.indices { b.jobs[i].after = b.jobs[i].after?.filter(left.contains) }
        return b.jobs.isEmpty ? nil : b
    }
}

// MARK: - The three calls

/// What a disk became.
public enum CockpitDiskState: String, Codable, Sendable { case sealed, failed, stopped }

public struct CockpitClaim: Codable, Equatable, Sendable {
    public struct Agent: Codable, Equatable, Sendable { public var name: String; public init(name: String) { self.name = name } }
    public struct Disk: Codable, Equatable, Sendable {
        public var id: String, volume: String, volumeUUID: String?
        public init(id: String, volume: String, volumeUUID: String?) { self.id = id; self.volume = volume; self.volumeUUID = volumeUUID }
    }
    public var claim: String
    public var agent: Agent
    public var disks: [Disk]
    public init(claim: String, agent: Agent, disks: [Disk]) { self.claim = claim; self.agent = agent; self.disks = disks }
}

public struct CockpitProgress: Codable, Equatable, Sendable {
    public struct Disk: Codable, Equatable, Sendable {
        public var id: String, phase: String, bytes: UInt64
        public init(id: String, phase: String, bytes: UInt64) { self.id = id; self.phase = phase; self.bytes = bytes }
    }
    public var claim: String
    /// Grows with each message of a claim: an older one that arrives late moves nothing back.
    public var seq: Int
    public var disks: [Disk]
    public init(claim: String, seq: Int, disks: [Disk]) { self.claim = claim; self.seq = seq; self.disks = disks }
}

public struct CockpitResult: Codable, Equatable, Sendable {
    public struct Disk: Codable, Equatable, Sendable {
        public var id: String, state: CockpitDiskState, files: Int, bytes: UInt64, message: String
        public init(id: String, state: CockpitDiskState, files: Int, bytes: UInt64, message: String) {
            self.id = id; self.state = state; self.files = files; self.bytes = bytes; self.message = message
        }
    }
    public var claim: String
    public var disks: [Disk]
    public init(claim: String, disks: [Disk]) { self.claim = claim; self.disks = disks }
}

/// Cockpit, or a stand-in for the tests.
public protocol CockpitCopyService: Sendable {
    func copies() async throws -> [CockpitCopy]
    func claim(_ copy: String, _ c: CockpitClaim) async throws
    /// Returns the disks Cockpit asks to stop.
    func progress(_ copy: String, _ p: CockpitProgress) async throws -> [String]
    func result(_ copy: String, _ r: CockpitResult) async throws
}

extension CockpitBridge: CockpitCopyService {
    public static func decodeCopies(_ data: Data) throws -> [CockpitCopy] {
        // A copy of a kind this version does not know is left out, not the whole list.
        struct Lossy: Decodable { var value: CockpitCopy?; init(from d: Decoder) throws { value = try? CockpitCopy(from: d) } }
        struct Envelope: Decodable { var copies: [Lossy] }
        return try JSONDecoder().decode(Envelope.self, from: data).copies.compactMap(\.value)
    }
    public func copies() async throws -> [CockpitCopy] {
        let (data, resp) = try await URLSession.shared.data(for: request("api/replica/copies"))
        try Self.check(resp, data)
        return try Self.decodeCopies(data)
    }
    private func post(_ copy: String, _ what: String, _ body: some Encodable) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: request("api/replica/copies/\(copy)/\(what)", method: "POST", body: JSONEncoder().encode(body)))
        try Self.check(resp, data)
        return data
    }
    public func claim(_ copy: String, _ c: CockpitClaim) async throws { _ = try await post(copy, "claim", c) }
    public func progress(_ copy: String, _ p: CockpitProgress) async throws -> [String] {
        struct Answer: Decodable { var stop: [String]? }
        return (try? JSONDecoder().decode(Answer.self, from: await post(copy, "progress", p)))?.stop ?? []
    }
    public func result(_ copy: String, _ r: CockpitResult) async throws { _ = try await post(copy, "result", r) }
}

extension CockpitBridge.Refusal {
    /// What Cockpit says of the copy itself (`{"error": …}`). Without it a 404 is the address or the
    /// token: Cockpit does not tell a stranger that it is there.
    public var reason: String? {
        struct Body: Decodable { var error: String }
        return (try? JSONDecoder().decode(Body.self, from: Data(message.utf8)))?.error
    }
    /// About this copy, and asking again changes nothing.
    public var isAboutTheCopy: Bool { isPermanent && reason != nil }
}
