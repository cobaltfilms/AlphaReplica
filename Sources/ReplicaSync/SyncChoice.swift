import Foundation

/// What a person can do with one line of a plan. The first choice is what the plan proposes.
public struct SyncChoice: Sendable, Equatable, Identifiable {
    public var id: String { title }
    public var title: String
    /// The lines that take the place of this one. Empty: nothing is done.
    public var items: [SyncDocument.Item] = []
    /// These two differ and stay so: not asked again.
    public var leave = false
    /// Paths to leave out of this sync from now on.
    public var leaveOut: String?
    public var isQuestion: Bool { items.first?.action.isQuestion == true }
}

extension SyncDocument.Item {
    public typealias Item = SyncDocument.Item
    /// The file on a side, as a line of its own.
    private func with(_ action: SyncDocument.Action, a: String?, b: String?, from: SyncSide) -> Item {
        var i = self
        i.action = action; i.a = a; i.b = b; i.why = nil
        // `modified` is the date of the file read, `modifiedThere` of the one replaced.
        let onA = dates.a, onB = dates.b
        i.modified = from == .a ? onA : onB
        i.modifiedThere = action.isReplace ? (from == .a ? onB : onA) : nil
        return i
    }
    private var dates: (a: Double?, b: Double?) {
        switch action {
        case .copyBToA, .renameOnB, .replaceOnA, .removeOnB, .goneFromA: return (modifiedThere, modified)
        case .toCheck, .secondCopy: return sizeA != nil ? (modified, nil) : (nil, modified)
        default: return (modified, modifiedThere)
        }
    }
    /// The side a line about one file is about.
    private var lone: SyncSide { sizeA != nil ? .a : .b }

    static func labelled(_ path: String, _ mark: String) -> String {
        let name = SyncPath.name(path) as NSString, ext = name.pathExtension
        return SyncPath.join(SyncPath.parent(path), name.deletingPathExtension + " (\(mark))" + (ext.isEmpty ? "" : "." + ext))
    }

    /// `readOnly`: the side nothing may be written on.
    public func choices(readOnly: SyncSide? = nil) -> [SyncChoice] {
        let onA = readOnly != .a, onB = readOnly != .b
        var proposed = SyncChoice(title: action.title, items: [self])
        var out: [SyncChoice] = []
        func add(_ t: String, _ i: [Item] = [], leave: Bool = false, out x: String? = nil) { out.append(SyncChoice(title: t, items: i, leave: leave, leaveOut: x)) }
        func both() -> [Item] {
            // B's takes another name, then each goes to the other side.
            guard let a, let b else { return [] }
            let bNew = Self.labelled(b, "B"), aNew = SyncPath.join(SyncPath.parent(a), SyncPath.name(bNew))
            return [with(.renameOnB, a: bNew, b: b, from: .b), with(.copyAToB, a: a, b: b, from: .a), with(.copyBToA, a: aNew, b: bNew, from: .b)]
        }
        switch action {
        case .copyAToB, .copyBToA:
            add("Skip"); add("Leave out from now on", out: action == .copyAToB ? a : b)
        case .renameOnA, .renameOnB, .folderOnA, .folderOnB, .emptyFolderOnA, .emptyFolderOnB:
            add("Skip")
        case .removeOnA:
            add("Skip"); if onB { add("Copy to B", [with(.copyAToB, a: a, b: a, from: .a)]) }
        case .removeOnB:
            add("Skip"); if onA { add("Copy to A", [with(.copyBToA, a: b, b: b, from: .b)]) }
        case .replaceOnA, .replaceOnB, .twoVersions:
            if onB, action != .replaceOnB { add("Keep A", [with(.replaceOnB, a: a, b: b, from: .a)]) }
            if onA, action != .replaceOnA { add("Keep B", [with(.replaceOnA, a: a, b: b, from: .b)]) }
            if onA && onB { add("Keep both", both()) }
            add("Leave both as they are", leave: true)
            if action != .twoVersions { add("Skip") }
        case .goneFromA:
            if onB { add("Remove on B", [with(.removeOnB, a: nil, b: b, from: .b)]) }
            if onA { add("Copy back to A", [with(.copyBToA, a: a ?? b, b: b, from: .b)]) }
            add("Leave out from now on", out: b)
        case .goneFromB:
            if onA { add("Remove on A", [with(.removeOnA, a: a, b: nil, from: .a)]) }
            if onB { add("Copy back to B", [with(.copyAToB, a: a, b: b ?? a, from: .a)]) }
            add("Leave out from now on", out: a)
        case .toCheck, .secondCopy:
            let s = lone, path = s == .a ? a : b, like = s == .a ? b : a
            if let path, s == .a ? onB : onA {
                // Its own path there, or beside what has that name.
                let taken = like.map { SyncPath.seen($0) == SyncPath.seen(path) } ?? false
                let to = taken ? Self.labelled(path, s.rawValue.uppercased()) : path
                add("Copy to \(s.other.rawValue.uppercased())", [s == .a ? with(.copyAToB, a: path, b: to, from: .a) : with(.copyBToA, a: to, b: path, from: .b)])
            }
            if action == .secondCopy, s == .a ? onA : onB, path != nil {
                add("Remove on \(s.rawValue.uppercased())", [with(s == .a ? .removeOnA : .removeOnB, a: s == .a ? path : nil, b: s == .b ? path : nil, from: s)])
            }
            add("Leave out from now on", out: path)
        case .namedDifferently:
            guard let a, let b, SyncPath.key(a) != SyncPath.key(b) else { break }
            if onB { add("Move on B, as on A", [with(.renameOnB, a: a, b: b, from: .b)]) }
            if onA { add("Move on A, as on B", [with(.renameOnA, a: a, b: b, from: .a)]) }
        }
        proposed.title = action.title
        return [proposed] + out
    }
}

extension SyncDocument.Action {
    /// What the line does, in the plan's own column.
    public var title: String {
        switch self {
        case .copyAToB: return "Copy to B"
        case .copyBToA: return "Copy to A"
        case .renameOnA: return "Move on A"
        case .renameOnB: return "Move on B"
        case .replaceOnA: return "Replace on A"
        case .replaceOnB: return "Replace on B"
        case .removeOnA: return "Remove on A"
        case .removeOnB: return "Remove on B"
        case .folderOnA: return "Folder on A"
        case .folderOnB: return "Folder on B"
        case .emptyFolderOnA, .emptyFolderOnB: return "Remove if empty"
        case .namedDifferently: return "Recognised"
        case .secondCopy: return "Leave"
        case .twoVersions, .toCheck, .goneFromA, .goneFromB: return "Decide…"
        }
    }
}
