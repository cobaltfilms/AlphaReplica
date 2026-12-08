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
/// a drive for a whole session and for each look at it; claims nest (counted). An exclusive claim
/// (an eject) is taken only when this driver holds no claim on the drive, atomically, and returns a
/// token: the exclusive window is the token's, from `claim(exclusive:)` to `release(_:)` of that
/// token — whatever claims nested inside it still hold the drive then (a mount whose unmount failed
/// keeps its own claim, never the window). While the window is open only the thread that opened it
/// may nest claims: a session of the same driver cannot slip in.
public struct ExclusiveClaim: Equatable, Sendable {
    public let drive: String
    let token: UUID
    public init(drive: String) { self.drive = drive; token = UUID() }
}

final class DriveLocks {
    let folder: URL
    private let lock = NSLock()
    private var fds: [String: Int32] = [:]
    private var counts: [String: Int] = [:]
    /// The open exclusive window on a drive: its token, and the thread that may nest claims in it.
    private var exclusive: [String: (token: UUID, thread: pthread_t)] = [:]

    init(folder: URL) { self.folder = folder }

    func url(_ drive: String) -> URL {
        folder.appendingPathComponent(".drive-\(drive.filter { $0.isLetter || $0.isNumber }).lock")
    }

    /// How long a claim keeps trying while the lock is taken: another driver asking who holds the
    /// drive (`holder`) takes it shared for an instant, which must not make a claim fail.
    static let claimPatience: TimeInterval = 0.25

    /// Why an exclusive claim, or a claim beside one, is refused: this driver already uses the drive.
    struct HeldHere: Error, CustomStringConvertible {
        var drive: String
        var description: String { "Drive \(drive) is in use by this AlphaReplica." }
    }

    /// Takes the drive (or counts one more claim when this driver already has it). Refused
    /// (`HeldHere`) from any thread but the window's while an exclusive window is open on it.
    func claim(_ drive: String) throws { _ = try claim(drive, exclusive: false) }

    /// Takes the drive only when this driver holds no claim on it (else `HeldHere`), checked and
    /// taken in one step, and opens the exclusive window: closed by `release(_:)` of the token.
    func claimExclusively(_ drive: String) throws -> ExclusiveClaim {
        try claim(drive, exclusive: true)!
    }

    private func claim(_ drive: String, exclusive wanted: Bool) throws -> ExclusiveClaim? {
        lock.lock(); defer { lock.unlock() }
        if let n = counts[drive], n > 0 {
            if wanted { throw HeldHere(drive: drive) }
            if let w = exclusive[drive], pthread_equal(w.thread, pthread_self()) == 0 { throw HeldHere(drive: drive) }
            counts[drive] = n + 1
            return nil
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(url(drive).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw TapeError("Cannot open the lock of drive \(drive): \(String(cString: strerror(errno)))") }
        let deadline = Date().addingTimeInterval(Self.claimPatience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else {
                let who = Self.read(fd)
                close(fd)
                throw TapeError("Drive \(drive) is in use by \(who?.owner ?? "another AlphaReplica process").")
            }
            usleep(5_000)
        }
        let me = "\(getpid())\t\(ProcessInfo.processInfo.processName)\n"
        ftruncate(fd, 0)
        _ = me.withCString { pwrite(fd, $0, strlen($0), 0) }
        fds[drive] = fd
        counts[drive] = 1
        guard wanted else { return nil }
        let c = ExclusiveClaim(drive: drive)
        exclusive[drive] = (c.token, pthread_self())
        return c
    }

    func release(_ drive: String) {
        lock.lock(); defer { lock.unlock() }
        releaseLocked(drive)
    }

    /// Closes the exclusive window of `claim` and gives back the claim it took, whatever nested
    /// claims still hold the drive (they now nest from any thread). A token that is not the open
    /// window's does nothing.
    func release(_ claim: ExclusiveClaim) {
        lock.lock(); defer { lock.unlock() }
        guard let w = exclusive[claim.drive], w.token == claim.token else { return }
        exclusive[claim.drive] = nil
        releaseLocked(claim.drive)
    }

    /// Whether an exclusive window is open on the drive.
    func isExclusive(_ drive: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return exclusive[drive] != nil
    }

    private func releaseLocked(_ drive: String) {
        guard let n = counts[drive], n > 0 else { return }
        if n > 1 { counts[drive] = n - 1; return }
        counts[drive] = 0
        exclusive[drive] = nil
        // Emptied first: the file never names a holder that has gone.
        if let fd = fds.removeValue(forKey: drive) { ftruncate(fd, 0); flock(fd, LOCK_UN); close(fd) }
    }

    func isClaimed(_ drive: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (counts[drive] ?? 0) > 0
    }

    /// Opens the exclusive window over the one claim this driver holds on the drive (a mount's own
    /// claim: no session, look or job nested in it), checked and taken in one step: while it is
    /// open no other thread of this process claims the drive, and the drive's lock file stays
    /// taken. `HeldHere` when the drive holds no claim, or more than one, or a window is open.
    func claimExclusivelyOverOnlyClaim(_ drive: String) throws -> ExclusiveClaim {
        lock.lock(); defer { lock.unlock() }
        guard counts[drive] == 1, exclusive[drive] == nil, fds[drive] != nil else { throw HeldHere(drive: drive) }
        counts[drive] = 2
        let c = ExclusiveClaim(drive: drive)
        exclusive[drive] = (c.token, pthread_self())
        return c
    }

    /// A drive whose lock somebody holds — this driver (a session, a look, a probe, a firmware
    /// update) or another AlphaReplica process — from the lock files in the folder, by drive.
    func anyHeld() -> (drive: String, holder: DriveHolder)? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        for n in names where n.hasPrefix(".drive-") && n.hasSuffix(".lock") {
            let drive = String(n.dropFirst(7).dropLast(5))
            if isClaimed(drive) { return (drive, DriveHolder(owner: "this AlphaReplica", pid: getpid(), isAlphaReplica: true)) }
            if let h = holder(drive) { return (drive, h) }
        }
        return nil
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
        /// A cartridge ejected, still in the drive's mouth: the name of the tape AlphaReplica ejected
        /// there (nil: not known — ejected by hand, or a blank one). Never loaded by a look; a job
        /// asking for exactly that tape may load it again (`TapeLook.prepareForJob`).
        case ejected(String?)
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
    /// A drive whose last look failed (LTFS could not read it): not before this, unless asked (each try is a mount).
    public var failedEvery: TimeInterval = 60

    public private(set) var drives: [Drive]
    public private(set) var waiting: [Job] = []
    /// The drive proposed to each waiting job that may take a blank tape: a blank tape found there
    /// is that job's, and no other blank job is proposed the same drive (§ 5, § 10).
    public private(set) var proposals: [String: String] = [:]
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
    /// A look the app made itself failed (not an empty drive): tried again every `failedEvery`.
    public func lookFailed(_ id: String, _ why: String, at date: Date = Date()) {
        update(id) { $0.holds = .unknown; $0.seen = date; $0.problem = why; $0.lookSoon = false }
    }
    /// Look again at the next chance: Check pressed, the planner's `recheck`, an eject by AlphaReplica.
    public func lookSoon(_ id: String) { update(id) { $0.lookSoon = true } }

    /// Takes the drive for `job`. A drive another job uses is refused, unless that use is one of
    /// `handingOver` (the app's read-only "mount" to browse a tape: the job unmounts it first, under
    /// its own claim of the drive, `TapeDriver.takeOverBrowseMount`).
    public func take(_ id: String, for job: String, handingOver: Set<String> = []) throws {
        lock.lock(); defer { lock.unlock() }
        guard let i = drives.firstIndex(where: { $0.id == id }) else { throw TapeError("There is no drive \(id).") }
        if let other = drives[i].usedBy, other != job, !handingOver.contains(other) { throw TapeError("Drive \(id) runs another job (\(other)).") }
        if let h = drives[i].heldBy { throw TapeError("Drive \(id) is in use by \(h.description).") }
        drives[i].usedBy = job
    }

    /// The job is over: the drive is available again. What it holds is what the job says (`holds`),
    /// else unknown and looked at again soon: the job may have formatted, erased or ejected the tape.
    public func giveBack(_ id: String, holds: Holds? = nil, at date: Date = Date()) {
        update(id) { d in
            d.usedBy = nil
            if let holds { d.holds = holds; d.seen = date; d.problem = nil } else { d.holds = .unknown; d.seen = nil; d.lookSoon = true }
        }
    }

    // MARK: deciding

    /// Where `tape` should go, in the order of `docs/bridge.md` § 10. Drives whose content is not
    /// known are looked at before an empty one is proposed: the tape may be in one of them. Without
    /// a job, any blank tape will do when `blankAllowed`; `decide(for:)` ties it to the job's drive.
    public func decide(tape: String, blankAllowed: Bool = false) -> Decision {
        lock.lock(); defer { lock.unlock() }
        return decideLocked(tape: tape, blankAllowed: blankAllowed, job: nil)
    }

    /// As `decide(tape:)`, for a waiting job: a job that may take a blank tape is proposed a drive no
    /// other such job was proposed, and only a blank tape in that drive is its.
    public func decide(for job: Job) -> Decision {
        lock.lock(); defer { lock.unlock() }
        return decideLocked(tape: job.tape, blankAllowed: job.blankAllowed, job: job.blankAllowed ? job.id : nil)
    }

    private func decideLocked(tape: String, blankAllowed: Bool, job: String?) -> Decision {
        let free = drives.filter(\.isAvailable)
        if let d = free.first(where: { $0.holds == .tape(tape) }) { return .use(drive: d.id) }
        // The tape AlphaReplica ejected there, still in the mouth: the job may load it again
        // (`TapeLook.prepareForJob`), and checks its name as always.
        if let d = free.first(where: { $0.holds == .ejected(tape) }) { return .use(drive: d.id) }
        // Drives proposed to other blank jobs are theirs to fill.
        let others = Set(proposals.filter { $0.key != job }.values)
        let mine = job.flatMap { proposals[$0] }
        func propose(_ id: String) { if let job { proposals[job] = id } }
        if blankAllowed {
            if job != nil {
                if let p = mine, free.contains(where: { $0.id == p && $0.holds == .blank }) { return .use(drive: p) }
                if mine == nil, let d = free.first(where: { $0.holds == .blank && !others.contains($0.id) }) {
                    propose(d.id); return .use(drive: d.id)
                }
            } else if let d = free.first(where: { $0.holds == .blank }) { return .use(drive: d.id) }
        }
        // A drive whose last look failed is not waited for: it is tried again on its own schedule
        // (`failedEvery`), and meanwhile an empty drive is proposed — it is the drive to insert into.
        let unknown = free.filter { $0.holds == .unknown && $0.problem == nil }.map(\.id)
        if !unknown.isEmpty { return .look(drives: unknown) }
        let open = free.filter { $0.holds != .unknown && (job == nil || !others.contains($0.id)) }
        // A drive already proposed to this job stays its proposal while it is empty.
        if let p = mine, let d = open.first(where: { $0.id == p && $0.holds == .empty }) { return .insert(drive: d.id) }
        if let d = open.first(where: { $0.holds == .empty }) { propose(d.id); return .insert(drive: d.id) }
        // A drive whose cartridge is ejected (in its mouth): take it out, insert the tape.
        if let d = open.first(where: { if case .ejected = $0.holds { return true }; return false }) { propose(d.id); return .insert(drive: d.id) }
        if let d = open.first(where: { if case .tape = $0.holds { return true }; return false }) ?? open.first {
            propose(d.id)
            if case .tape(let other) = d.holds { return .replace(drive: d.id, holds: other, canEject: true) }
            return .replace(drive: d.id, holds: nil, canEject: false)   // a blank tape: LTFS cannot eject it (phase B)
        }
        // Only drives LTFS could not read are left: look at them again.
        let failing = free.filter { $0.holds == .unknown }.map(\.id)
        if !failing.isEmpty { return .look(drives: failing) }
        var who: [String: String] = [:]
        for d in drives { who[d.id] = d.usedBy.map { "job \($0)" } ?? d.heldBy?.description ?? (others.contains(d.id) ? "awaited for another new tape" : "?") }
        return .waitForDrive(holders: who)
    }

    /// The drives worth a look now while jobs wait: available ones whose content is unknown, empty
    /// ones every `emptyEvery`, the others when asked or every `otherTapeEvery`, one whose last look
    /// failed every `failedEvery`.
    public func drivesToLook(now: Date = Date()) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return drives.filter { d in
            guard d.isAvailable else { return false }
            if d.lookSoon || d.seen == nil { return true }
            let age = now.timeIntervalSince(d.seen!)
            switch d.holds {
            case .unknown: return d.problem == nil || age >= failedEvery
            // An ejected cartridge: asked without loading (a look then only asks the drive; one that
            // cannot ask without a mount does nothing), as often as an empty drive.
            case .empty, .ejected: return age >= emptyEvery
            case .blank, .tape: return age >= otherTapeEvery
            }
        }.map(\.id)
    }

    /// First asks who holds each drive no job of this AlphaReplica uses (the process list and the
    /// locks; no drive is opened): a drive another program let go is looked at again at once. Then
    /// reads what `ids` (default: `drivesToLook`) hold, never a drive held or in use.
    public func look(with driver: TapeDriver, drives ids: [String]? = nil, now: Date = Date()) {
        lock.lock(); let all = drives; lock.unlock()
        for d in all where d.usedBy == nil {
            let h = driver.holder(of: d.id)
            update(d.id) { x in
                if x.heldBy != nil && h == nil { x.holds = .unknown; x.seen = nil; x.problem = nil }
                x.heldBy = h
            }
        }
        for id in ids ?? drivesToLook(now: now) {
            guard let d = drive(id), d.usedBy == nil, d.heldBy == nil else { continue }
            // Never loads a cartridge in the drive's mouth (`TapeLook`).
            let ejectedHere: Bool = { if case .ejected = d.holds { return true }; return false }()
            do {
                let info = try TapeLook.info(driver: driver, drive: id, mayLoad: false, knownEjected: ejectedHere)
                saw(id, holds: info.map { .tape($0.name) } ?? .blank, at: now)
            } catch let e as TapeError where e.isNoTape {
                saw(id, holds: .empty, at: now)
            } catch let e as TapeError where e.isInMouth {
                saw(id, holds: .ejected(driver.ejectedTape(in: id)?.tape), at: now)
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

    public func cancel(job id: String) { lock.lock(); waiting.removeAll { $0.id == id }; proposals[id] = nil; lock.unlock() }

    /// The waiting jobs whose tape is in an available drive, each with its drive, taken for it.
    /// The tape decides: a job runs when its tape turns up, whatever was asked first; jobs for one
    /// tape run in the order they were created.
    public func start(now: Date = Date()) -> [(job: Job, drive: String)] {
        var out: [(Job, String)] = []
        lock.lock(); let jobs = waiting; lock.unlock()
        for job in jobs {
            guard case .use(let d) = decide(for: job) else { continue }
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
        let j = Job(id: job, tape: tape, blankAllowed: blankAllowed)
        defer { lock.lock(); proposals[job] = nil; lock.unlock() }
        while true {
            look(with: driver)
            let d = decide(for: j)
            if d != last { onDecision(d); last = d }
            if case .use(let id) = d { try take(id, for: job); return id }
            guard Date() < deadline else { throw TapeError("\(tape) did not arrive in a drive within \(Int(timeout)) s.") }
            Thread.sleep(forTimeInterval: pause)
        }
    }
}
