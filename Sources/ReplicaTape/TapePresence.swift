import Foundation
import CTapeProbe

/// What a drive holds, asked without loading anything (SPEC § 3.8, "Looks never load a cartridge").
///
/// An LTO drive that ejects a cartridge leaves it in its mouth, unloaded; LTFS loads such a cartridge
/// back at every mount (`tape_load_tape`: TEST UNIT READY's "initializing command required" counts as
/// loadable, then a SCSI LOAD). So a look that mounts — reading a tape's name — pulls back in a tape
/// the operator, or AlphaReplica, has just ejected. Every automatic look asks this first.
public enum TapePresence: Equatable, Sendable {
    /// No cartridge (TEST UNIT READY: NOT READY, medium not present — ASC 3A, ASCQ 00 to 02).
    case empty
    /// A cartridge unloaded and still in the drive's mouth: ejected, by AlphaReplica or by the
    /// drive's button. Only a LOAD brings it back.
    case inMouth
    /// A cartridge loaded and ready.
    case loaded
    /// The drive did not say (not found, could not be opened, becoming ready, a unit attention, a
    /// status other than GOOD or CHECK CONDITION…): asked again later, nothing mounted.
    case notReady(String)

    /// From one TEST UNIT READY that completed: its status and autosense data (`responseCode`: the
    /// sense format, 0x70–0x73; anything else means no sense data came back). SPC-4 / SSC-4:
    /// - GOOD: loaded.
    /// - 2/3A/00 medium not present, 3A/01 tray closed, 3A/02 tray open: empty.
    /// - 2/3A/03 « medium not present – loadable » and 2/3A/04 « medium not present – medium
    ///   auxiliary memory accessible »: a cartridge is there, unloaded (its cartridge memory can be
    ///   read without loading it): some drives answer this for a cartridge in their mouth, so it is
    ///   taken as in the mouth (never loaded by a look, the remembered name kept).
    /// - 2/04/02 « initializing command required »: in the mouth (what LTFS's tape_load_tape reads).
    /// - 2/04/01 becoming ready, any other 3A/xx or 04/xx, a unit attention (6/xx) left after the
    ///   retry, any other key: not ready, the sense named.
    /// - CHECK CONDITION without sense data (on macOS also what a protocol timeout looks like), or
    ///   any other status (BUSY, RESERVATION CONFLICT, a timeout…): not ready, the status named.
    public static func from(status: Int, responseCode: UInt8, senseKey: UInt8, asc: UInt8, ascq: UInt8) -> TapePresence {
        if status == 0x00 { return .loaded }
        guard status == 0x02 else { return .notReady("the drive answered \(TapeProbeAnswer.statusWords(status))") }
        guard (0x70...0x73).contains(responseCode) else {
            return .notReady("the drive answered CHECK CONDITION without sense data (or the command timed out)")
        }
        let sense = String(format: "sense %X/%02X/%02X", senseKey, asc, ascq)
        switch (senseKey, asc, ascq) {
        case (0x2, 0x3A, 0x00), (0x2, 0x3A, 0x01), (0x2, 0x3A, 0x02): return .empty
        case (0x2, 0x3A, 0x03), (0x2, 0x3A, 0x04): return .inMouth
        case (0x2, 0x04, 0x02): return .inMouth
        case (0x2, 0x04, 0x01): return .notReady("the drive is loading the cartridge (\(sense))")
        case (0x6, _, _): return .notReady("the drive reports a change (\(sense))")
        default: return .notReady("the drive is not ready (\(sense))")
        }
    }

    /// A fixed-format answer (tests, and readers of the earlier form).
    public static func from(good: Bool, senseKey: UInt8, asc: UInt8, ascq: UInt8) -> TapePresence {
        from(status: good ? 0x00 : 0x02, responseCode: 0x70, senseKey: senseKey, asc: asc, ascq: ascq)
    }

    /// TEST UNIT READY to the drive LTFS calls `devname=<drive>` (the N-th tape drive IOKit lists),
    /// with what came back. Every outcome but a completed command is « not ready »: a drive that is
    /// not found, cannot be opened (another program has it open: what an ltfs mount, Canister or
    /// ITDT holding the drive looks like) or does not answer is never taken as « cannot tell, so
    /// mount it ». Not yet tried on the archive Mac's drives (SPEC § 3.8 step 0).
    public static func probeIOKit(drive: String) -> TapeProbeAnswer {
        let start = Date()
        guard let n = Int32(drive), n >= 0, String(n) == drive else {
            return TapeProbeAnswer(drive: drive, outcome: .noDevice, presence: .notReady("“\(drive)” is not a drive number the probe knows"))
        }
        var r = replica_probe_result()
        let rc = replica_tape_probe(n, Int32(TapeProbeAnswer.timeoutMilliseconds), &r)
        let ms = Int((Date().timeIntervalSince(start) * 1000).rounded())
        return TapeProbeAnswer(drive: drive, rc: rc, result: r, milliseconds: ms)
    }

    /// How many tape drives IOKit lists (none is opened).
    public static func driveCountIOKit() -> Int { Int(replica_tape_count()) }

    /// Drive N's serial number from macOS's registry (its INQUIRY unit serial number), without
    /// opening it; nil when not found.
    public static func serialIOKit(drive: String) -> String? {
        guard let n = Int32(drive), n >= 0, String(n) == drive else { return nil }
        var buf = [CChar](repeating: 0, count: 128)
        guard replica_tape_serial(n, &buf, Int32(buf.count)) > 0 else { return nil }
        let s = String(cString: buf).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }
}

/// One probe of a drive: whether TEST UNIT READY was sent, what came back, how long it took, and
/// the presence it maps to — for the drive's probe log and `replica tape probe`.
public struct TapeProbeAnswer: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// TEST UNIT READY completed (whatever its status).
        case answered
        /// No tape drive at that number (IOKit's list, LTFS's order).
        case noDevice
        /// The drive could not be opened: another process has it open (an ltfs, Canister, ITDT), or
        /// it offers no SCSI task interface. Nothing was sent.
        case cannotOpen
        /// Opened, but the command could not be created or run.
        case failed
        /// AlphaReplica sent nothing: the drive is in use (a session or look of this AlphaReplica, an
        /// ltfs mounted or starting, a tape tool running) — why.
        case notSent(String)
    }
    /// The per-try timeout: TEST UNIT READY answers in milliseconds; while the probe has the drive
    /// open, another program cannot open it, so a drive that does not answer is let go soon.
    public static let timeoutMilliseconds = 2000

    public var drive: String
    public var outcome: Outcome
    /// The probe's return code (`REPLICA_PROBE_*`); nil when nothing was sent.
    public var rc: Int32?
    /// The last try's status (`replica_probe_result.status`); nil when no command completed.
    public var status: Int?
    public var responseCode: UInt8 = 0
    public var senseKey: UInt8 = 0
    public var asc: UInt8 = 0
    public var ascq: UInt8 = 0
    public var tries = 0
    public var ioReturn: Int32 = 0
    public var milliseconds = 0
    public var presence: TapePresence
    /// This AlphaReplica's own mount is on the drive (loaded, nothing sent).
    public var mountedHere = false
    /// This AlphaReplica's own claim (a session, a look, a job that took over a browse mount) holds
    /// the drive: nothing sent.
    public var heldHere = false

    public init(drive: String, outcome: Outcome, presence: TapePresence) {
        self.drive = drive; self.outcome = outcome; self.presence = presence
    }
    /// A probe answer that only says `presence` (simulated drives, tests).
    public init(_ presence: TapePresence, drive: String = "") {
        self.init(drive: drive, outcome: .answered, presence: presence)
        rc = 0
    }

    init(drive: String, rc: Int32, result r: replica_probe_result, milliseconds: Int) {
        self.drive = drive
        self.rc = rc
        self.milliseconds = milliseconds
        ioReturn = r.ioReturn
        tries = Int(r.tries)
        switch rc {
        case Int32(REPLICA_PROBE_OK):
            outcome = .answered
            status = Int(r.status)
            responseCode = r.responseCode; senseKey = r.senseKey; asc = r.asc; ascq = r.ascq
            presence = TapePresence.from(status: Int(r.status), responseCode: r.responseCode, senseKey: r.senseKey, asc: r.asc, ascq: r.ascq)
        case Int32(REPLICA_PROBE_NO_DEVICE):
            outcome = .noDevice
            presence = .notReady("the probe finds no tape drive \(drive) (IOKit)")
        case Int32(REPLICA_PROBE_NO_INTERFACE):
            outcome = .cannotOpen
            presence = .notReady("the drive could not be opened (\(Self.ioWords(r.ioReturn))): another program may have it open")
        default:
            outcome = .failed
            presence = .notReady("the drive did not answer TEST UNIT READY (\(Self.ioWords(r.ioReturn)))")
        }
    }

    /// Nothing sent: `why`.
    static func notSent(_ drive: String, _ why: String, presence: TapePresence? = nil) -> TapeProbeAnswer {
        TapeProbeAnswer(drive: drive, outcome: .notSent(why), presence: presence ?? .notReady(why))
    }

    public var wasSent: Bool { if case .notSent = outcome { return false }; return true }

    static func ioWords(_ r: Int32) -> String {
        switch UInt32(bitPattern: r) {
        case 0: return "no error"
        case 0xE00002C5: return "kIOReturnExclusiveAccess"
        case 0xE00002D5: return "kIOReturnBusy"
        case 0xE00002C0: return "kIOReturnNoDevice"
        case 0xE00002E2: return "kIOReturnNotPermitted"
        case 0xE00002D6: return "kIOReturnTimeout"
        case 0xE00002BD: return "kIOReturnNoMemory"
        case 0xE00002BC: return "kIOReturnError"
        default: return String(format: "IOReturn 0x%08X", UInt32(bitPattern: r))
        }
    }

    /// A SCSI status (or the service failure SCSITaskLib puts in its place) in words.
    public static func statusWords(_ s: Int) -> String {
        let name: String
        switch s {
        case 0x00: name = "GOOD"
        case 0x01: name = "a timeout (the command did not complete)"
        case 0x02: name = "CHECK CONDITION"
        case 0x03: name = "no response (the drive did not take the command)"
        case 0x04: name = "CONDITION MET, or the drive is gone"
        case 0x05: name = "a delivery failure"
        case 0x08: name = "BUSY"
        case 0x18: name = "RESERVATION CONFLICT (another initiator reserved the drive)"
        case 0x28: name = "TASK SET FULL"
        case 0x30: name = "ACA ACTIVE"
        case 0x40: name = "TASK ABORTED"
        default: name = "an unknown status"
        }
        return "status \(name) (0x\(String(format: "%02X", s)))"
    }

    /// The sense in the SPC way, with its format; nil without sense data.
    public var senseWords: String? {
        guard status == 0x02, (0x70...0x73).contains(responseCode) else { return nil }
        return String(format: "sense %X/%02X/%02X (%@)", senseKey, asc, ascq, responseCode >= 0x72 ? "descriptor" : "fixed")
    }

    /// What the presence means, short.
    public var stateWords: String {
        switch presence {
        case .empty: return "empty"
        case .inMouth: return "in the drive's mouth (ejected, not loaded)"
        case .loaded: return "loaded"
        case .notReady(let why): return "not ready: \(why)"
        }
    }

    /// One line for the drive's probe log and the CLI.
    public var line: String {
        var parts = ["drive \(drive)"]
        switch outcome {
        case .notSent(let why): parts.append("not sent (\(why))")
        case .noDevice: parts.append("rc \(rc ?? -1) no such drive")
        case .cannotOpen: parts.append("rc \(rc ?? -2) cannot open (\(Self.ioWords(ioReturn)))")
        case .failed: parts.append("rc \(rc ?? -4) failed (\(Self.ioWords(ioReturn)))")
        case .answered:
            parts.append("rc \(rc ?? 0)")
            if let status { parts.append(Self.statusWords(status)) }
            if let s = senseWords { parts.append(s) }
            if tries > 1 { parts.append("\(tries) tries") }
        }
        parts.append("→ \(stateWords)")
        if wasSent { parts.append("\(milliseconds) ms") }
        return parts.joined(separator: ", ")
    }
}

public extension TapeError {
    /// The drive's cartridge is ejected, in its mouth: a look that may not load it stops there.
    static func inMouth(_ drive: String) -> TapeError {
        TapeError("The tape in drive \(drive) is ejected, still in the drive's mouth: it is not loaded again unless asked (Reload).")
    }
    var isInMouth: Bool { description.hasPrefix("The tape in drive ") && description.contains("still in the drive's mouth") }
    /// The drive did not say what it holds: nothing was mounted or loaded; asked again later.
    static func notReady(_ drive: String, _ why: String) -> TapeError {
        TapeError("Drive \(drive) did not say what it holds (\(why)); nothing was loaded or mounted, it is asked again later.")
    }
    var isNotReady: Bool { description.hasPrefix("Drive ") && description.contains(" did not say what it holds (") }
}

/// A look at a drive: what it holds, by its name when a cartridge is loaded.
public enum TapeLook {
    /// The tape in `drive` (nil: blank or not LTFS), as `TapeDriver.tapeInfo`, but a cartridge in
    /// the drive's mouth is loaded only when `mayLoad` — Reload (the card's, `replica tape load`); a
    /// job asking for that very tape goes through `prepareForJob`; Check never loads. The drive is
    /// asked first without loading (`presence`): empty throws `noTape`, in the mouth `inMouth`
    /// (unless `mayLoad`), not ready `notReady` — all three without a mount; only a loaded
    /// cartridge is mounted (or, with `mayLoad`, one in the mouth). A driver without any probe
    /// (`presence` nil: the simulated library always has one, LTFS has one unless a test removes
    /// it) is looked at by a mount, except a drive `knownEjected` or remembered ejected
    /// (AlphaReplica ejected its cartridge): never looked at then without `mayLoad`.
    public static func info(driver: TapeDriver, drive: String, mayLoad: Bool, knownEjected: Bool = false) throws -> TapeInfo? {
        switch driver.presence(of: drive) {
        case .empty?: throw TapeError.noTape(drive)
        case .inMouth?: if !mayLoad { throw TapeError.inMouth(drive) }
        case .notReady(let why)?: throw TapeError.notReady(drive, why)
        case .loaded?: break
        case nil: if (knownEjected || driver.ejectedTape(in: drive) != nil) && !mayLoad { throw TapeError.inMouth(drive) }
        }
        return try driver.tapeInfo(in: drive)
    }

    /// What a look says without mounting anything: `replica tapes --loaded` and the like. `.loaded`
    /// (then the caller may read the name with `info(mayLoad: false)`), or why it stops there.
    public enum Seen: Equatable, Sendable {
        case empty
        /// In the drive's mouth: the name AlphaReplica remembers ejecting there, if any.
        case inMouth(String?)
        case notReady(String)
        case loaded(TapeInfo?)
    }

    /// `info(mayLoad: false)` in words that never throw: what a free drive holds, by its name when
    /// a cartridge is loaded; a cartridge in the mouth is named from memory, never loaded.
    public static func seen(driver: TapeDriver, drive: String) -> Result<Seen, Error> {
        do { return .success(.loaded(try info(driver: driver, drive: drive, mayLoad: false))) }
        catch let e as TapeError where e.isNoTape { return .success(.empty) }
        catch let e as TapeError where e.isInMouth { return .success(.inMouth(driver.ejectedTape(in: drive)?.tape)) }
        catch let e as TapeError where e.isNotReady { return .success(.notReady(e.description)) }
        catch { return .failure(error) }
    }
}

/// The tapes AlphaReplica ejected, per drive, while their cartridge stays in the drive's mouth: the
/// name it had, when, and the drive's serial number. Kept in a file beside the drive locks, so the
/// app and `replica` share it. Forgotten as soon as the drive answers empty (taken out) or loaded
/// (pushed back in, reloaded), or a mount loads it.
///
/// - Every read and change holds a cross-process lock (`.ejected.lock`, `flock`), so two processes
///   (the app and `replica`) never lose each other's entries.
/// - A file that cannot be read is set aside (`.ejected.json.unreadable-<time>`, `problem` says
///   so), never read as empty and written over.
/// - Entries are keyed by the drive's serial (`serial:<SN>`, from macOS's registry) when it is
///   known, by its number only when it is not: a renumbering never makes one drive's entry erase or
///   take another's. Each entry also carries the number and the serial it was ejected under; an
///   entry under a number whose serial is another drive's is ignored, and, with no serial known now,
///   the entry ejected under that number answers.
public final class EjectedTapes {
    public struct Entry: Codable, Equatable, Sendable {
        public var tape: String
        public var at: Date
        /// The drive's serial number when it was ejected (nil: not known).
        public var serial: String?
        /// The drive's number when it was ejected (nil: an entry written before 2026-12-08, keyed by it).
        public var drive: String?
        public init(tape: String, at: Date, serial: String? = nil, drive: String? = nil) {
            self.tape = tape; self.at = at; self.serial = serial; self.drive = drive
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tape = try c.decode(String.self, forKey: .tape)
            at = try c.decodeIfPresent(Date.self, forKey: .at) ?? Date(timeIntervalSince1970: 0)
            serial = try c.decodeIfPresent(String.self, forKey: .serial)
            drive = try c.decodeIfPresent(String.self, forKey: .drive)
        }
    }
    let url: URL
    var lockURL: URL { url.deletingLastPathComponent().appendingPathComponent(".ejected.lock") }
    /// The serial number of drive N now (nil: not known; tests set it).
    var serialOf: ((String) -> String?)?
    private let lock = NSLock()
    /// Why the file was set aside, the last time it could not be read.
    public private(set) var problem: String?
    init(folder: URL, serial: ((String) -> String?)? = nil) {
        url = folder.appendingPathComponent(".ejected.json")
        serialOf = serial
    }

    /// Runs `f` with the entries, under this process's lock and the file's cross-process lock;
    /// writes them back when `f` changed them.
    private func locked<T>(_ f: (inout [String: Entry]) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        if fd >= 0 { while flock(fd, LOCK_EX) != 0 && errno == EINTR {} }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        var all: [String: Entry] = [:]
        if fm.fileExists(atPath: url.path) {
            do {
                let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
                all = try d.decode([String: Entry].self, from: Data(contentsOf: url))
            } catch {
                let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
                if (try? fm.moveItem(at: url, to: aside)) != nil {
                    problem = "The record of ejected tapes (\(url.lastPathComponent)) could not be read (\(error)); it was set aside as \(aside.lastPathComponent). Drives whose cartridge sits in their mouth are told by the drive itself."
                } else {
                    // Neither read nor set aside: left as it is, nothing written over it.
                    problem = "The record of ejected tapes (\(url.path)) cannot be read (\(error)) nor set aside; it is left as it is."
                    var copy = all
                    return f(&copy)
                }
            }
        }
        let before = all
        let out = f(&all)
        if all != before {
            let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]
            try? e.encode(all).write(to: url, options: .atomic)
        }
        return out
    }

    static func key(serial: String) -> String { "serial:" + serial }

    /// The entry of `drive`, and its key. Serial known: the entry recorded for that serial (under
    /// whatever key), else one under the drive's number that names no other serial. Serial not
    /// known: the one under the drive's number, else the latest ejected under that number.
    private static func find(_ all: [String: Entry], drive: String, serial: String?) -> (key: String, entry: Entry)? {
        if let serial {
            if let e = all[key(serial: serial)] { return (key(serial: serial), e) }
            if let hit = all.sorted(by: { $0.key < $1.key }).first(where: { $0.value.serial == serial }) { return (hit.key, hit.value) }
            guard let e = all[drive], e.serial == nil || e.serial == serial else { return nil }
            return (drive, e)
        }
        if let e = all[drive] { return (drive, e) }
        return all.filter { $0.value.drive == drive }.max { $0.value.at < $1.value.at }.map { ($0.key, $0.value) }
    }

    public func entry(_ drive: String) -> Entry? {
        let serial = serialOf?(drive)
        return locked { Self.find($0, drive: drive, serial: serial)?.entry }
    }
    public func remember(_ drive: String, tape: String?, at date: Date = Date()) {
        let serial = serialOf?(drive)
        locked { all in
            // What this very drive had recorded goes (under its serial, or under its number when
            // that entry names no other drive's serial); with no serial known, only the entry under
            // its number: an entry keyed by a serial may be another drive's now.
            if serial != nil { while let hit = Self.find(all, drive: drive, serial: serial) { all[hit.key] = nil } }
            else { all[drive] = nil }
            guard let tape else { return }
            all[serial.map(Self.key(serial:)) ?? drive] = Entry(tape: tape, at: date, serial: serial, drive: drive)
        }
    }
    public func forget(_ drive: String) {
        let serial = serialOf?(drive)
        locked { all in
            if let hit = Self.find(all, drive: drive, serial: serial) { all[hit.key] = nil }
        }
    }
}

public extension TapeLook {
    /// Before a job asking for `tape` (nil: a new, blank tape) uses `drive`. The drive is asked
    /// first, without loading anything:
    /// - empty or loaded: nothing to do here (the job identifies the tape as always);
    /// - in the mouth: loaded again only when it is the tape AlphaReplica ejected there under that
    ///   very name (the job's own identification loads it and checks the name, so another volume is
    ///   refused); any other job, or a new tape, is refused without loading it;
    /// - not ready (the drive could not be opened, did not answer, a tool may be opening it…): the
    ///   job is refused for now (`TapeError.isNotReady`: tried again later), nothing loaded;
    /// - `tookOver`, passed only by a job that took over a browse mount (`takeOverBrowseMount`, whose
    ///   claim it holds, so the probe is not sent): what AlphaReplica remembers decides, as for a
    ///   driver without a probe. Any other claim of this driver on the drive (a look, a session, a
    ///   probe of this process) is « not ready », as from another process: refused for now.
    /// Returns true when the job will load the ejected cartridge back. Nothing is forgotten here:
    /// the remembered name goes once a mount has loaded the cartridge (the drivers do it), so a job
    /// that fails before its mount leaves the drive « ejected » as it was.
    @discardableResult
    static func prepareForJob(driver: TapeDriver, drive: String, tape: String?, tookOver: Bool = false) throws -> Bool {
        let answer = driver.probe(drive: drive)
        let remembered = driver.ejectedTape(in: drive)?.tape
        let inMouth: Bool
        switch answer?.presence {
        case nil: inMouth = remembered != nil
        case .inMouth?: inMouth = true
        case .empty?, .loaded?: return false
        case .notReady(let why)?:
            guard tookOver, answer?.heldHere == true else { throw TapeError.notReady(drive, why) }
            inMouth = remembered != nil
        }
        guard inMouth else { return false }
        guard let tape, remembered == tape else {
            let what = remembered.map { "\($0), ejected" } ?? "an ejected tape"
            throw TapeError("Drive \(drive) holds \(what) (still in the drive's mouth): it is loaded again only for a job asking for that tape\(tape.map { ", not \($0)" } ?? ""). Take it out and insert \(tape ?? "a blank tape"), or Reload it.")
        }
        // Asked for by name: loaded on purpose by the job's own identification, which checks the name.
        return true
    }

    /// Reload: a cartridge in the drive's mouth loaded on purpose (the operator's Reload, or
    /// `replica tape load`), then identified. With `tape`, only that volume is accepted: another one
    /// is named in the error (it stays loaded, unused). A drive that does not say what it holds is
    /// not touched.
    static func reload(driver: TapeDriver, drive: String, tape: String? = nil) throws -> TapeInfo? {
        let info = try info(driver: driver, drive: drive, mayLoad: true)
        driver.forgetEjected(in: drive)
        if let tape, info?.name != tape {
            throw TapeError("Drive \(drive) loaded \(info?.name ?? "a blank or non-LTFS tape"), not \(tape): it is not used for \(tape).")
        }
        return info
    }
}
