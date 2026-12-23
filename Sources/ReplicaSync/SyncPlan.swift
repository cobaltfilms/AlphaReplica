import Foundation

public struct SyncOptions: Sendable, Equatable {
    /// Copy only from this side to the other. Nil: both ways.
    public var only: SyncSide?
    /// This side is the model: the other one becomes the same, what it has more is removed.
    public var mirror: SyncSide?
    /// Arrange the other side's folders as on this side, empty ones too. Nil: each side keeps its own.
    public var foldersFrom: SyncSide?
    /// With `foldersFrom`: files recognised on both sides take their names there too.
    public var sameNames = false
    /// Both at once.
    public var namesFrom: SyncSide? {
        get { sameNames ? foldersFrom : nil }
        set { foldersFrom = newValue; sameNames = newValue != nil }
    }
    /// Copy also what only looks like something on the other side.
    public var copySimilar = false
    /// Files at one path with one size are read and compared too.
    public var checkSame = false

    public enum Once: String, Codable, Sendable, CaseIterable { case ask, replace }
    public enum Both: String, Codable, Sendable, CaseIterable { case ask, newer, a, b }
    public enum Removed: String, Codable, Sendable, CaseIterable { case ask, remove, copyBack = "copy-back" }
    /// Changed on one side since the last sync.
    public var changedOnce = Once.ask
    /// Changed on both, or two versions at one path with no last sync to tell which changed.
    public var changedBoth = Both.ask
    /// On both sides at the last sync, now on one.
    public var removed = Removed.ask
    public init() {}

    /// What cannot be asked together.
    public var problem: String? {
        let model = mirror ?? only
        if let m = mirror, let o = only, m != o { return "a mirror of \(m.rawValue.uppercased()) cannot copy the other way" }
        if let model, let f = foldersFrom, f != model {
            return "\(model.rawValue.uppercased()) is only read in this direction: its folders cannot be arranged as on \(f.rawValue.uppercased())"
        }
        return nil
    }
    /// The side nothing is written on, if any.
    var readOnly: SyncSide? { mirror ?? only }
}

/// What a sync will do, and what it leaves for a person to decide. What it replaces or removes goes to
/// that side's archive.
public struct SyncPlan: Sendable {
    /// One thing under two names or in two places.
    public struct Pair: Sendable, Equatable { public var a: SyncFile; public var b: SyncFile; public var why = ""
        public init(a: SyncFile, b: SyncFile, why: String = "") { self.a = a; self.b = b; self.why = why }
    }
    public struct Copy: Sendable, Equatable {
        public var from: SyncSide
        public var file: SyncFile
        /// Relative path on the other side: in the folder that corresponds there, whatever its name.
        public var to: String
        public init(from: SyncSide, file: SyncFile, to: String) { self.from = from; self.file = file; self.to = to }
        public var elsewhere: Bool { SyncPath.key(to) != SyncPath.key(file.path) }
    }
    public struct Move: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var to: String }
    /// A file not copied, and what it is held against on the other side.
    public struct Held: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var like: String; public var why: String
        public init(side: SyncSide, file: SyncFile, like: String, why: String) { self.side = side; self.file = file; self.like = like; self.why = why }
    }

    /// `file` takes the place of `target` on the other side.
    public struct Replace: Sendable, Equatable { public var from: SyncSide; public var file: SyncFile; public var target: SyncFile; public var why = ""
        public init(from: SyncSide, file: SyncFile, target: SyncFile, why: String = "") { self.from = from; self.file = file; self.target = target; self.why = why }
    }
    public struct Remove: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var why = ""
        public init(side: SyncSide, file: SyncFile, why: String = "") { self.side = side; self.file = file; self.why = why }
    }
    /// Still on `side`; the other side had it, at `was`, at the last sync.
    public struct Gone: Sendable, Equatable { public var side: SyncSide; public var file: SyncFile; public var was: String; public var why: String
        public init(side: SyncSide, file: SyncFile, was: String, why: String) { self.side = side; self.file = file; self.was = was; self.why = why }
    }
    public struct Folder: Sendable, Equatable { public var side: SyncSide; public var path: String }

    public init() {}

    public var same = 0
    public var replaces: [Replace] = []
    public var removes: [Remove] = []
    public var gone: [Gone] = []
    /// Folders to make, and folders to take away if they are empty by then.
    public var newFolders: [Folder] = []
    public var oldFolders: [Folder] = []
    /// Every pair known to be one thing, where it will be once the moves are done.
    public var matched: [Pair] = []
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

    public func bytes(from side: SyncSide) -> UInt64 { 
        copies.reduce(0) { $0 + ($1.from == side ? $1.file.size : 0) } + replaces.reduce(0) { $0 + ($1.from == side ? $1.file.size : 0) }
    }
    public var isIdle: Bool { moves.isEmpty && copies.isEmpty && replaces.isEmpty && removes.isEmpty && newFolders.isEmpty && oldFolders.isEmpty }
    /// What waits for a person. Two names of one thing are only told.
    public var toDecide: Int { conflicts.count + held.count + gone.count }

    /// - Parameters:
    ///   - baseline: what the sides held at the last sync, if known.
    ///   - whole: like `digest`, but always of the whole file: for one changed without changing size.
    ///   - digest: the contents of a file, comparable between the sides; nil when unreadable.
    ///     Both are called from several threads.
    public static func make(a: SyncTree, b: SyncTree, options given: SyncOptions = SyncOptions(), baseline: SyncBaseline? = nil,
                            whole: (@Sendable (SyncSide, SyncFile) -> String?)? = nil,
                            digest: @escaping @Sendable (SyncSide, SyncFile) -> String?,
                            reading: (@Sendable (_ read: Int, _ of: Int) -> Void)? = nil) -> SyncPlan {
        var options = given
        if let m = options.mirror { options.foldersFrom = m; options.sameNames = true; options.copySimilar = true }
        // The second pass asks for the same files again.
        let known = Remembered(), knownWhole = Remembered()
        let ask: @Sendable (SyncSide, SyncFile) -> String? = { s, f in known.get(s, f.disk) { digest(s, f) } }
        let askWhole: @Sendable (SyncSide, SyncFile) -> String? = { s, f in knownWhole.get(s, f.disk) { (whole ?? digest)(s, f) } }
        let first = SyncPlanner(a, b, options, baseline, ask, askWhole)
        first.reading = reading                                      // the second pass has them all
        var plan = first.run()

        // Names first, then the copies, worked out on the folders as the renames leave them.
        let trees: [SyncSide: SyncTree] = [.a: a, .b: b]
        var taken: [SyncSide: Set<String>] = [:]
        for (s, t) in trees { taken[s] = Set(t.files.map { t.key($0.path) }).union(t.ignoresInvisible ? t.folders.values.map(t.key) : Array(t.folders.keys)) }
        var moves: [SyncSide: [Int: String]] = [.a: [:], .b: [:]], list: [Move] = []
        func move(_ side: SyncSide, _ i: Int, to path: String) {
            let t = trees[side]!, f = t.files[i], to = t.spelled(path)
            guard t.key(to) != t.key(f.path), !t.isLeftOut(to), taken[side]!.insert(t.key(to)).inserted else { return }
            moves[side]![i] = to
            list.append(Move(side: side, file: f, to: to))
        }
        if let reference = options.foldersFrom {
            let side = reference.other
            for (ia, ib) in first.pairs.sorted(by: { $0.a < $1.a }) {
                let i = side == .a ? ia : ib, model = trees[reference]!.files[reference == .a ? ia : ib].path
                move(side, i, to: options.sameNames ? model : SyncPath.join(SyncPath.parent(model), SyncPath.name(trees[side]!.files[i].disk)))
            }
        } else {
            // A file moved on one side since the last sync follows on the other.
            for f in first.follows where f.side != options.readOnly { move(f.side, f.file, to: f.to) }
        }
        guard !list.isEmpty || options.foldersFrom != nil else { return plan }
        let moved = [SyncSide.a: a.moving(moves[.a]!), .b: b.moving(moves[.b]!)]
        // Read where they are now, not where they will be.
        var now: [SyncSide: [String: SyncFile]] = [:]
        for (s, m) in moves { now[s] = Dictionary(m.map { (moved[s]!.files[$0.key].path, trees[s]!.files[$0.key]) }, uniquingKeysWith: { x, _ in x }) }
        let places = now
        var after = baseline
        for m in list { after?.moved(m.side, from: m.file.path, to: m.to) }
        let second = SyncPlanner(moved[.a]!, moved[.b]!, options, after, { s, f in ask(s, places[s]![f.path] ?? f) }, { s, f in askWhole(s, places[s]![f.path] ?? f) })
        second.votes = first.votes
        plan = second.run()
        plan.moves = list + plan.moves
        plan.arrangeFolders(options, trees: trees)
        return plan
    }

    /// The empty folders the model has, and those the other side is left with.
    private mutating func arrangeFolders(_ options: SyncOptions, trees: [SyncSide: SyncTree]) {
        guard let model = options.foldersFrom else { return }
        let side = model.other, there = trees[side]!
        var has = Set(there.folders.keys)
        func add(_ path: String) {
            var p = SyncPath.key(SyncPath.parent(path))
            while !p.isEmpty, has.insert(p).inserted { p = SyncPath.parent(p) }
        }
        for c in copies where c.from == model { add(c.to) }
        for m in moves where m.side == side { add(m.to) }
        for (key, path) in trees[model]!.folders.sorted(by: { $0.key > $1.key }) where !has.contains(key) && !there.isLeftOut(path) {
            newFolders.append(Folder(side: side, path: path))          // the deepest first: it makes those above
            has.insert(key); add(path)
        }
        guard options.mirror != nil else { return }
        oldFolders = there.folders.filter { trees[model]!.folders[$0.key] == nil && !trees[model]!.isLeftOut($0.value) }
            .sorted { $0.key > $1.key }.map { Folder(side: side, path: $0.value) }
    }
}

private final class Remembered: @unchecked Sendable {
    private var found: [SyncSide: [String: String?]] = [.a: [:], .b: [:]]
    private let lock = NSLock()
    func get(_ s: SyncSide, _ path: String, _ make: () -> String?) -> String? {
        if let known = lock.withLock({ found[s]![path] }) { return known }
        let v = make()
        lock.withLock { found[s]!.updateValue(v, forKey: path) }
        return v
    }
}

/// Works out a plan. Contents decide first (a file of the same size and digest is the same file,
/// whatever it is called); they also show which folder is which on the other side. Then names that
/// differ only in writing. What merely resembles is held.
private final class SyncPlanner {
    let trees: [SyncSide: SyncTree]
    let options: SyncOptions
    let baseline: SyncBaseline?
    let digest: @Sendable (SyncSide, SyncFile) -> String?
    let whole: @Sendable (SyncSide, SyncFile) -> String?
    var reading: (@Sendable (Int, Int) -> Void)?
    private let readSoFar = Tally()
    var plan = SyncPlan()
    /// Files found on the other side, by index in `files`.
    var pairs: [(a: Int, b: Int)] = []
    /// Files whose counterpart was moved since the last sync, and where to.
    var follows: [(side: SyncSide, file: Int, to: String)] = []
    /// Files whose counterpart at the last sync is not there any more.
    private var was: [SyncSide: [Int: (path: String, changed: Bool)]] = [.a: [:], .b: [:]]
    private var left: [SyncSide: Set<Int>] = [:]
    /// Folder → folders of the other side that hold the same files → how much says so. By key.
    var votes: [SyncSide: [String: [String: Int]]] = [.a: [:], .b: [:]]
    private var digests: [SyncSide: [Int: String]] = [.a: [:], .b: [:]]
    private var unreadable: [SyncSide: Set<Int>] = [.a: [], .b: []]
    private var places: [SyncSide: [String: Place]] = [.a: [:], .b: [:]]
    private var subfolders: [SyncSide: [String: [String]]] = [:]
    private var pathIndex: [SyncSide: [String: Int]] = [:]
    private var inFolder: [SyncSide: [String: [Int]]] = [:]
    /// By `SyncPath.seen`, for a volume that ignores invisible characters.
    private var seenIndex: [SyncSide: [String: Int]] = [:]

    /// From this size on, equal contents are proof wherever the files are. Smaller ones (covers,
    /// sidecars, empty subtitles) can be alike in unrelated folders: they count only between folders
    /// that correspond.
    static let telling: UInt64 = 1 << 20

    private enum Place { case there(String), new(String), held(like: String, why: String) }

    init(_ a: SyncTree, _ b: SyncTree, _ options: SyncOptions, _ baseline: SyncBaseline?,
         _ digest: @escaping @Sendable (SyncSide, SyncFile) -> String?, _ whole: @escaping @Sendable (SyncSide, SyncFile) -> String?) {
        trees = [.a: a, .b: b]; self.options = options; self.baseline = baseline; self.digest = digest; self.whole = whole
        for (s, t) in trees {
            left[s] = Set(t.files.indices)
            pathIndex[s] = Dictionary(t.files.enumerated().map { (SyncPath.key($1.path), $0) }, uniquingKeysWith: { x, _ in x })
            if t.ignoresInvisible { seenIndex[s] = Dictionary(t.files.enumerated().map { (t.key($1.path), $0) }, uniquingKeysWith: { x, _ in x }) }
            inFolder[s] = Dictionary(grouping: t.files.indices) { SyncPath.key(SyncPath.parent(t.files[$0].path)) }
            subfolders[s] = Dictionary(grouping: t.folders.values.filter { !$0.isEmpty }) { SyncPath.key(SyncPath.parent($0)) }
        }
    }

    private func file(_ s: SyncSide, _ i: Int) -> SyncFile { trees[s]!.files[i] }
    /// The file that a new one at `path` would meet.
    private func at(_ s: SyncSide, _ path: String) -> Int? { pathIndex[s]![SyncPath.key(path)] ?? seenIndex[s]?[SyncPath.seen(path)] }
    private func folderKey(_ s: SyncSide, _ i: Int) -> String { SyncPath.key(SyncPath.parent(file(s, i).path)) }
    private func rest(_ s: SyncSide) -> [Int] { left[s]!.sorted { file(s, $0).path < file(s, $1).path } }
    private func settle(_ a: Int, _ b: Int) { left[.a]!.remove(a); left[.b]!.remove(b) }

    private func match(_ a: Int, _ b: Int) { plan.matched.append(.init(a: file(.a, a), b: file(.b, b))); settle(a, b) }

    func run() -> SyncPlan {
        // What the other side has but leaves out is not missing there.
        for s in [SyncSide.a, .b] where !trees[s.other]!.leftOut.isEmpty {
            for i in left[s]! where trees[s.other]!.isLeftOut(file(s, i).path) { left[s]!.remove(i) }
        }
        matchBaseline()
        matchPaths()
        matchContents()
        for s in [SyncSide.a, .b] { for i in rest(s) where left[s]!.contains(i) { decide(s, i) } }
        plan.moves.sort { ($0.side.rawValue, $0.to) < ($1.side.rawValue, $1.to) }
        plan.copies.sort { ($0.from.rawValue, $0.to) < ($1.from.rawValue, $1.to) }
        return plan
    }

    // MARK: Since the last sync

    private func matchBaseline() {
        guard let baseline else { return }
        var look: [(i: Int, j: Int, a: Bool, b: Bool)] = []
        for e in baseline.entries {
            let i = pathIndex[.a]![SyncPath.key(e.a.path)].flatMap { left[.a]!.contains($0) ? $0 : nil }
            let j = pathIndex[.b]![SyncPath.key(e.b.path)].flatMap { left[.b]!.contains($0) ? $0 : nil }
            switch (i, j) {
            case let (i?, j?):
                let ca = !e.a.isStill(file(.a, i)), cb = !e.b.isStill(file(.b, j))
                if ca || cb { look.append((i, j, ca, cb)); left[.a]!.remove(i); left[.b]!.remove(j) }
                else if e.differs { if options.mirror == nil { plan.same += 1; match(i, j) } }
                else if options.checkSame { continue }                    // compared again below, like the others
                else if e.onePlace { plan.same += 1; match(i, j) }
                else { accept(i, j) }
            case let (i?, nil):
                if trees[.b]!.isLeftOut(e.b.path) { left[.a]!.remove(i) }
                else { was[.a]![i] = (e.b.path, !e.a.isStill(file(.a, i))) }
            case let (nil, j?):
                if trees[.a]!.isLeftOut(e.a.path) { left[.b]!.remove(j) }
                else { was[.b]![j] = (e.a.path, !e.b.isStill(file(.b, j))) }
            case (nil, nil): break
            }
        }
        // Another date and the same size: read whole, a change may be anywhere in it.
        let sized = look.indices.filter { file(.a, look[$0].i).size == file(.b, look[$0].j).size }
        let equal = Results(), next = Counter(), whole = self.whole
        let files = sized.map { (file(.a, look[$0].i), file(.b, look[$0].j)) }
        let tally = readSoFar, reading = self.reading
        tally.add(files.count)
        DispatchQueue.concurrentPerform(iterations: min(8, sized.count)) { _ in
            while let k = next.take(below: files.count) {
                defer { tally.one(reading) }
                guard let x = whole(.a, files[k].0), let y = whole(.b, files[k].1) else { continue }
                equal.set(k, x == y ? "same" : "other")
            }
        }
        var answer: [Int: String] = [:]
        for (k, n) in sized.enumerated() { answer[n] = equal.get(k) ?? "unread" }
        for (n, l) in look.enumerated() {
            switch answer[n] {
            case "same"?:
                if SyncPath.key(file(.a, l.i).path) == SyncPath.key(file(.b, l.j).path) { plan.same += 1; match(l.i, l.j) } else { accept(l.i, l.j) }
            case "unread"?:
                plan.held.append(.init(side: .a, file: file(.a, l.i), like: file(.b, l.j).path, why: "could not be read to compare it"))
            default:
                clash(l.i, l.j, l.a && l.b ? "changed on both sides since the last sync" : "changed on \(l.a ? "A" : "B") since the last sync",
                      changed: l.a && l.b ? nil : l.a ? .a : .b)
            }
        }
    }

    /// Two contents for one thing. `changed`: the only side it changed on, when known.
    private func clash(_ i: Int, _ j: Int, _ why: String, changed: SyncSide? = nil, onePlace: Bool = true) {
        settle(i, j)
        let a = file(.a, i), b = file(.b, j)
        var winner = options.mirror
        if winner == nil, let changed { winner = options.changedOnce == .replace ? changed : nil }
        else if winner == nil, onePlace {
            switch options.changedBoth {
            case .ask: break
            case .a: winner = .a
            case .b: winner = .b
            case .newer:
                if let x = a.modified, let y = b.modified, abs(x.timeIntervalSince(y)) > 2 { winner = x > y ? .a : .b }
            }
        }
        if let w = winner, w.other != options.readOnly {
            plan.replaces.append(.init(from: w, file: w == .a ? a : b, target: w == .a ? b : a, why: why))
        } else { plan.conflicts.append(.init(a: a, b: b, why: why)) }
    }

    // MARK: Same path

    private func matchPaths() {
        let a = trees[.a]!.files, b = trees[.b]!.files
        let exact = Dictionary(b.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { x, _ in x })
        var found: [(Int, Int)] = []
        for (i, f) in a.enumerated() where left[.a]!.contains(i) { if let j = exact[f.path], left[.b]!.contains(j) { found.append((i, j)); settle(i, j) } }
        for i in rest(.a) {
            if let j = pathIndex[.b]![SyncPath.key(a[i].path)], left[.b]!.contains(j) { found.append((i, j)); settle(i, j) }
        }
        if options.checkSame {
            let sized = found.filter { a[$0.0].size == b[$0.1].size }
            read(sized.map { (.a, $0.0) } + sized.map { (.b, $0.1) })
        }
        for (i, j) in found {
            if a[i].size != b[j].size { clash(i, j, "same path, different sizes") }
            else if options.checkSame, digests[.a]![i] == nil || digests[.b]![j] == nil {
                plan.held.append(.init(side: .a, file: a[i], like: b[j].path, why: "could not be read to compare it"))
            } else if options.checkSame, digests[.a]![i] != digests[.b]![j] {
                clash(i, j, "same path and size, different contents")
            } else { plan.same += 1; match(i, j) }
        }
    }

    // MARK: Same contents

    private func read(_ wanted: [(SyncSide, Int)]) {
        let work = wanted.filter { digests[$0.0]![$0.1] == nil && !unreadable[$0.0]!.contains($0.1) }
        let files = work.map { file($0.0, $0.1) }, digest = self.digest
        let found = Results(), tally = readSoFar, reading = self.reading
        tally.add(work.count)
        // Half of the readers start with each side: they are two volumes, and neither waits for the other.
        let mine = [SyncSide.a, .b].map { s in work.indices.filter { work[$0].0 == s } }, next = [Counter(), Counter()]
        DispatchQueue.concurrentPerform(iterations: min(8, work.count)) { n in
            for s in [n % 2, 1 - n % 2] {
                while let x = next[s].take(below: mine[s].count) {
                    let k = mine[s][x]
                    found.set(k, digest(work[k].0, files[k])); tally.one(reading)
                }
            }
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
        // A small file moved since the last sync: its old counterpart waits alone on the other side.
        for s in [SyncSide.a, .b] {
            let o = s.other
            func contents(_ t: SyncSide, _ i: Int) -> String { "\(file(t, i).size)/" + digests[t]![i]! }
            let waiting = Dictionary(grouping: was[o]!.filter { !$0.value.changed && left[o]!.contains($0.key) && digests[o]![$0.key] != nil }.map(\.key)) { contents(o, $0) }
            guard !waiting.isEmpty else { continue }
            let new = Dictionary(grouping: left[s]!.filter { was[s]![$0] == nil && digests[s]![$0] != nil }) { contents(s, $0) }
            for (c, there) in waiting where there.count == 1 {
                guard let here = new[c], here.count == 1 else { continue }
                s == .a ? accept(here[0], there[0]) : accept(there[0], here[0])
            }
        }
        if options.mirror != nil { return }
        // A second copy of a big file the other side has.
        for s in [SyncSide.a, .b] {
            let o = s.other
            let all = Dictionary(digests[o]!.filter { file(o, $0.key).size >= Self.telling }.map { ($1, $0) }, uniquingKeysWith: min)
            for i in rest(s) {
                guard was[s]![i] == nil, file(s, i).size >= Self.telling, let d = digests[s]![i], let j = all[d], file(o, j).size == file(s, i).size else { continue }
                plan.duplicates.append(.init(side: s, file: file(s, i), like: file(o, j).path, why: "the other side has it once"))
                left[s]!.remove(i)
            }
        }
    }

    private func accept(_ i: Int, _ j: Int) {
        pairs.append((i, j))
        plan.renamed.append(.init(a: file(.a, i), b: file(.b, j)))
        match(i, j)
        // Together in one place at the last sync, and one of them is still there: the other was moved.
        for (s, mine, other) in [(SyncSide.a, i, j), (.b, j, i)] {
            guard let w = was[s]![mine], !w.changed, SyncPath.key(w.path) == SyncPath.key(file(s, mine).path) else { continue }
            follows.append((s, mine, file(s.other, other).path))
        }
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
        if options.mirror != nil { return .new(trees[o]!.spelled(folder)) }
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
            clash(s == .a ? i : j, s == .a ? j : i, why, onePlace: SyncPath.key(f.path) == SyncPath.key(g.path))
        }
        if unreadable[s]!.contains(i) { return hold("", "could not be read to compare it") }
        if f.size > 0, let j = unreadable[o]!.sorted().first(where: { file(o, $0).size == f.size }) {
            return hold(file(o, j).path, "a file of the same size there could not be read")
        }
        if options.mirror == o {
            plan.removes.append(.init(side: s, file: f, why: "not on \(o.rawValue.uppercased())")); left[s]!.remove(i); return
        }
        // It was on both sides. In one direction, what the copy has lost is only copied again.
        if options.mirror == nil, options.only != s, let w = was[s]![i], options.removed != .copyBack {
            let there = o.rawValue.uppercased()
            left[s]!.remove(i)
            if options.removed == .remove, !w.changed { plan.removes.append(.init(side: s, file: f, why: "removed on \(there) since the last sync")) }
            else { plan.gone.append(.init(side: s, file: f, was: w.path, why: w.changed ? "removed on \(there), changed here since the last sync" : "removed on \(there) since the last sync")) }
            return
        }
        let folder: String
        switch place(s, SyncPath.parent(f.path)) {
        case .held(let like, let why): return hold(like, why)
        case .new(let p): folder = p
        case .there(let p):
            folder = p
            if let j = at(o, SyncPath.join(p, name)) {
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
            let others = options.mirror != nil ? [] : (inFolder[o]![SyncPath.key(p)] ?? []).filter { left[o]!.contains($0) }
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
        let to = SyncPath.join(folder, name)
        var source = f
        // The model has no such file, but its folders say where it belongs.
        if options.foldersFrom == o, trees[s]!.key(to) != trees[s]!.key(f.path) {
            let here = trees[s]!.spelled(to), k = trees[s]!.key(to)
            if at(s, to) == nil, trees[s]!.folders[SyncPath.key(to)] == nil, !trees[s]!.isLeftOut(to), planned.insert("move" + k).inserted {
                plan.moves.append(.init(side: s, file: f, to: here))
                source.path = here.precomposedStringWithCanonicalMapping; source.disk = here
            }
        }
        if let only = options.only, only != s { return }
        guard trees[o]!.folders[SyncPath.key(to)] == nil, planned.insert(o.rawValue + trees[o]!.key(to)).inserted else {
            return hold(to, "that name is taken there")
        }
        plan.copies.append(.init(from: s, file: source, to: to))
    }
}

final class Counter: @unchecked Sendable {
    private var n = 0
    private let lock = NSLock()
    func take(below end: Int) -> Int? { lock.withLock { guard n < end else { return nil }; n += 1; return n - 1 } }
}

private final class Tally: @unchecked Sendable {
    private var done = 0, all = 0
    private let lock = NSLock()
    func add(_ n: Int) { lock.withLock { all += n } }
    func one(_ tell: (@Sendable (Int, Int) -> Void)?) {
        let (d, a) = lock.withLock { () -> (Int, Int) in done += 1; return (done, all) }
        tell?(d, a)
    }
}

private final class Results: @unchecked Sendable {
    private var found: [Int: String] = [:]
    private let lock = NSLock()
    func set(_ k: Int, _ v: String?) { lock.withLock { found[k] = v } }
    func get(_ k: Int) -> String? { lock.withLock { found[k] } }
}
