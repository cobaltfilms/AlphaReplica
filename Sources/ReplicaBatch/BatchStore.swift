import Foundation

public enum BatchError: Error, CustomStringConvertible {
    case unknown(String)
    case refused(String)
    public var description: String {
        switch self {
        case .unknown(let id): return "no batch “\(id)” (see `replica batch list`)"
        case .refused(let s): return s
        }
    }
}

/// Where the command line hands batches to the app: one folder per batch in
/// `Application Support/AlphaReplica/batches`, no server and no port.
///
/// - The command line writes a batch once, whole (`batch.json`, `plan.json`, `status.json`).
/// - From then on only the app writes `status.json`.
/// - The command line asks with an empty file (`start.request`…), which the app removes once it has obeyed.
/// - The app holds a lock on `app.lock` while it runs: that says whether anybody answers.
public final class BatchStore {
    public enum Request: String, CaseIterable, Sendable { case start, stop, remove }

    public let root: URL
    private let fm = FileManager.default

    public init(root: URL) { self.root = root }
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica/batches", isDirectory: true)
    }

    private func file(_ id: String, _ name: String) -> URL { root.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name) }

    // MARK: Batches

    /// Keeps a new batch for the app to show. It appears whole: written beside, then renamed.
    public func add(_ batch: Batch, plan: BatchPlan) throws -> BatchStatus {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let id = f.string(from: Date()) + "-" + UUID().uuidString.prefix(6).lowercased()
        let status = BatchStatus(id: id, batch: batch, plan: plan)
        let draft = root.appendingPathComponent("." + id, isDirectory: true)
        try fm.createDirectory(at: draft, withIntermediateDirectories: true)
        do {
            try Data(BatchJSON.text(batch).utf8).write(to: draft.appendingPathComponent("batch.json"))
            try Data(BatchJSON.text(plan).utf8).write(to: draft.appendingPathComponent("plan.json"))
            try Data(BatchJSON.text(status).utf8).write(to: draft.appendingPathComponent("status.json"))
            try fm.moveItem(at: draft, to: root.appendingPathComponent(id, isDirectory: true))
        } catch { try? fm.removeItem(at: draft); throw error }
        return status
    }

    /// An id as this store makes them; anything else (a path, "..") is no batch.
    private func check(_ id: String) throws {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              fm.fileExists(atPath: file(id, "status.json").path) else { throw BatchError.unknown(id) }
    }

    public func ids() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { (try? check($0)) != nil }.sorted()
    }
    public func batch(_ id: String) throws -> Batch { try check(id); return try BatchJSON.read(Batch.self, file(id, "batch.json")) }
    public func plan(_ id: String) throws -> BatchPlan { try check(id); return try BatchJSON.read(BatchPlan.self, file(id, "plan.json")) }
    /// As written; `status` is what to show.
    public func saved(_ id: String) throws -> BatchStatus { try check(id); return try BatchJSON.read(BatchStatus.self, file(id, "status.json")) }

    /// Where the batch is; one said to be running while the app does not run was interrupted.
    public func status(_ id: String) throws -> BatchStatus {
        // Asked first: a batch the app finishes in between then reads as done, not interrupted.
        let alive = appIsRunning
        var s = try saved(id)
        if !alive { s.interrupt() }
        return s
    }
    /// Newest first.
    public func list() -> [BatchStatus] { ids().reversed().compactMap { try? status($0) } }

    /// The app's, except before it ever saw the batch.
    public func save(_ s: BatchStatus) throws {
        try Data(BatchJSON.text(s).utf8).write(to: file(s.id, "status.json"), options: .atomic)
    }

    // MARK: Requests

    public func ask(_ r: Request, _ id: String) throws {
        try check(id)
        try Data().write(to: file(id, r.rawValue + ".request"))
    }
    public func isAsked(_ r: Request, _ id: String) -> Bool { fm.fileExists(atPath: file(id, r.rawValue + ".request").path) }
    /// The app has obeyed, or nobody was there to.
    public func clear(_ r: Request, _ id: String) { try? fm.removeItem(at: file(id, r.rawValue + ".request")) }

    // MARK: Who is there

    /// Held by the app while it runs; released by macOS when its process ends, however it ends.
    public final class Presence {
        private let fd: Int32
        fileprivate init(fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }
    private func lock(_ mode: Int32, create: Bool) -> Presence? {
        let fd = open(root.appendingPathComponent("app.lock").path, (create ? O_CREAT : 0) | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, mode | LOCK_NB) == 0 else { close(fd); return nil }
        return Presence(fd: fd)
    }
    /// For the app: nil when another AlphaReplica has it, or for the instant somebody looks (tried again).
    public func announce() -> Presence? {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        return lock(LOCK_EX, create: true)
    }
    public var appIsRunning: Bool {
        fm.fileExists(atPath: root.appendingPathComponent("app.lock").path) && lock(LOCK_SH, create: false) == nil
    }
}
