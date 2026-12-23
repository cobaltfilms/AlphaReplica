import Foundation

/// A plan that a script left for a person: shown in the app's SYNC, carried out only when they press Sync.
public struct SyncProposal: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var made: Date
    /// A line for the person, shown above the plan.
    public var note: String
    /// The two folders of the sync at that time: it is not a plan of others.
    public var a: String
    public var b: String
    public var document: SyncDocument

    public static func == (x: SyncProposal, y: SyncProposal) -> Bool { x.id == y.id }
    /// Lines that do something, or ask.
    public var lines: Int { document.items.filter { $0.action.isDone || $0.action.isQuestion }.count }
}

extension SyncDocument.Action {
    /// The side it writes on.
    var writes: SyncSide? { isCopy || isReplace ? side?.other : side }
}

extension SyncDocument {
    /// The lines that write on a side that is only read.
    func problems(readOnly: SyncSide?) -> [Problem] {
        guard let readOnly else { return [] }
        return items.indices.filter { items[$0].action.writes == readOnly }
            .map { Problem(item: $0, message: "\(items[$0].action.rawValue) writes on \(readOnly.rawValue.uppercased()), which this sync only reads") }
    }
}

extension SyncStore {
    private func file(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true).appendingPathComponent("proposal.json") }

    /// Changes when the plan that waits does. Nil: none waits.
    public func proposalStamp(_ id: String) -> String? {
        var st = stat()
        guard stat(file(id).path, &st) == 0 else { return nil }
        return "\(st.st_ino)-\(st.st_size)-\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    /// The plan that waits for this sync; nil too when it is of other folders than the sync has now.
    public func proposal(_ t: SyncTask) -> SyncProposal? {
        guard let d = try? Data(contentsOf: file(t.id)), let p = try? Self.read(SyncProposal.self, d), p.a == t.path(.a), p.b == t.path(.b) else { return nil }
        return p
    }

    /// Checks a plan against the sync and the disks, and leaves it for the app; it takes the place of the one
    /// that waited. Every file it names must be there with its size and date: all that is wrong is said at once.
    @discardableResult
    public func propose(_ document: SyncDocument, _ t: SyncTask, note: String = "") throws -> SyncProposal {
        if let p = t.problems.first { throw SyncError("\(t.name): \(p)") }
        let run = try SyncRun(a: t.url(.a), b: t.url(.b))
        // One folder can be written in two ways (/tmp and /private/tmp): the folder itself is compared.
        func same(_ x: String, _ y: URL) -> Bool {
            var p = stat(), q = stat()
            return x == y.path || stat(x, &p) == 0 && stat(y.path, &q) == 0 && p.st_dev == q.st_dev && p.st_ino == q.st_ino
        }
        guard same(document.a, run.a), same(document.b, run.b), document.task == nil || document.task == t.id else {
            throw SyncError("the plan is not of the folders that “\(t.name)” has now")
        }
        var d = document
        d.a = run.a.path; d.b = run.b.path; d.task = t.id; d.result = nil
        var bad = d.problems(readOnly: t.direction.readOnly)
        for i in d.items.indices {
            let x = d.items[i]
            guard let side = x.action.side, !x.action.isNewFolder, !x.action.isOldFolder,
                  let path = side == .a ? x.a : x.b, let size = side == .a ? x.sizeA : x.sizeB else { continue }
            func same(_ f: SyncFile, _ size: UInt64, _ date: Double?) -> Bool { f.size == size && date.map { abs($0 - f.modified!.timeIntervalSince1970) < 0.01 } ?? true }
            func look(_ s: SyncSide, _ path: String, _ size: UInt64, _ date: Double?) -> Double? {
                guard let f = try? run.look(s, path) else { bad.append(.init(item: i, message: "\(path) is not on \(s.rawValue.uppercased())")); return nil }
                if !same(f, size, date) { bad.append(.init(item: i, message: "\(path) changed on \(s.rawValue.uppercased()) since the plan")) }
                return f.modified?.timeIntervalSince1970
            }
            // A date left out is filled in: the file must not change until the person presses Sync.
            d.items[i].modified = look(side, path, size, x.modified) ?? x.modified
            if x.action.isReplace, let there = side == .a ? x.b : x.a, let its = side == .a ? x.sizeB : x.sizeA {
                d.items[i].modifiedThere = look(side.other, there, its, x.modifiedThere) ?? x.modifiedThere
            }
        }
        bad.sort { ($0.item ?? -1) < ($1.item ?? -1) }
        guard bad.isEmpty else { throw SyncDocument.Refused(problems: bad) }
        let p = SyncProposal(id: UUID().uuidString.lowercased(), made: Date(), note: note, a: t.path(.a), b: t.path(.b), document: d)
        guard p.lines > 0 else { throw SyncError("the plan has nothing to do or to decide") }
        try Data(Self.text(p).utf8).write(to: file(t.id), options: .atomic)
        return p
    }

    /// Takes the plan that waits away; with `only`, not one that came meanwhile. False: there was none.
    @discardableResult
    public func withdraw(_ id: String, only: String? = nil) throws -> Bool {
        guard let d = try? Data(contentsOf: file(id)) else { return false }
        if let only, (try? Self.read(SyncProposal.self, d))?.id != only { return false }
        try FileManager.default.removeItem(at: file(id))
        return true
    }
}

extension SyncJob {
    /// Carries out the plan a script left, as the person decided on it. It goes on waiting until all of it is done:
    /// one stopped half way, or with files that failed, can be started again and does only what is left.
    public func apply(_ p: SyncProposal, _ decided: SyncDocument, toDecide: Int = 0, retryPause: Double = 2,
                      progress: @escaping @Sendable (_ bytes: Int64, _ files: Int) -> Void = { _, _ in }) throws -> SyncRun.Outcome {
        guard store.proposal(task)?.id == p.id else { throw SyncError("This plan was withdrawn or replaced. Nothing was done.") }
        if let x = decided.problems(readOnly: task.direction.readOnly).first { throw SyncError("\(x.message). Nothing was done.") }
        let o = try apply(run.remaining(decided.plan).plan, toDecide: toDecide, retryPause: retryPause, progress: progress)
        if !o.stopped, o.failures.isEmpty { try store.withdraw(task.id, only: p.id) }
        return o
    }
}
