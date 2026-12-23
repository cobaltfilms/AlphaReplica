import Foundation
import ReplicaEngine

/// A plan as JSON: what `replica sync --json` prints, and what `replica sync --plan` carries out after
/// a script or a person read it, took lines out or decided on others. Keys and actions are only ever added.
public struct SyncDocument: Codable, Sendable {
    public static let version = 1

    public enum Action: String, Codable, Sendable, CaseIterable {
        case copyAToB = "copy-a-to-b", copyBToA = "copy-b-to-a", renameOnA = "rename-on-a", renameOnB = "rename-on-b"
        case namedDifferently = "named-differently", secondCopy = "second-copy", twoVersions = "two-versions", toCheck = "to-check"
        case replaceOnA = "replace-on-a", replaceOnB = "replace-on-b", removeOnA = "remove-on-a", removeOnB = "remove-on-b"
        case goneFromA = "gone-from-a", goneFromB = "gone-from-b"
        case folderOnA = "folder-on-a", folderOnB = "folder-on-b", emptyFolderOnA = "empty-folder-on-a", emptyFolderOnB = "empty-folder-on-b"
        /// The side whose file is read or renamed; nil when nothing is to be done.
        var side: SyncSide? {
            switch self {
            case .copyAToB, .renameOnA, .replaceOnB, .removeOnA, .folderOnA, .emptyFolderOnA: return .a
            case .copyBToA, .renameOnB, .replaceOnA, .removeOnB, .folderOnB, .emptyFolderOnB: return .b
            default: return nil
            }
        }
        var isCopy: Bool { self == .copyAToB || self == .copyBToA }
        var isRename: Bool { self == .renameOnA || self == .renameOnB }
        var isReplace: Bool { self == .replaceOnA || self == .replaceOnB }
        var isRemove: Bool { self == .removeOnA || self == .removeOnB }
        var isNewFolder: Bool { self == .folderOnA || self == .folderOnB }
        var isOldFolder: Bool { self == .emptyFolderOnA || self == .emptyFolderOnB }
        public var isDone: Bool { side != nil }
        /// Waits for a person.
        public var isQuestion: Bool { [.twoVersions, .toCheck, .goneFromA, .goneFromB].contains(self) }
    }

    public struct Item: Codable, Sendable, Equatable {
        public var action: Action
        /// Path on each side, relative to it. A copy: from one, to the other. A rename on a side: that
        /// side's path now, and the other side's, which it takes.
        public var a: String?
        public var b: String?
        public var sizeA: UInt64?
        public var sizeB: UInt64?
        /// The date of the file copied or renamed, in seconds since 1970: refused if it changed.
        public var modified: Double?
        /// The date of the file that is replaced: refused if it changed.
        public var modifiedThere: Double?
        public var why: String?
    }

    public struct Result: Codable, Sendable {
        public var renamed: Int, copied: Int, replaced: Int, removed: Int, purged: Int, bytes: UInt64, alreadyDone: Int, stopped: Bool
        public var failures: [Failure]
        public struct Failure: Codable, Sendable { public var side: SyncSide; public var path: String; public var detail: String }
        public init(_ o: SyncRun.Outcome, alreadyDone: Int) {
            renamed = o.moved; copied = o.copied; replaced = o.replaced; removed = o.removed; purged = o.purged; bytes = o.bytes; stopped = o.stopped; self.alreadyDone = alreadyDone
            failures = o.failures.map { Failure(side: $0.side, path: $0.path, detail: $0.detail) }
        }
    }

    public var version = SyncDocument.version
    /// The saved sync it is a plan of (its id), if any.
    public var task: String?
    public var a: String
    public var b: String
    public var same: Int?
    public var bytesAToB: UInt64?
    public var bytesBToA: UInt64?
    public var items: [Item]
    /// Only once carried out.
    public var result: Result?

    public init(_ p: SyncPlan, a: URL, b: URL) {
        self.a = a.path; self.b = b.path; same = p.same
        bytesAToB = p.bytes(from: .a); bytesBToA = p.bytes(from: .b)
        func one(_ action: Action, _ side: SyncSide, _ f: SyncFile, _ other: String, _ why: String? = nil, dated: Bool = false) -> Item {
            let o = other.isEmpty ? nil : other, date = dated ? f.modified?.timeIntervalSince1970 : nil
            return side == .a ? Item(action: action, a: f.disk, b: o, sizeA: f.size, modified: date, why: why)
                              : Item(action: action, a: o, b: f.disk, sizeB: f.size, modified: date, why: why)
        }
        func two(_ action: Action, _ p: SyncPlan.Pair) -> Item {
            Item(action: action, a: p.a.disk, b: p.b.disk, sizeA: p.a.size, sizeB: p.b.size,
                 modified: p.a.modified?.timeIntervalSince1970, modifiedThere: p.b.modified?.timeIntervalSince1970, why: p.why.isEmpty ? nil : p.why)
        }
        items = p.moves.map { one($0.side == .a ? .renameOnA : .renameOnB, $0.side, $0.file, $0.to, dated: true) }
        items += p.copies.map { one($0.from == .a ? .copyAToB : .copyBToA, $0.from, $0.file, $0.to, dated: true) }
        items += p.replaces.map { x in
            let (fa, fb) = x.from == .a ? (x.file, x.target) : (x.target, x.file)
            return Item(action: x.from == .a ? .replaceOnB : .replaceOnA, a: fa.disk, b: fb.disk, sizeA: fa.size, sizeB: fb.size,
                        modified: x.file.modified?.timeIntervalSince1970, modifiedThere: x.target.modified?.timeIntervalSince1970, why: x.why.isEmpty ? nil : x.why)
        }
        items += p.removes.map { one($0.side == .a ? .removeOnA : .removeOnB, $0.side, $0.file, "", $0.why, dated: true) }
        items += p.newFolders.map { Item(action: $0.side == .a ? .folderOnA : .folderOnB, a: $0.side == .a ? $0.path : nil, b: $0.side == .b ? $0.path : nil) }
        items += p.oldFolders.map { Item(action: $0.side == .a ? .emptyFolderOnA : .emptyFolderOnB, a: $0.side == .a ? $0.path : nil, b: $0.side == .b ? $0.path : nil) }
        items += p.gone.map { one($0.side == .a ? .goneFromB : .goneFromA, $0.side, $0.file, $0.was, $0.why, dated: true) }
        items += p.renamed.map { two(.namedDifferently, $0) }
        items += p.duplicates.map { one(.secondCopy, $0.side, $0.file, $0.like, $0.why) }
        items += p.conflicts.map { two(.twoVersions, $0) }
        items += p.held.map { one(.toCheck, $0.side, $0.file, $0.like, $0.why, dated: true) }
    }

    public struct Problem: Codable, Sendable, Equatable {
        /// The item's place in `items`, from 0. Nil: the document itself.
        public var item: Int?
        public var message: String
    }
    public struct Refused: Error, CustomStringConvertible {
        public let problems: [Problem]
        public var description: String { problems.map(\.message).joined(separator: "; ") }
    }

    static let keys: Set<String> = ["version", "task", "a", "b", "same", "bytesAToB", "bytesBToA", "items", "result"]
    static let itemKeys: Set<String> = ["action", "a", "b", "sizeA", "sizeB", "modified", "modifiedThere", "why"]

    /// Reads a plan, strictly: a key or an action that is not known is refused, and every problem is said.
    public init(json: Data) throws {
        guard let top = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw Refused(problems: [Problem(message: "not a JSON object")])
        }
        var bad = Set(top.keys).subtracting(Self.keys).sorted().map { Problem(message: "unknown key \($0)") }
        if top["version"] as? Int != Self.version { bad.append(Problem(message: "version must be \(Self.version)")) }
        for side in ["a", "b"] where (top[side] as? String)?.hasPrefix("/") != true { bad.append(Problem(message: "\(side) must be an absolute path")) }
        if top["items"] as? [[String: Any]] == nil { bad.append(Problem(message: "items must be a list of objects")) }
        var targets = Set<String>()
        for (i, item) in (top["items"] as? [[String: Any]] ?? []).enumerated() {
            func say(_ m: String) { bad.append(Problem(item: i, message: m)) }
            for k in Set(item.keys).subtracting(Self.itemKeys).sorted() { say("unknown key \(k)") }
            guard let action = (item["action"] as? String).flatMap(Action.init) else { say("action must be one of \(Action.allCases.map(\.rawValue).joined(separator: ", "))"); continue }
            guard let side = action.side else { continue }
            let both = action.isCopy || action.isRename || action.isReplace
            for s in both ? ["a", "b"] : [side.rawValue] {
                guard let p = item[s] as? String, Self.isInside(p) else { say("\(action.rawValue) needs \(s), a path inside that side's folder"); continue }
                // Where it is written: the other side for a copy, the same one for a rename.
                let to = action.isRename ? side : side.other
                if both, s == side.other.rawValue, !targets.insert(to.rawValue + SyncPath.key(p)).inserted { say("another item already goes to \(p)") }
            }
            let size = side == .a ? "sizeA" : "sizeB"
            if !action.isNewFolder, !action.isOldFolder, item[size] as? UInt64 == nil { say("\(action.rawValue) needs \(size)") }
            if action.isReplace, item[side == .a ? "sizeB" : "sizeA"] as? UInt64 == nil { say("\(action.rawValue) needs the size of the file it replaces") }
        }
        guard bad.isEmpty else { throw Refused(problems: bad) }
        do { self = try JSONDecoder().decode(SyncDocument.self, from: json) }
        catch { throw Refused(problems: [Problem(message: "a value has the wrong type: \(error)")]) }
        result = nil
        let p = plan                                     // the totals of what is left in it
        bytesAToB = p.bytes(from: .a); bytesBToA = p.bytes(from: .b)
    }

    static func isInside(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// What is to be done: the copies and renames, the other lines being there to read.
    public var plan: SyncPlan {
        var p = SyncPlan()
        for i in items {
            guard let side = i.action.side else { continue }
            if i.action.isNewFolder || i.action.isOldFolder {
                guard let path = side == .a ? i.a : i.b else { continue }
                if i.action.isNewFolder { p.newFolders.append(.init(side: side, path: path)) } else { p.oldFolders.append(.init(side: side, path: path)) }
                continue
            }
            if i.action.isRemove {
                guard let path = side == .a ? i.a : i.b, let size = side == .a ? i.sizeA : i.sizeB else { continue }
                p.removes.append(.init(side: side, file: SyncFile(path: path, size: size, modified: i.modified.map { Date(timeIntervalSince1970: $0) }), why: i.why ?? ""))
                continue
            }
            guard let a = i.a, let b = i.b, let size = side == .a ? i.sizeA : i.sizeB else { continue }
            let f = SyncFile(path: side == .a ? a : b, size: size, modified: i.modified.map { Date(timeIntervalSince1970: $0) })
            let to = side == .a ? b : a
            if i.action.isReplace {
                guard let there = side == .a ? i.sizeB : i.sizeA else { continue }
                p.replaces.append(.init(from: side, file: f, target: SyncFile(path: to, size: there, modified: i.modifiedThere.map { Date(timeIntervalSince1970: $0) }), why: i.why ?? ""))
                continue
            }
            if i.action.isCopy { p.copies.append(.init(from: side, file: f, to: to)) } else { p.moves.append(.init(side: side, file: f, to: to)) }
        }
        return p
    }

    public func json() throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try e.encode(self), as: UTF8.self)
    }

    /// The JSON Schema of a plan (`replica sync schema`).
    public static var schema: [String: Any] {
        func value(_ type: String, _ d: String) -> [String: Any] { ["type": type, "description": d] }
        let item: [String: Any] = [
            "action": ["enum": Action.allCases.map(\.rawValue),
                       "description": "copy-…, rename-…, replace-…, remove-…, folder-… and empty-folder-… are carried out; the others inform. To settle one, change its action, and the path it goes to if that name is taken."] as [String: Any],
            "a": value("string", "Path relative to folder a. For copy-b-to-a and rename-on-b: the path to copy to, or the name to take."),
            "b": value("string", "Path relative to folder b. For copy-a-to-b and rename-on-a: the path to copy to, or the name to take."),
            "sizeA": value("integer", "Bytes on side a. Needed by copy-a-to-b and rename-on-a."),
            "sizeB": value("integer", "Bytes on side b. Needed by copy-b-to-a and rename-on-b."),
            "modified": value("number", "Date of the file to copy or rename, seconds since 1970. When given, a file that changed since is refused."),
            "modifiedThere": value("number", "Date of the file that replace-… puts in the archive. For two-versions: the date of the one on side b."),
            "why": value("string", "Why a person or a script has to decide."),
        ]
        return ["$schema": "https://json-schema.org/draft/2020-12/schema", "title": "AlphaReplica two-way copy plan", "type": "object",
                "additionalProperties": false, "required": ["version", "a", "b", "items"],
                "properties": [
                    "version": ["const": version] as [String: Any],
                    "task": value("string", "The saved sync this is a plan of, whose last known state is kept up to date."),
                    "a": value("string", "Absolute path of folder A."), "b": value("string", "Absolute path of folder B."),
                    "same": value("integer", "Files the same on both sides, not listed."),
                    "bytesAToB": value("integer", "Bytes to copy from A to B."), "bytesBToA": value("integer", "Bytes to copy from B to A."),
                    "items": ["type": "array", "items": ["type": "object", "additionalProperties": false, "required": ["action"], "properties": item] as [String: Any]] as [String: Any],
                    "result": value("object", "What was done (with --apply): renamed, copied, replaced, removed, purged, bytes, alreadyDone, stopped, failures. Ignored when read."),
                ] as [String: Any]]
    }
}

extension SyncRun {
    /// `plan` without what an earlier run of it already did (the file is at its new place, of its size),
    /// so that a plan stopped half way can be given again.
    public func remaining(_ plan: SyncPlan) -> (plan: SyncPlan, done: Int) {
        func size(_ s: SyncSide, _ p: String) -> UInt64? {
            var st = stat()
            guard lstat(url(s).appendingPathComponent(p).path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            return UInt64(st.st_size)
        }
        var out = plan
        out.moves.removeAll { size($0.side, $0.file.disk) == nil && size($0.side, $0.to) == $0.file.size }
        let leaving = Set(out.moves.map { $0.side.rawValue + SyncPath.key($0.file.path) })
        out.copies.removeAll { size($0.from.other, $0.to) == $0.file.size && !leaving.contains($0.from.other.rawValue + SyncPath.key($0.to)) }
        out.replaces.removeAll { r in
            guard size(r.from.other, r.target.disk) == r.file.size, let d = r.file.modified, r.target.size != r.file.size || r.target.modified != d else { return false }
            let now = (try? FileManager.default.attributesOfItem(atPath: url(r.from.other).appendingPathComponent(r.target.disk).path))?[.modificationDate] as? Date
            return now.map { abs($0.timeIntervalSince(d)) < 0.01 } ?? false
        }
        out.removes.removeAll { size($0.side, $0.file.disk) == nil }
        func work(_ p: SyncPlan) -> Int { p.moves.count + p.copies.count + p.replaces.count + p.removes.count }
        return (out, work(plan) - work(out))
    }
}
