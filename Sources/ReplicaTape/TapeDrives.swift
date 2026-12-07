import Foundation

/// Who holds a drive AlphaReplica may not use now: another program's LTFS mount (Canister…), or
/// another AlphaReplica process (the app beside `replica`, or another driver in this one).
public struct DriveHolder: Equatable, Sendable, Codable {
    public var owner: String
    public var pid: Int32?
    /// The volume mounted there, when the holder says.
    public var tape: String?
    public var mountPoint: String?
    /// Another AlphaReplica process (it may finish and give the drive back), not another program.
    public var isAlphaReplica: Bool
    public init(owner: String, pid: Int32? = nil, tape: String? = nil, mountPoint: String? = nil, isAlphaReplica: Bool = false) {
        self.owner = owner; self.pid = pid; self.tape = tape; self.mountPoint = mountPoint; self.isAlphaReplica = isAlphaReplica
    }
    public var description: String { owner + (tape.map { " (\($0) mounted)" } ?? "") }
}

/// One lock file per drive (`flock`), so two AlphaReplica processes — or two drivers in one — never
/// use a drive at once. The lock goes with the process: a crash frees the drive. A driver claims
/// a drive for a whole session and for each look at it; claims nest (counted).
final class DriveLocks {
    let folder: URL
    private let lock = NSLock()
    private var fds: [String: Int32] = [:]
    private var counts: [String: Int] = [:]

    init(folder: URL) { self.folder = folder }

    func url(_ drive: String) -> URL {
        folder.appendingPathComponent(".drive-\(drive.filter { $0.isLetter || $0.isNumber }).lock")
    }

    /// Takes the drive (or counts one more claim when this driver already has it).
    func claim(_ drive: String) throws {
        lock.lock(); defer { lock.unlock() }
        if let n = counts[drive], n > 0 { counts[drive] = n + 1; return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(url(drive).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw TapeError("Cannot open the lock of drive \(drive): \(String(cString: strerror(errno)))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let who = Self.read(fd)
            close(fd)
            throw TapeError("Drive \(drive) is in use by \(who?.owner ?? "another AlphaReplica process").")
        }
        let me = "\(getpid())\t\(ProcessInfo.processInfo.processName)\n"
        ftruncate(fd, 0)
        _ = me.withCString { pwrite(fd, $0, strlen($0), 0) }
        fds[drive] = fd
        counts[drive] = 1
    }

    func release(_ drive: String) {
        lock.lock(); defer { lock.unlock() }
        guard let n = counts[drive], n > 0 else { return }
        if n > 1 { counts[drive] = n - 1; return }
        counts[drive] = 0
        if let fd = fds.removeValue(forKey: drive) { flock(fd, LOCK_UN); close(fd) }
    }

    func isClaimed(_ drive: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (counts[drive] ?? 0) > 0
    }

    /// Another process (or driver) holding the drive; nil when it is free or this driver has it.
    func holder(_ drive: String) -> DriveHolder? {
        if isClaimed(drive) { return nil }
        let fd = open(url(drive).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return nil }
        return Self.read(fd) ?? DriveHolder(owner: "another AlphaReplica process", isAlphaReplica: true)
    }

    /// "pid\tname" written by the holder.
    static func read(_ fd: Int32) -> DriveHolder? {
        var buf = [UInt8](repeating: 0, count: 256)
        let n = pread(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        let parts = String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
        guard let pid = parts.first.flatMap({ Int32($0) }) else { return nil }
        let name = parts.dropFirst().first.map(String.init) ?? "AlphaReplica"
        let who = pid == getpid() ? "this \(name) (pid \(pid))" : "\(name) (pid \(pid))"
        return DriveHolder(owner: "AlphaReplica: " + who, pid: pid, isAlphaReplica: true)
    }
}

/// Which drive a tape goes in, and when to look at the drives again (`docs/bridge.md` § 10).
///
/// It keeps what each drive was last seen holding and since when, who uses it (a job of this
/// AlphaReplica) and whether another program holds it. Only `look` touches the drives, and never
/// one in use or held by another program. What it remembers is a guide to propose a drive: a
/// session identifies the tape again before any use.
public final class TapeDriveScheduler {
    public enum Holds: Equatable, Sendable {
        case unknown, empty, blank
        case tape(String)
    }

    public struct Drive: Equatable, Sendable {
        public var id: String
        public var holds: Holds = .unknown
        /// When `holds` was read.
        public var seen: Date?
        /// The job of this AlphaReplica using the drive.
        public var usedBy: String?
        /// Another program (or another AlphaReplica process) holding the drive.
        public var heldBy: DriveHolder?
        /// Look at it at the next chance (the operator pressed Check, the planner said the tape is in,
        /// AlphaReplica ejected its tape).
        public var lookSoon = false
        /// The last look failed (not an empty drive): why.
        public var problem: String?
        public var isAvailable: Bool { usedBy == nil && heldBy == nil }
    }

    public enum Decision: Equatable, Sendable {
        /// The tape is in this available drive.
        case use(drive: String)
        /// This available drive is empty: ask for the tape there.
        case insert(drive: String)
        /// Every available drive holds something else: this one holds `holds` (nil: a blank tape).
        case replace(drive: String, holds: String?, canEject: Bool)
        /// Available drives whose content is not known yet: look at them first.
        case look(drives: [String])
        /// No drive is available: who holds each one.
        case waitForDrive(holders: [String: String])
    }

    public struct Job: Equatable, Sendable {
        public var id: String
        public var tape: String
        public var created: Date
        /// A blank tape will do (a write that formats a new tape): it is then tied to the drive proposed.
        public var blankAllowed: Bool
        public init(id: String, tape: String, created: Date = Date(), blankAllowed: Bool = false) {
            self.id = id; self.tape = tape; self.created = created; self.blankAllowed = blankAllowed
        }
    }

    /// An empty available drive is looked at this often while a job waits (finding a drive empty mounts nothing).
    public var emptyEvery: TimeInterval = 15
    /// A drive believed to hold another tape: this often at most, unless asked sooner (reading a name is a mount).
    public var otherTapeEvery: TimeInterval = 300

    public private(set) var drives: [Drive]
    public private(set) var waiting: [Job] = []
    private let lock = NSLock()

    public init(drives ids: [String]) { drives = ids.map { Drive(id: $0) } }

    public func drive(_ id: String) -> Drive? { lock.lock(); defer { lock.unlock() }; return drives.first { $0.id == id } }

    private func update(_ id: String, _ f: (inout Drive) -> Void) {
        lock.lock(); defer { lock.unlock() }
        if let i = drives.firstIndex(where: { $0.id == id }) { f(&drives[i]) }
    }

    /// The drives the library lists now (kept: what is known of the ones still there).
    public func setDrives(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        drives = ids.map { id in drives.first { $0.id == id } ?? Drive(id: id) }
    }

    public func saw(_ id: String, holds: Holds, at date: Date = Date()) {
        update(id) { $0.holds = holds; $0.seen = date; $0.lookSoon = false; $0.problem = nil }
    }
    public func heldByOther(_ id: String, _ holder: DriveHolder?) { update(id) { $0.heldBy = holder } }
    /// Look again at the next chance: Check pressed, the planner's `recheck`, an eject by AlphaReplica.
    public func lookSoon(_ id: String) { update(id) { $0.lookSoon = true } }

    public func take(_ id: String, for job: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let i = drives.firstIndex(where: { $0.id == id }) else { throw TapeError("There is no drive \(id).") }
        if let other = drives[i].usedBy, other != job { throw TapeError("Drive \(id) runs another job (\(other)).") }
        if let h = drives[i].heldBy { throw TapeError("Drive \(id) is in use by \(h.description).") }
        drives[i].usedBy = job
    }

    /// The job is over: the drive is available again; what it holds stays as seen.
    public func giveBack(_ id: String) { update(id) { $0.usedBy = nil } }

    // MARK: deciding

    /// Where `tape` should go, in the order of `docs/bridge.md` § 10.
    public func decide(tape: String, blankAllowed: Bool = false) -> Decision {
        lock.lock(); defer { lock.unlock() }
        let free = drives.filter(\.isAvailable)
        if let d = free.first(where: { $0.holds == .tape(tape) }) { return .use(drive: d.id) }
        if blankAllowed, let d = free.first(where: { $0.holds == .blank }) { return .use(drive: d.id) }
        if let d = free.first(where: { $0.holds == .empty }) { return .insert(drive: d.id) }
        let unknown = free.filter { $0.holds == .unknown }.map(\.id)
        if !unknown.isEmpty { return .look(drives: unknown) }
        if let d = free.first {
            if case .tape(let other) = d.holds { return .replace(drive: d.id, holds: other, canEject: true) }
            return .replace(drive: d.id, holds: nil, canEject: false)   // a blank tape: LTFS cannot eject it (phase B)
        }
        var who: [String: String] = [:]
        for d in drives { who[d.id] = d.usedBy.map { "job \($0)" } ?? d.heldBy?.description ?? "?" }
        return .waitForDrive(holders: who)
    }

    /// The drives worth a look now while jobs wait: available ones whose content is unknown, empty
    /// ones every `emptyEvery`, the others when asked or every `otherTapeEvery`.
    public func drivesToLook(now: Date = Date()) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return drives.filter { d in
            guard d.isAvailable else { return false }
            if d.lookSoon || d.seen == nil { return true }
            let age = now.timeIntervalSince(d.seen!)
            switch d.holds {
            case .unknown: return true
            case .empty: return age >= emptyEvery
            case .blank, .tape: return age >= otherTapeEvery
            }
        }.map(\.id)
    }

    /// Reads what `ids` (default: `drivesToLook`) hold. A drive another program or process holds is
    /// marked so and never opened; one this AlphaReplica uses is skipped.
    public func look(with driver: TapeDriver, drives ids: [String]? = nil, now: Date = Date()) {
        for id in ids ?? drivesToLook(now: now) {
            guard let d = drive(id), d.usedBy == nil else { continue }
            if let h = driver.holder(of: id) { heldByOther(id, h); continue }
            heldByOther(id, nil)
            do {
                let info = try driver.tapeInfo(in: id)
                saw(id, holds: info.map { .tape($0.name) } ?? .blank, at: now)
            } catch let e as TapeError where e.isNoTape {
                saw(id, holds: .empty, at: now)
            } catch {
                if let h = driver.holder(of: id) { heldByOther(id, h); continue }
                update(id) { $0.holds = .unknown; $0.seen = now; $0.problem = "\(error)"; $0.lookSoon = false }
            }
        }
    }

    // MARK: jobs waiting for a tape

    public func enqueue(_ job: Job) {
        lock.lock(); defer { lock.unlock() }
        if !waiting.contains(where: { $0.id == job.id }) { waiting.append(job) }
        waiting.sort { $0.created < $1.created }
    }

    public func cancel(job id: String) { lock.lock(); waiting.removeAll { $0.id == id }; lock.unlock() }

    /// The waiting jobs whose tape is in an available drive, each with its drive, taken for it.
    /// The tape decides: a job runs when its tape turns up, whatever was asked first; jobs for one
    /// tape run in the order they were created.
    public func start(now: Date = Date()) -> [(job: Job, drive: String)] {
        var out: [(Job, String)] = []
        lock.lock(); let jobs = waiting; lock.unlock()
        for job in jobs {
            guard case .use(let d) = decide(tape: job.tape, blankAllowed: job.blankAllowed) else { continue }
            if (try? take(d, for: job.id)) != nil {
                out.append((job, d))
                cancel(job: job.id)
            }
        }
        return out
    }

    /// Waits until `tape` is in an available drive and takes it for `job` (tests and the CLI; the app
    /// polls). Empty drives are looked at every `emptyEvery`, the others as `drivesToLook` says.
    public func waitForTape(_ tape: String, job: String, driver: TapeDriver, blankAllowed: Bool = false,
                            timeout: TimeInterval, pause: TimeInterval = 1,
                            onDecision: (Decision) -> Void = { _ in }) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var last: Decision?
        while true {
            look(with: driver)
            let d = decide(tape: tape, blankAllowed: blankAllowed)
            if d != last { onDecision(d); last = d }
            if case .use(let id) = d { try take(id, for: job); return id }
            guard Date() < deadline else { throw TapeError("\(tape) did not arrive in a drive within \(Int(timeout)) s.") }
            Thread.sleep(forTimeInterval: pause)
        }
    }
}
