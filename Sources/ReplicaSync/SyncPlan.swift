import Foundation

public struct SyncOptions: Sendable {
    /// Copy only from this side to the other. Nil: both ways.
    public var only: SyncSide?
    /// Give the other side's files the names and folders they have on this side. Nil: names are left.
    public var namesFrom: SyncSide?
    /// Copy also what only looks like something on the other side.
    public var copySimilar = false
    /// Files at one path with one size are read and compared too.
    public var checkSame = false
    public init() {}
}

/// What a two-way copy will do, and what it leaves for a person to decide. Nothing in it deletes or
/// replaces a file.
public struct SyncPlan: Sendable {
    /// One thing under two names or in two places.
    public struct Pair: Sendable, Equatable { public var a: SyncFile; public var b: SyncFile; public var why = "" }
    public struct Copy: Sendable, Equatable {
        public var from: SyncSide
        public var file: SyncFile
        /// Relative path on the other side: in the folder that corresponds there, whatever its name.
        public var to: String
        public var elsewhere: Bool { SyncPath.key(to) != SyncPath.key(file.path) }
    }
    public struct Move: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var to: String }
    /// A file not copied, and what it is held against on the other side.
    public struct Held: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var like: String; public var why: String }

    public var same = 0
    public var moves: [Move] = []
    public var copies: [Copy] = []
    /// The same contents under another name or in another folder: not copied.
    public var renamed: [Pair] = []
    /// A second copy of something the other side has once: not copied.
    public var duplicates: [Held] = []
    /// One name, different contents: neither is copied.
    public var conflicts: [Pair] = []
    /// Looks like something on the other side, or could not be compared: not copied.
    public var held: [Held] = []

    public func bytes(from side: SyncSide) -> UInt64 { copies.reduce(0) { $0 + ($1.from == side ? $1.file.size : 0) } }

    /// - Parameter digest: the contents of a file, comparable between the sides; nil when unreadable.
    ///   Called from several threads.
    public static func make(a: SyncTree, b: SyncTree, options: SyncOptions = SyncOptions(),
                            digest: @escaping @Sendable (SyncSide, SyncFile) -> String?) -> SyncPlan {
        let first = SyncPlanner(a, b, options, digest)
        var plan = first.run()
        guard let reference = options.namesFrom else { return plan }

        // Names first, then the copies, worked out on the folders as the renames leave them.
        let side = reference.other, tree = side == .a ? a : b
        var taken = Set(tree.files.map { SyncPath.key($0.path) }).union(tree.folders.keys)
        var moves: [Int: String] = [:], list: [Move] = []
        for (ia, ib) in first.pairs.sorted(by: { $0.a < $1.a }) {
            let i = side == .a ? ia : ib
            let to = tree.spelled((reference == .a ? a.files[ia] : b.files[ib]).path)
            guard taken.insert(SyncPath.key(to)).inserted else { continue }       // stays listed as renamed
            moves[i] = to
            list.append(Move(side: side, file: tree.files[i], to: to))
        }
        let moved = tree.moving(moves)
        // Read where they are now, not where they will be.
        let now = Dictionary(moves.map { (moved.files[$0.key].path, tree.files[$0.key]) }, uniquingKeysWith: { x, _ in x })
        plan = SyncPlanner(side == .a ? moved : a, side == .b ? moved : b, options, { s, f in
            digest(s, s == side ? now[f.path] ?? f : f)
        }).run()
        plan.moves = list
        return plan
    }
}

/// Works out a plan. Contents decide first (a file of the same size and digest is the same file,
/// whatever it is called); they also show which folder is which on the other side. Then names that
/// differ only in writing. What merely resembles is held.
private final class SyncPlanner {
    let trees: [SyncSide: SyncTree]
    let options: SyncOptions
    let digest: @Sendable (SyncSide, SyncFile) -> String?
    var plan = SyncPlan()
    /// Files found on the other side, by index in `files`.
    var pairs: [(a: Int, b: Int)] = []
    private var left: [SyncSide: Set<Int>] = [:]
    /// Folder → folders of the other side that hold the same files → how much says so. By key.
    private var votes: [SyncSide: [String: [String: Int]]] = [.a: [:], .b: [:]]
    private var digests: [SyncSide: [Int: String]] = [.a: [:], .b: [:]]
    private var unreadable: [SyncSide: Set<Int>] = [.a: [], .b: []]
    private var places: [SyncSide: [String: Place]] = [.a: [:], .b: [:]]
    private var subfolders: [SyncSide: [String: [String]]] = [:]
    private var pathIndex: [SyncSide: [String: Int]] = [:]
    private var inFolder: [SyncSide: [String: [Int]]] = [:]

    /// From this size on, equal contents are proof wherever the files are. Smaller ones (covers,
    /// sidecars, empty subtitles) can be alike in unrelated folders: they count only between folders
    /// that correspond.
    static let telling: UInt64 = 1 << 20

    private enum Place { case there(String), new(String), held(like: String, why: String) }

    init(_ a: SyncTree, _ b: SyncTree, _ options: SyncOptions, _ digest: @escaping @Sendable (SyncSide, SyncFile) -> String?) {
        trees = [.a: a, .b: b]; self.options = options; self.digest = digest
        for (s, t) in trees {
            left[s] = Set(t.files.indices)
            pathIndex[s] = Dictionary(t.files.enumerated().map { (SyncPath.key($1.path), $0) }, uniquingKeysWith: { x, _ in x })
            inFolder[s] = Dictionary(grouping: t.files.indices) { SyncPath.key(SyncPath.parent(t.files[$0].path)) }
            subfolders[s] = Dictionary(grouping: t.folders.values.filter { !$0.isEmpty }) { SyncPath.key(SyncPath.parent($0)) }
        }
    }

    private func file(_ s: SyncSide, _ i: Int) -> SyncFile { trees[s]!.files[i] }
    private func folderKey(_ s: SyncSide, _ i: Int) -> String { SyncPath.key(SyncPath.parent(file(s, i).path)) }
    private func rest(_ s: SyncSide) -> [Int] { left[s]!.sorted { file(s, $0).path < file(s, $1).path } }
    private func settle(_ a: Int, _ b: Int) { left[.a]!.remove(a); left[.b]!.remove(b) }

    func run() -> SyncPlan {
        matchPaths()
        matchContents()
        for s in [SyncSide.a, .b] { for i in rest(s) where left[s]!.contains(i) { decide(s, i) } }
        plan.copies.sort { ($0.from.rawValue, $0.to) < ($1.from.rawValue, $1.to) }
        return plan
    }

    // MARK: Same path

    private func matchPaths() {
        let a = trees[.a]!.files, b = trees[.b]!.files
        let exact = Dictionary(b.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { x, _ in x })
        var found: [(Int, Int)] = []
        for (i, f) in a.enumerated() { if let j = exact[f.path] { found.append((i, j)); settle(i, j) } }
        for i in rest(.a) {
            if let j = pathIndex[.b]![SyncPath.key(a[i].path)], left[.b]!.contains(j) { found.append((i, j)); settle(i, j) }
        }
        if options.checkSame {
            let sized = found.filter { a[$0.0].size == b[$0.1].size }
            read(sized.map { (.a, $0.0) } + sized.map { (.b, $0.1) })
        }
        for (i, j) in found {
            if a[i].size != b[j].size { plan.conflicts.append(.init(a: a[i], b: b[j], why: "same path, different sizes")) }
            else if options.checkSame, digests[.a]![i] == nil || digests[.b]![j] == nil {
                plan.held.append(.init(side: .a, file: a[i], like: b[j].path, why: "could not be read to compare it"))
            } else if options.checkSame, digests[.a]![i] != digests[.b]![j] {
                plan.conflicts.append(.init(a: a[i], b: b[j], why: "same path and size, different contents"))
            } else { plan.same += 1 }
        }
    }

    // MARK: Same contents

    private func read(_ wanted: [(SyncSide, Int)]) {
        let work = wanted.filter { digests[$0.0]![$0.1] == nil && !unreadable[$0.0]!.contains($0.1) }
        let files = work.map { file($0.0, $0.1) }, digest = self.digest
        let next = Counter(), found = Results()
        DispatchQueue.concurrentPerform(iterations: min(8, work.count)) { _ in
            while let k = next.take(below: work.count) { found.set(k, digest(work[k].0, files[k])) }
        }
        for (k, w) in work.enumerated() {
            if let d = found.get(k) { digests[w.0]![w.1] = d } else { unreadable[w.0]!.insert(w.1) }
        }
    }

    private func matchContents() {
        // Only files whose size is found on the other side are read.
        var bySize: [SyncSide: [UInt64: [Int]]] = [:]
        for s in [SyncSide.a, .b] {
            bySize[s] = Dictionary(grouping: trees[s]!.files.indices.filter { i in
                let n = file(s, i).size
                return n >= Self.telling || (n > 0 && left[s]!.contains(i))
            }) { file(s, $0).size }
        }
        var wanted: [SyncSide: Set<Int>] = [.a: [], .b: []]
        for s in [SyncSide.a, .b] {
            for i in left[s]! {
                guard file(s, i).size > 0, let like = bySize[s.other]![file(s, i).size] else { continue }
                wanted[s]!.insert(i); wanted[s.other]!.formUnion(like)
            }
        }
        read(wanted[.a]!.sorted().map { (.a, $0) } + wanted[.b]!.sorted().map { (.b, $0) })

        // Big files: a pair wherever they are, the best resemblance of name first.
        let big = pairUp { self.file($0, $1).size >= Self.telling }
        for (i, j) in big { accept(i, j) }
        // Small ones first only say which folder may be which…
        let small = pairUp { self.file($0, $1).size < Self.telling }
        var together: [String: [String: Int]] = [:]
        for (i, j) in big { vote(folderKey(.a, i), folderKey(.b, j), 1) }
        for (i, j) in small { together[folderKey(.a, i), default: [:]][folderKey(.b, j), default: 0] += 1 }
        for (fa, partners) in together {
            for (fb, n) in partners where n >= 2 && n * 2 >= min(inFolder[.a]![fa]!.count, inFolder[.b]![fb]!.count) { vote(fa, fb, 1) }
        }
        // … then pair between folders that correspond.
        for s in [SyncSide.a, .b] {
            let o = s.other
            let there = Dictionary(grouping: left[o]!.filter { digests[o]![$0] != nil }) { folderKey(o, $0) + "\u{0}" + digests[o]![$0]! }
            for i in rest(s) {
                guard let d = digests[s]![i] else { continue }
                var partners = Array((votes[s]![folderKey(s, i)] ?? [:]).keys).sorted()
                if case .there(let p) = place(s, SyncPath.parent(file(s, i).path)) { partners.insert(SyncPath.key(p), at: 0) }
                let candidates = partners.flatMap { there[$0 + "\u{0}" + d] ?? [] }.filter { left[o]!.contains($0) }
                let name = SyncNames.fileKey(SyncPath.name(file(s, i).path))
                guard let j = candidates.first(where: { SyncNames.fileKey(SyncPath.name(file(o, $0).path)) == name }) ?? candidates.first else { continue }
                s == .a ? accept(i, j) : accept(j, i)
            }
        }
        // A second copy of a big file the other side has.
        for s in [SyncSide.a, .b] {
            let o = s.other
            let all = Dictionary(digests[o]!.filter { file(o, $0.key).size >= Self.telling }.map { ($1, $0) }, uniquingKeysWith: min)
            for i in rest(s) {
                guard file(s, i).size >= Self.telling, let d = digests[s]![i], let j = all[d], file(o, j).size == file(s, i).size else { continue }
                plan.duplicates.append(.init(side: s, file: file(s, i), like: file(o, j).path, why: "the other side has it once"))
                left[s]!.remove(i)
            }
        }
    }

    private func accept(_ i: Int, _ j: Int) {
        pairs.append((i, j))
        plan.renamed.append(.init(a: file(.a, i), b: file(.b, j)))
        settle(i, j)
    }

    /// Files left with the same contents, one to one: same folder name and file name, then same file
    /// name, then in order.
    private func pairUp(_ wanted: (SyncSide, Int) -> Bool) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var lists: [SyncSide: [Int]] = [:]
        for s in [SyncSide.a, .b] { lists[s] = rest(s).filter { digests[s]![$0] != nil && wanted(s, $0) } }
        for level in 0..<3 {
            func name(_ s: SyncSide, _ i: Int) -> String {
                let p = file(s, i).path, head = digests[s]![i]! + "/\(file(s, i).size)/"
                if level == 2 { return head }
                let n = head + SyncNames.fileKey(SyncPath.name(p))
                return level == 1 ? n : n + "/" + SyncNames.key(SyncPath.name(SyncPath.parent(p)))
            }
            var there = Dictionary(grouping: lists[.b]!.reversed()) { name(.b, $0) }
            var used = Set<Int>(), usedB = Set<Int>()
            for i in lists[.a]! {
                if let j = there[name(.a, i)]?.popLast() { out.append((i, j)); used.insert(i); usedB.insert(j) }
            }
            lists[.a]!.removeAll { used.contains($0) }
            lists[.b]!.removeAll { usedB.contains($0) }
        }
        return out
    }

    /// Folder `a` holds what folder `b` holds; so do the folders above, as long as the names agree
    /// (`Show/Season 1` and `Show (2013)/Season 1`: `Show` is `Show (2013)`).
    private func vote(_ a: String, _ b: String, _ n: Int) {
        var x = a, y = b
        while x != y, !x.isEmpty, !y.isEmpty {
            votes[.a]![x, default: [:]][y, default: 0] += n
            votes[.b]![y, default: [:]][x, default: 0] += n
            guard SyncNames.key(SyncPath.name(x)) == SyncNames.key(SyncPath.name(y)) else { return }
            x = SyncPath.parent(x); y = SyncPath.parent(y)
        }
    }

    // MARK: Which folder is which

    /// Where the contents of `folder` (on `s`) go on the other side.
    private func place(_ s: SyncSide, _ folder: String) -> Place {
        let key = SyncPath.key(folder)
        if let known = places[s]![key] { return known }
        let p = findPlace(s, folder, key)
        places[s]![key] = p
        return p
    }

    private func findPlace(_ s: SyncSide, _ folder: String, _ key: String) -> Place {
        let o = s.other, there = trees[o]!.folders
        if let same = there[key] { return .there(same) }
        if let v = votes[s]![key], let best = v.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
           best.value * 2 > v.values.reduce(0, +), let f = there[best.key] { return .there(f) }
        let name = SyncPath.name(folder)
        switch place(s, SyncPath.parent(folder)) {
        case .held(let like, let why): return .held(like: like, why: why)
        case .new(let p): return .new(SyncPath.join(p, name))
        case .there(let p):
            // Only folders that have no counterpart yet on this side.
            let free = (subfolders[o]![SyncPath.key(p)] ?? []).sorted().filter {
                trees[s]!.folders[SyncPath.key($0)] == nil && votes[o]![SyncPath.key($0)] == nil
            }
            let same = free.filter { SyncNames.key(SyncPath.name($0)) == SyncNames.key(name) }
            if same.count == 1 { return .there(same[0]) }
            if same.count > 1 { return .held(like: same[0], why: "several folders have this name, written differently") }
            if !options.copySimilar {
                for f in free { if let why = SyncNames.resembles(name, SyncPath.name(f)) { return .held(like: f, why: "folder: " + why) } }
            }
            return .new(SyncPath.join(p, name))
        }
    }

    // MARK: What is on one side only

    private var planned = Set<String>()

    private func decide(_ s: SyncSide, _ i: Int) {
        let o = s.other, f = file(s, i), name = SyncPath.name(f.path)
        func hold(_ like: String, _ why: String) { plan.held.append(.init(side: s, file: f, like: like, why: why)); left[s]!.remove(i) }
        func conflict(_ j: Int, _ why: String) {
            let g = file(o, j)
            plan.conflicts.append(s == .a ? .init(a: f, b: g, why: why) : .init(a: g, b: f, why: why))
            left[s]!.remove(i); left[o]!.remove(j)
        }
        if unreadable[s]!.contains(i) { return hold("", "could not be read to compare it") }
        if f.size > 0, let j = unreadable[o]!.sorted().first(where: { file(o, $0).size == f.size }) {
            return hold(file(o, j).path, "a file of the same size there could not be read")
        }
        let folder: String
        switch place(s, SyncPath.parent(f.path)) {
        case .held(let like, let why): return hold(like, why)
        case .new(let p): folder = p
        case .there(let p):
            folder = p
            if let j = pathIndex[o]![SyncPath.key(SyncPath.join(p, name))] {
                // The file there may already be the counterpart of another one here.
                if left[o]!.contains(j) { return conflict(j, "same name in the same folder, different contents") }
                if f.size > 0, f.size == file(o, j).size { read([(s, i), (o, j)]) }      // small ones settled by path were not
                if let d = digests[s]![i], d == digests[o]![j], f.size == file(o, j).size {
                    plan.duplicates.append(.init(side: s, file: f, like: file(o, j).path, why: "the other side has it once"))
                    left[s]!.remove(i)
                    return
                }
                return hold(file(o, j).path, "that name is taken there by another file")
            }
            let others = (inFolder[o]![SyncPath.key(p)] ?? []).filter { left[o]!.contains($0) }
            let key = SyncNames.fileKey(name), ext = (name as NSString).pathExtension.lowercased()
            if let j = others.first(where: { SyncNames.fileKey(SyncPath.name(file(o, $0).path)) == key }) {
                return conflict(j, "same name written differently, different contents")
            }
            if !options.copySimilar {
                for j in others {
                    let n = SyncPath.name(file(o, j).path) as NSString
                    guard n.pathExtension.lowercased() == ext,
                          let why = SyncNames.resembles((name as NSString).deletingPathExtension, n.deletingPathExtension) else { continue }
                    return conflict(j, "different contents, but " + why)
                }
            }
        }
        left[s]!.remove(i)
        if let only = options.only, only != s { return }
        let to = SyncPath.join(folder, name)
        guard trees[o]!.folders[SyncPath.key(to)] == nil, planned.insert(o.rawValue + SyncPath.key(to)).inserted else {
            return hold(to, "that name is taken there")
        }
        plan.copies.append(.init(from: s, file: f, to: to))
    }
}

final class Counter: @unchecked Sendable {
    private var n = 0
    private let lock = NSLock()
    func take(below end: Int) -> Int? { lock.withLock { guard n < end else { return nil }; n += 1; return n - 1 } }
}

private final class Results: @unchecked Sendable {
    private var found: [Int: String] = [:]
    private let lock = NSLock()
    func set(_ k: Int, _ v: String?) { lock.withLock { found[k] = v } }
    func get(_ k: Int) -> String? { lock.withLock { found[k] } }
}
