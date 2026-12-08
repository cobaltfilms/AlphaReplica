import Foundation
import ReplicaEngine

/// A tape drive as AlphaReplica uses it: what is loaded, format it, mount it as
/// a folder (LTFS), unmount. Writing and verifying go through the normal copy
/// engine on the mount point.
public protocol TapeDriver: AnyObject {
    var name: String { get }
    func drives() throws -> [TapeDrive]
    /// The LTFS volume in `drive` (name, free space), nil when the tape is blank or not LTFS.
    /// Throws when the drive is empty or another program holds it.
    func tapeInfo(in drive: String) throws -> TapeInfo?
    func format(drive: String, _ format: TapeFormat) throws
    /// Mounts the tape as a folder (read-only when asked: never a writable mount then). The drive
    /// stays claimed until `unmount`.
    func mount(drive: String, readOnly: Bool) throws -> URL
    /// Unmounts the tape this driver mounted or claimed. Refused for a drive this driver does not
    /// hold: another AlphaReplica process may be writing to it.
    func unmount(drive: String) throws
    /// Throws unless `root` is still the mount, by this driver, of the volume `tape` in `drive`
    /// (writable when asked): a session checks it before each item and before sealing, so it never
    /// writes into a mount point whose tape went away (the Mac's own disk), nor onto another tape.
    func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws
    /// The check a session makes about every second while it writes: cheap, and asking the drive
    /// nothing (LTFS: the mount root is still the device mounted there and the volume's name is the
    /// tape's; no statfs, which LTFS answers with SCSI commands). `verifyMount` stays the check before
    /// each item and each seal.
    func verifyMountQuickly(drive: String, root: URL, tape: String) throws
    /// What lies in the drive's bare mount point when no tape is mounted there: files written to the
    /// Mac's own disk after a tape went away. nil when there is nothing, or only AlphaReplica's own
    /// empty leftovers (removed). A driver without a mount point of its own answers nil.
    func bareMountPointProblem(drive: String) -> String?
    /// Writes the tape's index now (the tape is mounted for writing). A driver that cannot does nothing.
    func syncIndex(drive: String) throws
    func preflight() -> [PreflightCheck]
    /// Another program, or another AlphaReplica process, holds the drive: it must not be opened.
    /// Answered without opening the drive.
    func holder(of drive: String) -> DriveHolder?
    /// Takes the drive for this driver (a session claims it from its first look to its last write),
    /// so no other AlphaReplica process uses it meanwhile. Claims nest; each needs its `release`.
    func claim(drive: String) throws
    func release(drive: String)
    /// What the copy engine should do on these drives besides writing (a simulated drive's speed or
    /// failure); nil for a real drive.
    func copyHooks(for drives: [String]) -> CopyTestHooks?
    /// Takes the drive only when this driver holds no claim on it (checked and taken at once), and
    /// keeps any other thread of this driver from nesting a claim until `releaseExclusive` of the
    /// token returned: what an eject needs. The window closes there whatever the eject left
    /// (a mount whose unmount failed keeps a claim of its own, never the window). Throws when the
    /// drive is in use here or elsewhere.
    func claimExclusively(drive: String) throws -> ExclusiveClaim
    func releaseExclusive(_ claim: ExclusiveClaim)
    /// Takes the tape out of `drive`. Only an idle drive: refused while anything mounts or claims it
    /// (this AlphaReplica included: unmount first), and never a drive another program holds. With
    /// `tape`, only when the drive holds that volume; `identified`: the caller has just read that
    /// name from the drive (a look seconds ago), so no mount is spent reading it again — LTFS then
    /// checks the name on its one ejecting mount. A driver that cannot eject throws. Returning is
    /// not proof the tape came out: `TapeEject.ejectAndLook` looks.
    func eject(drive: String, tape: String?, identified: Bool) throws
    /// Mounts as `mount(drive:readOnly:)`; with `ejectAtUnmount`, the tape comes out when it is
    /// unmounted (LTFS's `eject` option: one mount for a restore and its eject).
    func mount(drive: String, readOnly: Bool, ejectAtUnmount: Bool) throws -> URL
    /// Whether `eject` can take out a blank (or non-LTFS) tape: LTFS ejects only a tape it can mount.
    var canEjectBlank: Bool { get }
    /// What the drive holds, asked without loading or mounting anything (`TapePresence`); nil only
    /// when this driver has no way to ask (no probe at all). A drive that cannot be asked now is
    /// `.notReady`, never nil. Every automatic look asks it first (`TapeLook`).
    func presence(of drive: String) -> TapePresence?
    /// `presence`, with what was sent and what came back (`replica tape probe`, the probe log).
    func probe(drive: String) -> TapeProbeAnswer?
    /// The tape AlphaReplica ejected from `drive`, while its cartridge is still in the mouth (shared
    /// by the app and `replica`). nil: none, or forgotten (the drive answered empty or loaded).
    func ejectedTape(in drive: String) -> EjectedTapes.Entry?
    func forgetEjected(in drive: String)
    /// Why the record of ejected tapes was set aside (it could not be read), if it was.
    var ejectedRecordProblem: String? { get }
}

public extension TapeDriver {
    func syncIndex(drive: String) throws {}
    func verifyMountQuickly(drive: String, root: URL, tape: String) throws { try verifyMount(drive: drive, root: root, tape: tape, writable: true) }
    func bareMountPointProblem(drive: String) -> String? { nil }
    func holder(of drive: String) -> DriveHolder? { nil }
    func claim(drive: String) throws {}
    func release(drive: String) {}
    func copyHooks(for drives: [String]) -> CopyTestHooks? { nil }
    func claimExclusively(drive: String) throws -> ExclusiveClaim { try claim(drive: drive); return ExclusiveClaim(drive: drive) }
    func releaseExclusive(_ claim: ExclusiveClaim) { release(drive: claim.drive) }
    func eject(drive: String, tape: String?, identified: Bool) throws { throw TapeError("Ejecting a tape is not available with \(name) yet: use the drive's eject button.") }
    /// The tape named (or any) is identified from the drive first.
    func eject(drive: String, tape: String?) throws { try eject(drive: drive, tape: tape, identified: false) }
    func mount(drive: String, readOnly: Bool, ejectAtUnmount: Bool) throws -> URL {
        if ejectAtUnmount { throw TapeError("Ejecting a tape is not available with \(name) yet: use the drive's eject button.") }
        return try mount(drive: drive, readOnly: readOnly)
    }
    var canEjectBlank: Bool { false }
    func presence(of drive: String) -> TapePresence? { nil }
    func probe(drive: String) -> TapeProbeAnswer? { presence(of: drive).map { TapeProbeAnswer($0, drive: drive) } }
    func ejectedTape(in drive: String) -> EjectedTapes.Entry? { nil }
    func forgetEjected(in drive: String) {}
    var ejectedRecordProblem: String? { nil }
    /// Mounted for writing.
    func mount(drive: String) throws -> URL { try mount(drive: drive, readOnly: false) }
    /// Name of the LTFS volume in `drive`, nil when the tape is blank or not LTFS.
    func loadedTape(in drive: String) throws -> String? { try tapeInfo(in: drive)?.name }
    /// A job takes a drive this driver mounted read-only to browse: the drive is claimed for the job
    /// first, then the browse mount is unmounted under that claim, so no other AlphaReplica process
    /// takes the drive between that unmount and the job's own mount. Returns with the claim held:
    /// the caller releases it once the job is over (the job's own claims nest inside it).
    func takeOverBrowseMount(drive: String) throws {
        try claim(drive: drive)
        do { try unmount(drive: drive) } catch { release(drive: drive); throw error }
    }
    /// The defaults Canister uses (Discovery Channel layout, compression on), on a tape that holds no LTFS volume.
    func format(drive: String, name: String, serial: String) throws {
        try format(drive: drive, TapeFormat(name: name, serial: serial))
    }
}

/// How a tape is formatted: what Canister's "Erase LTO Tape" sheet offers.
public struct TapeFormat: Equatable, Sendable {
    /// LTFS volume name (what Finder, Canister and the catalogue show).
    public var name: String
    /// LTFS tape serial: 6 characters, A–Z and 0–9 (Canister proposes the date, yyMMdd).
    public var serial: String
    /// Discovery Channel's delivery spec: a `metadata.xml` at the root must sit in the index partition.
    /// Canister formats every tape this way; it changes nothing for other workflows.
    public var discovery = true
    /// Netflix (and most studio deliveries): LTO hardware compression off.
    public var netflix = false
    /// The tape holds an LTFS volume that this format destroys (mkltfs --force).
    public var erase = false

    public init(name: String, serial: String, discovery: Bool = true, netflix: Bool = false, erase: Bool = false) {
        self.name = name; self.serial = serial; self.discovery = discovery; self.netflix = netflix; self.erase = erase
    }

    /// AlphaReplica's default serial: from the tape's name (its last six letters and digits, padded
    /// with 0), so two tapes formatted the same day get different serials, as a session's do.
    public static func serial(forName name: String) -> String {
        let alnum = name.uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }.map(Character.init)
        return String(String(alnum).suffix(6)).padding(toLength: 6, withPad: "0", startingAt: 0)
    }

    /// Canister's default serial: today's date, yyMMdd.
    public static func defaultSerial(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyMMdd"
        return f.string(from: date)
    }

    public static func isValidSerial(_ s: String) -> Bool {
        s.count == 6 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// Why this format cannot run, empty when it can.
    public var problems: [String] {
        var p: [String] = []
        if name.isEmpty { p.append("Give the tape a name.") }
        else if !TapeName.isSafe(name) { p.append("“\(TapeName.safeFileName(name))” is not a usable tape name (no /, :, leading dot or control character).") }
        if !Self.isValidSerial(serial) { p.append("The serial must be 6 characters, A–Z and 0–9.") }
        return p
    }

    /// The arguments Canister passes to mkltfs, in the same long form.
    public func mkltfsArguments(drive: String) -> [String] {
        ["--device=\(drive)", "--volume-name=\(name)", "--tape-serial=\(serial)"]
            + (discovery ? ["--rules=size=1M/name=metadata.xml"] : [])
            + (netflix ? ["--no-compression"] : [])
            + (erase ? ["--force"] : [])
    }
}

/// What a drive holds, read from the tape itself in one mount.
public struct TapeInfo: Equatable, Sendable {
    /// The LTFS volume name (outside input: compared, never used as a path).
    public var name: String
    public var volumeUUID: String?
    /// Free and total space LTFS reports for the volume, when it does.
    public var free: UInt64?
    public var total: UInt64?
    /// The tape was mounted by an AlphaReplica that is gone (it quit or crashed with the tape
    /// mounted): reading it unmounted it. The operator is told.
    public var unmountedLeftover = false
    public init(name: String, volumeUUID: String? = nil, free: UInt64? = nil, total: UInt64? = nil) {
        self.name = name; self.volumeUUID = volumeUUID; self.free = free; self.total = total
    }

    /// What can still be planned onto the tape: its free space less the index reserve (5 % of the tape).
    public var usableFree: UInt64? {
        guard let free else { return nil }
        let reserve = UInt64(Double(total ?? 0) * LTOGeneration.indexReserve)
        return free > reserve ? free - reserve : 0
    }
}

public struct TapeDrive: Equatable, Sendable, Codable {
    public var id: String
    public var model: String
    public var serial: String
    public init(id: String, model: String, serial: String) { self.id = id; self.model = model; self.serial = serial }
}

public struct PreflightCheck: Equatable, Sendable {
    public enum State: Sendable { case ok, warning, failed }
    public var title: String
    public var state: State
    public var detail: String
    public init(title: String, state: State, detail: String) { self.title = title; self.state = state; self.detail = detail }
}

public struct TapeError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
    /// The tape a session writes to is no longer mounted where it was (or is another one).
    public static func mountGone(_ drive: String, _ tape: String, _ why: String) -> TapeError {
        TapeError("\(tape) is no longer mounted in drive \(drive) (\(why)); nothing more is written.")
    }
    /// The drive holds no cartridge.
    public static func noTape(_ drive: String) -> TapeError { TapeError("No tape in drive \(drive).") }
    public var isNoTape: Bool { description.hasPrefix("No tape in drive ") }
    /// An eject refused: the drive did not say what it holds, so the ejecting mount might load a
    /// cartridge left in its mouth (Paul, 2026-12-08). Mounting it is the operator's decision.
    public static func doesNotAnswer(_ drive: String, _ why: String) -> TapeError {
        TapeError("Drive \(drive) does not answer: Mount it, then Eject. (\(why); nothing was loaded or ejected.)")
    }
    public var isDoesNotAnswer: Bool { description.hasPrefix("Drive ") && description.contains(" does not answer: Mount it, then Eject") }
}

// MARK: - Simulated tapes (tests, demos, dry runs)

/// A simulated library: a folder where each sub-folder is a tape, and `driveCount` drives that each
/// hold one tape, a blank one, or nothing. Lets the whole write → verify → catalogue → restore path
/// run without hardware, with several drives.
///
/// What each drive holds, and which drive "another program" holds, is kept in the library
/// (`.drives.json`), so the app and `replica --simulated` see the same library, as they would see
/// real drives; each drive has a lock file (`.drives/`) like LTFS's. A drive never loaded holds a
/// blank tape. Speed and failures (`simulate`) belong to one driver object.
public final class FolderTapeDriver: TapeDriver {
    public let name = "Simulated tape library"
    public let library: URL
    public let driveCount: Int

    public enum Slot: Codable, Equatable, Sendable {
        case empty, blank
        case tape(String)
        /// Ejected, still in the drive's mouth (the tape's name; nil: a blank one): any use of the
        /// drive — a look, a mount, a format — loads it again, as LTFS does.
        case ejected(String?)
    }

    struct State: Codable {
        var slots: [String: Slot] = [:]
        var holders: [String: DriveHolder] = [:]
    }

    /// Native capacity of a simulated tape: its generation's, else LTO-8's.
    public var capacity: (String) -> UInt64 = { LTOGeneration.capacity[TapeName.generation($0) ?? 8] ?? 12_000_000_000_000 }

    private let lock = NSLock()
    let locks: DriveLocks
    private var mountHeld: Set<String> = []
    private var mounted: [String: URL] = [:]
    private var mountedReadOnly: [String: Bool] = [:]
    /// Drives whose tape comes out at unmount (`mount(drive:readOnly:ejectAtUnmount:)`).
    private var ejectAtUnmount: Set<String> = []
    private var savedModes: [String: [String: mode_t]] = [:]
    /// Every mount, in order, and whether it was read-only (tests check a restore never mounts for writing).
    public private(set) var mountLog: [(drive: String, readOnly: Bool)] = []
    /// How many times each drive was opened (a look, a mount, a format): a drive another program holds stays at 0.
    public private(set) var opens: [String: Int] = [:]

    struct Simulation { var bytesPerSecond: Double?; var failAfterBytes: UInt64?; var written: UInt64 = 0; var started: Date? }
    private var simulations: [String: Simulation] = [:]

    public init(library: URL, driveCount: Int = 1) {
        self.library = library
        self.driveCount = max(1, driveCount)
        locks = DriveLocks(folder: library.appendingPathComponent(".drives", isDirectory: true))
        ejected = EjectedTapes(folder: library.appendingPathComponent(".drives", isDirectory: true))
        try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    var stateURL: URL { library.appendingPathComponent(".drives.json") }

    /// A simulated library's own catalogue (`LIBRARY/.catalogue/tapes.sqlite`), for the app and
    /// `replica --simulated` alike: a simulated tape never enters the real catalogue.
    public static func catalogueURL(library: URL) -> URL {
        library.appendingPathComponent(".catalogue/tapes.sqlite")
    }
    /// And its own export (`LIBRARY/.catalogue/export`): simulated tapes never reach the export a
    /// planner (Cockpit) reads.
    public static func exportURL(library: URL) -> URL {
        library.appendingPathComponent(".catalogue/export", isDirectory: true)
    }

    func readState() -> State {
        (try? JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))) ?? State()
    }

    func changeState(_ f: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var s = readState()
        f(&s)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL, options: .atomic) }
    }

    func isFormatted(_ tape: String) -> Bool {
        var dir: ObjCBool = false
        return TapeName.isSafe(tape) && FileManager.default.fileExists(atPath: library.appendingPathComponent(tape).path, isDirectory: &dir) && dir.boolValue
    }

    public func slot(_ drive: String) -> Slot { readState().slots[drive] ?? .blank }

    /// Put a tape in `drive` (`nil` = a blank tape). A name the library has no folder for is a blank tape.
    public func load(_ tape: String?, in drive: String = "0") { changeState { $0.slots[drive] = tape.map { .tape($0) } ?? .blank } }
    /// Take the tape out (from the drive's mouth too): the drive is empty.
    public func unload(_ drive: String) { changeState { $0.slots[drive] = .empty } }
    /// The operator pushes an ejected cartridge back in: it loads itself.
    public func pushIn(_ drive: String) {
        changeState { if case .ejected(let t)? = $0.slots[drive] { $0.slots[drive] = t.map { .tape($0) } ?? .blank } }
    }
    /// How many times each drive loaded a cartridge from its mouth (tests: automatic looks never do).
    public private(set) var loads: [String: Int] = [:]
    /// As LTFS opening a drive: a cartridge in its mouth is loaded.
    func loadIfEjected(_ drive: String) {
        var loaded = false
        changeState { if case .ejected(let t)? = $0.slots[drive] { $0.slots[drive] = t.map { .tape($0) } ?? .blank; loaded = true } }
        if loaded { lock.lock(); loads[drive, default: 0] += 1; lock.unlock(); ejected.forget(drive) }
    }

    /// As TEST UNIT READY: never loads anything. A drive found empty or loaded forgets the tape
    /// ejected there.
    public func presence(of drive: String) -> TapePresence? {
        do { try check(drive) } catch { return .notReady("\(error)") }
        switch slot(drive) {
        case .empty: ejected.forget(drive); return .empty
        case .ejected: return .inMouth
        case .blank, .tape: ejected.forget(drive); return .loaded
        }
    }
    let ejected: EjectedTapes
    public func ejectedTape(in drive: String) -> EjectedTapes.Entry? { ejected.entry(drive) }
    public func forgetEjected(in drive: String) { ejected.forget(drive) }
    public var ejectedRecordProblem: String? { ejected.problem }
    /// Another program (Canister…) mounts `drive`: AlphaReplica must not open it. nil gives it back.
    public func holdByOtherProgram(_ drive: String, owner: String?, tape: String? = nil) {
        changeState { $0.holders[drive] = owner.map { DriveHolder(owner: $0, tape: tape) } }
    }
    /// The drive writes at `bytesPerSecond` at most, and/or loses every file once `failAfterBytes` are written.
    public func simulate(drive: String, bytesPerSecond: Double? = nil, failAfterBytes: UInt64? = nil) {
        lock.lock(); defer { lock.unlock() }
        simulations[drive] = (bytesPerSecond == nil && failAfterBytes == nil) ? nil : Simulation(bytesPerSecond: bytesPerSecond, failAfterBytes: failAfterBytes)
    }

    public func drives() throws -> [TapeDrive] {
        (0..<driveCount).map { TapeDrive(id: "\($0)", model: "Simulated LTO", serial: String(format: "SIM%04d", $0 + 1)) }
    }

    func check(_ drive: String) throws {
        guard let n = Int(drive), (0..<driveCount).contains(n), String(n) == drive else { throw TapeError("There is no drive \(drive) in the simulated library.") }
        if let h = readState().holders[drive] { throw TapeError("Drive \(drive) is in use by \(h.description). AlphaReplica leaves it alone until it is unmounted.") }
    }

    func opened(_ drive: String) { lock.lock(); opens[drive, default: 0] += 1; lock.unlock() }

    public func holder(of drive: String) -> DriveHolder? { readState().holders[drive] ?? locks.holder(drive) }
    public func claim(drive: String) throws { try check(drive); try locks.claim(drive) }
    public func claimExclusively(drive: String) throws -> ExclusiveClaim { try check(drive); return try locks.claimExclusively(drive) }
    public func releaseExclusive(_ claim: ExclusiveClaim) { locks.release(claim) }
    public func release(drive: String) { locks.release(drive) }

    public func tapeInfo(in drive: String) throws -> TapeInfo? {
        try claim(drive: drive)
        defer { release(drive: drive) }
        opened(drive)
        loadIfEjected(drive)
        switch slot(drive) {
        case .empty: throw TapeError.noTape(drive)
        case .blank, .ejected: return nil
        case .tape(let t):
            guard isFormatted(t) else { return nil }
            let cap = capacity(t)
            let used = Self.bytes(in: library.appendingPathComponent(t, isDirectory: true))
            return TapeInfo(name: t, free: cap > used ? cap - used : 0, total: cap)
        }
    }

    static func bytes(in folder: URL) -> UInt64 {
        var total: UInt64 = 0
        let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let u = e?.nextObject() as? URL {
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true { total += UInt64(v.fileSize ?? 0) }
        }
        return total
    }

    /// As mkltfs: a tape that holds a volume is only reformatted with `erase`, and then its files are
    /// gone. A name the library already has a folder for (another tape) is refused: formatting
    /// never removes a folder other than the erased tape's.
    public func format(drive: String, _ format: TapeFormat) throws {
        let name = format.name
        guard TapeName.isSafe(name) else { throw TapeError("“\(TapeName.safeFileName(name))” is not a usable tape name.") }
        try claim(drive: drive)
        defer { release(drive: drive) }
        opened(drive)
        loadIfEjected(drive)
        let s = slot(drive)
        if s == .empty { throw TapeError.noTape(drive) }
        var current: String?
        if case .tape(let t) = s, isFormatted(t) { current = t }
        if current != nil && !format.erase {
            throw TapeError("The tape in drive \(drive) holds the LTFS volume \(current!); erase it to format it again.")
        }
        let u = library.appendingPathComponent(name)
        if name != current && FileManager.default.fileExists(atPath: u.path) {
            throw TapeError("The simulated library already holds a folder named \(name) (another tape); nothing was done.")
        }
        if let current { try FileManager.default.removeItem(at: library.appendingPathComponent(current)) }
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        load(name, in: drive)
    }

    /// As LTFS's `eject` option: the drive is emptied when this mount is unmounted.
    public func mount(drive: String, readOnly: Bool, ejectAtUnmount eject: Bool) throws -> URL {
        let root = try mount(drive: drive, readOnly: readOnly)
        if eject { lock.lock(); ejectAtUnmount.insert(drive); lock.unlock() }
        return root
    }

    /// As LTFS's `-o ro`: a read-only mount refuses writes (its folders lose their write permission
    /// until unmounted), and a drive mounted for writing is not handed out read-only.
    public func mount(drive: String, readOnly: Bool) throws -> URL {
        lock.lock(); let held = mountHeld.contains(drive); let wasReadOnly = mountedReadOnly[drive]; lock.unlock()
        if held, wasReadOnly == false, readOnly {
            throw TapeError("Drive \(drive) is mounted for writing by this AlphaReplica: it is not handed out read-only meanwhile.")
        }
        if held, wasReadOnly == true, !readOnly {
            // Mounted again for writing: the folders get their modes back.
            lock.lock(); let modes = savedModes.removeValue(forKey: drive); lock.unlock()
            for (path, mode) in modes ?? [:] { chmod(path, mode) }
        }
        if !held { try claim(drive: drive) }
        opened(drive)
        loadIfEjected(drive)
        guard case .tape(let t) = slot(drive), isFormatted(t) else {
            if !held { release(drive: drive) }
            throw TapeError(slot(drive) == .empty ? "No tape in drive \(drive)." : "No LTFS tape in drive \(drive).")
        }
        let root = library.appendingPathComponent(t, isDirectory: true)
        let modes = readOnly && wasReadOnly != true ? Self.makeReadOnly(root) : nil
        lock.lock(); if let modes { savedModes[drive] = modes }; mountHeld.insert(drive); mounted[drive] = root; mountedReadOnly[drive] = readOnly; mountLog.append((drive, readOnly)); lock.unlock()
        return root
    }

    /// Refused when another driver holds the drive (another AlphaReplica process may be writing).
    public func unmount(drive: String) throws {
        lock.lock()
        let held = mountHeld.contains(drive)
        let modes = savedModes[drive]
        lock.unlock()
        guard held || locks.isClaimed(drive) else {
            if let h = locks.holder(drive) { throw TapeError("Drive \(drive) is held by \(h.owner): not unmounted.") }
            return
        }
        if let modes { for (path, mode) in modes { chmod(path, mode) } }
        lock.lock(); mountHeld.remove(drive); mounted[drive] = nil; mountedReadOnly[drive] = nil; savedModes[drive] = nil
        let eject = ejectAtUnmount.remove(drive) != nil; lock.unlock()
        if eject {
            var name: String?
            changeState { if case .tape(let t)? = $0.slots[drive] { $0.slots[drive] = .ejected(t); name = t } }
            ejected.remember(drive, tape: name)
        }
        if held { release(drive: drive) }
    }

    public func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {
        lock.lock(); let m = mounted[drive], ro = mountedReadOnly[drive] ?? true; lock.unlock()
        guard let m, m.standardizedFileURL.path == root.standardizedFileURL.path else { throw TapeError.mountGone(drive, tape, "not mounted by this AlphaReplica") }
        guard slot(drive) == .tape(tape), isFormatted(tape), m.lastPathComponent == tape else {
            throw TapeError.mountGone(drive, tape, "the drive holds \(slot(drive))")
        }
        if writable && ro { throw TapeError.mountGone(drive, tape, "mounted read-only") }
    }

    /// Folders of a read-only mount lose their write permission (files keep theirs), so a write is
    /// refused; `unmount` gives each its mode back. Returns the modes it changed.
    static func makeReadOnly(_ root: URL) -> [String: mode_t] {
        var dirs = [root.path]
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [], errorHandler: { _, _ in true }) {
            while let u = e.nextObject() as? URL {
                if let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink != true { dirs.append(u.path) }
            }
        }
        var saved: [String: mode_t] = [:]
        for d in dirs {
            var st = stat()
            guard lstat(d, &st) == 0 else { continue }
            let mode = st.st_mode & 0o7777
            if mode & 0o222 != 0 { saved[d] = mode; chmod(d, mode & ~0o222) }
        }
        return saved
    }

    public func preflight() -> [PreflightCheck] {
        var c = [PreflightCheck(title: "Simulated library", state: .ok, detail: library.path)]
        for (d, h) in readState().holders.sorted(by: { $0.key < $1.key }) {
            c.append(PreflightCheck(title: "Drive \(d)", state: .warning, detail: "In use by \(h.description). AlphaReplica leaves it alone until it is unmounted."))
        }
        return c
    }

    /// A drive's speed is kept file by file (the engine waits after each file written there), and a
    /// failing drive loses every file written once its limit is passed (the file is emptied: the
    /// write's own check sees it).
    public func copyHooks(for drives: [String]) -> CopyTestHooks? {
        lock.lock(); let any = drives.contains { simulations[$0] != nil }; lock.unlock()
        guard any else { return nil }
        var h = CopyTestHooks()
        h.afterFileWritten = { [weak self] _, _, url in self?.written(url) }
        return h
    }

    /// As a drive's eject button: the drive is then empty. Refused while it is mounted or claimed
    /// (by this driver too: a session, a look), held by "another program", or empty; with `tape`,
    /// when it holds another one.
    public var canEjectBlank: Bool { true }
    public func eject(drive: String, tape: String?, identified: Bool) throws {
        try check(drive)
        lock.lock(); let held = mountHeld.contains(drive); lock.unlock()
        if held { throw TapeError("Drive \(drive) is mounted: unmount it first, then eject.") }
        // Claimed only if nothing of this AlphaReplica's holds it, in one step (a session claiming
        // the drive in between is refused, not nested).
        let exclusive: ExclusiveClaim
        do { exclusive = try claimExclusively(drive: drive) } catch is DriveLocks.HeldHere { throw TapeError("Drive \(drive) is in use by this AlphaReplica: nothing was ejected.") }
        defer { releaseExclusive(exclusive) }
        opened(drive)
        switch slot(drive) {
        case .empty: throw TapeError.noTape(drive)
        case .ejected: try TapeEject.alreadyInMouth(drive: drive, tape: tape, remembered: ejected.entry(drive)?.tape); return
        case .tape(let t) where tape != nil && t != tape:
            throw TapeError("Drive \(drive) holds \(t), not \(tape!): nothing was ejected.")
        case .blank where tape != nil:
            throw TapeError("Drive \(drive) holds a blank tape, not \(tape!): nothing was ejected.")
        default: break
        }
        // As a drive's eject: the cartridge stays in its mouth until taken out.
        var name: String?
        changeState { s in
            if case .tape(let t)? = s.slots[drive] { s.slots[drive] = .ejected(t); name = t } else { s.slots[drive] = .ejected(nil) }
        }
        ejected.remember(drive, tape: name)
    }

    func written(_ url: URL) {
        let path = url.standardizedFileURL.path
        lock.lock()
        guard let (drive, _) = mounted.first(where: { path.hasPrefix($0.value.standardizedFileURL.path + "/") }), var sim = simulations[drive] else { lock.unlock(); return }
        let size = UInt64((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)??.uint64Value ?? 0)
        let start = sim.started ?? Date()
        sim.started = start
        sim.written += size
        simulations[drive] = sim
        lock.unlock()
        if let limit = sim.failAfterBytes, sim.written > limit, let h = FileHandle(forWritingAtPath: path) {
            try? h.truncate(atOffset: 0); try? h.close()
        }
        if let speed = sim.bytesPerSecond, speed > 0 {
            let due = start.addingTimeInterval(Double(sim.written) / speed).timeIntervalSinceNow
            if due > 0 { Thread.sleep(forTimeInterval: due) }
        }
    }
}

// MARK: - LTFS (IBM / HPE / Quantum drives through the LTFS reference implementation)

/// Drives real LTO through the LTFS command-line tools (`ltfs`, `mkltfs`) and macFUSE.
///
/// AlphaReplica ships its own LTFS (`scripts/build-ltfs.sh`: the open-source reference
/// implementation, the same code Canister ships, built with its ICU) in
/// `AlphaReplica.app/Contents/Helpers/LTFS`, and uses it first. It writes that LTFS's configuration
/// itself (`ltfs.conf` in Application Support/AlphaReplica/LTFS, with the plugins' real path) and
/// passes it to every call. Only macFUSE must be installed. Without its own LTFS (a build without
/// it, an Intel Mac for now) it falls back to an installed one: Canister's 2.4.8.2 in
/// `/usr/local/canister/bin`, a vendor's in /Library/Frameworks/LTFS.framework, Homebrew's.
///
/// Canister mounts a tape with
/// `ltfs <~/Library/Application Support/Canister/.MountIndexData/<id>> -o devname=0 -o volname=<TAPE>
///  -o sync_type=time@5 -o daemon_timeout=600 -f` (AlphaReplica writes the index less often, see `indexMinutes`).
/// AlphaReplica mounts under its own Application Support folder (never
/// /Volumes, which only root may write) and never touches a drive another program has mounted.
/// Like Canister it runs `ltfs -f` and keeps it running for as long as the tape is mounted; ltfs's
/// messages go to ~/Library/Logs/AlphaReplica/ltfs-drive<n>.log (a pipe nobody reads fills up at
/// 16 KB and blocks ltfs mid-mount, as happened on the archive Mac on 2026-12-04; a pipe closed by a
/// quitting app would kill ltfs with SIGPIPE in the middle of a write).
/// Mounting, formatting, writing and reading back were checked on the archive Mac's two LTO-8
/// drives from 2026-12-04 with Canister's LTFS.
public final class LTFSDriver: TapeDriver {
    public let name = "LTFS"
    public let ltfs: URL?
    public let mkltfs: URL?
    /// The configuration file passed to every call: set for AlphaReplica's own LTFS, which has no
    /// usable built-in path; nil for an installed LTFS, which finds its own.
    public let config: URL?

    /// The LTFS release `scripts/build-ltfs.sh` builds (its `ltfs -V` says "2.4.9.0 (Prelim)": upstream's VERSION file).
    public static let ownVersion = "2.4.9.1"

    static let searchPaths = ["/usr/local/canister/bin",
                              "/Library/Frameworks/LTFS.framework/Versions/Current/usr/bin",
                              "/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin", "/usr/bin"]

    public static var mountRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/Mounts", isDirectory: true)
    }

    /// Where each mount's ltfs messages go.
    public static var logFolder: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/AlphaReplica", isDirectory: true)
    }

    /// Where this driver mounts tapes and keeps ltfs's messages (the static folders, except in tests).
    let mounts: URL
    let logs: URL
    /// One lock file per drive beside the mount points: two AlphaReplica processes (the app and
    /// `replica`) never use one drive at once.
    let locks: DriveLocks
    private let stateLock = NSLock()
    private var mountHeld: Set<String> = []
    /// The device of each mount this driver made (`stat`'s st_dev of the mount root): the quick check
    /// compares it, without asking LTFS anything.
    private var mountDevices: [String: dev_t] = [:]
    /// The ltfs this driver started per drive, and whether with the eject option (until unmounted).
    private var startedHere: [String: Bool] = [:]
    /// When this driver last unmounted a tape it had mounted itself without the eject option: the
    /// cartridge is then known to be loaded (a mount of it a moment ago), so an eject may go on even
    /// if the drive does not answer the probe (`eject`). Forgotten at the next mount, eject, or a
    /// probe answering empty or « in the mouth », and after `loadedMemory`.
    private var unmountedLoaded: [String: Date] = [:]
    static let loadedMemory: TimeInterval = 600
    /// Tests: the process list (`ps -o pid=,command=`), each process's parent, what is mounted
    /// (`mountState`), the umount tool. Set before the driver is used.
    var processList: (() -> String)?
    var parentOf: ((Int32) -> Int32?)?
    var mountStateOverride: ((URL) -> Bool?)?
    /// Tests: what `lstat` says of a mount point (`deviceState`).
    var deviceStateOverride: ((URL) -> DeviceState)?
    var umountTool = URL(fileURLWithPath: "/sbin/umount")
    /// How a drive is asked what it holds without loading anything: IOKit's TEST UNIT READY for the
    /// app and `replica` (`init()`); nil in tests (no real drive is ever asked), which may set one.
    var presenceProbe: ((String) -> TapeProbeAnswer)?
    /// How long an unmount waits for ltfs to write its index and exit before it gives up (and keeps
    /// the drive).
    var ltfsExitTimeout: TimeInterval = 600

    /// `busy(drive:)` from the real process list, or the tests' one.
    func busyNow(_ drive: String) -> Busy? { Self.busy(drive: drive, processList: processList?()) }
    /// `mountState`, or the tests' one.
    func state(_ mp: URL) -> Bool? {
        if let f = mountStateOverride { return f(mp) }
        return Self.mountState(mp)
    }
    /// `deviceState`, or the tests' one.
    func deviceState(_ mp: URL) -> DeviceState {
        if let f = deviceStateOverride { return f(mp) }
        return Self.deviceState(mp)
    }

    /// What a mount point is, from `lstat` of it and of its parent alone: no statfs, so LTFS is asked
    /// nothing (it answers statfs with commands to the drive, and a drive that does not answer makes
    /// statfs fail while the tape is still mounted).
    public enum DeviceState: Equatable, Sendable {
        /// Nothing there.
        case absent
        /// A plain folder on its parent's volume: nothing is mounted on it.
        case folder
        /// Its device is not its parent's: a volume is mounted there.
        case mounted
        /// A symbolic link: never followed, nothing is mounted through it.
        case link
        /// A file, a pipe…: nothing can be mounted there.
        case notAFolder
        /// It cannot be read (a FUSE mount whose daemon does not answer, a permission): taken as mounted.
        case unreadable(String)
    }

    static func deviceState(_ mp: URL) -> DeviceState {
        var st = stat(), parent = stat()
        guard lstat(mp.path, &st) == 0 else { return errno == ENOENT ? .absent : .unreadable(String(cString: strerror(errno))) }
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return .link
        case S_IFDIR: break
        default: return .notAFolder
        }
        guard lstat(mp.deletingLastPathComponent().path, &parent) == 0 else { return .unreadable(String(cString: strerror(errno))) }
        return st.st_dev != parent.st_dev ? .mounted : .folder
    }

    /// Why the drive's mount point may hold a tape now; nil only when every sign says nothing is
    /// mounted: statfs (an LTFS mount there), the mount root's device (not its parent's, as
    /// `verifyMountQuickly` checks), a mount root that cannot be read, and the process list (an ltfs
    /// running for that mount point, mounting or still writing its index). The bare mount point is
    /// cleaned, and what is in it reported as on the Mac's disk, only when this is nil.
    func mountSign(_ drive: String) -> String? {
        let mp = mountPoint(drive)
        if state(mp) != nil { return "LTFS is mounted there" }
        switch deviceState(mp) {
        case .mounted: return "a volume is mounted there (its device is not its folder's), though LTFS does not answer statfs"
        case .unreadable(let why): return "the mount point cannot be read (\(why))"
        default: break
        }
        if let b = busyNow(drive), b.mountPoint == mp.path { return "an ltfs (pid \(b.pid)) runs for it" }
        return nil
    }

    /// Mounted by statfs or by its device: `umount` has something to unmount.
    func isMounted(_ mp: URL) -> Bool {
        if state(mp) != nil { return true }
        switch deviceState(mp) {
        case .mounted, .unreadable: return true
        default: return false
        }
    }

    /// For tests: explicit tools and folders.
    init(ltfs: URL?, mkltfs: URL?, config: URL? = nil, mounts: URL, logs: URL) {
        self.ltfs = ltfs; self.mkltfs = mkltfs; self.config = config; self.mounts = mounts; self.logs = logs
        locks = DriveLocks(folder: mounts)
        ejected = EjectedTapes(folder: mounts)
    }

    public init() {
        mounts = Self.mountRoot
        logs = Self.logFolder
        locks = DriveLocks(folder: Self.mountRoot)
        ejected = EjectedTapes(folder: Self.mountRoot, serial: TapePresence.serialIOKit)
        presenceProbe = TapePresence.probeIOKit
        if let own = Self.ownLTFS(), let conf = try? Self.writeConfig(plugins: own.appendingPathComponent("lib/ltfs"), folder: Self.configFolder) {
            ltfs = own.appendingPathComponent("bin/ltfs")
            mkltfs = own.appendingPathComponent("bin/mkltfs")
            config = conf
            return
        }
        // Fixed folders only, never $PATH: the tool that formats and mounts tapes must not depend on the environment.
        func find(_ tool: String) -> URL? {
            for dir in Self.searchPaths {
                let u = URL(fileURLWithPath: dir).appendingPathComponent(tool)
                if FileManager.default.isExecutableFile(atPath: u.path) { return u }
            }
            return nil
        }
        ltfs = find("ltfs")
        mkltfs = find("mkltfs")
        config = nil
    }

    // MARK: AlphaReplica's own LTFS

    /// The folder holding AlphaReplica's own LTFS (`bin/`, `lib/`), in this order:
    /// `$ALPHAREPLICA_LTFS`; inside the app (`Contents/Helpers/LTFS`, next to `Contents/MacOS`);
    /// the repository's `build/ltfs` (`scripts/build-ltfs.sh`, for `swift run`).
    public static func ownLTFS(environment env: [String: String] = ProcessInfo.processInfo.environment,
                               executableURL: URL? = Bundle.main.executableURL) -> URL? {
        func ok(_ root: URL) -> Bool {
            FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("bin/ltfs").path)
                && FileManager.default.fileExists(atPath: root.appendingPathComponent("lib/ltfs/libtape-iokit.so").path)
        }
        if let p = env["ALPHAREPLICA_LTFS"], !p.isEmpty {
            let u = URL(fileURLWithPath: p, isDirectory: true)
            return ok(u) ? u : nil                                    // asked for this one: never another
        }
        guard let exe = executableURL?.resolvingSymlinksInPath() else { return nil }
        let dir = exe.deletingLastPathComponent()
        var candidates = [dir.deletingLastPathComponent().appendingPathComponent("Helpers/LTFS", isDirectory: true)]
        // .build/<config>/AlphaReplica → <repo>/build/ltfs
        var up = dir
        for _ in 0..<4 {
            up = up.deletingLastPathComponent()
            candidates.append(up.appendingPathComponent("build/ltfs", isDirectory: true))
        }
        return candidates.first(where: ok)
    }

    /// Where AlphaReplica keeps its LTFS's configuration.
    public static var configFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/LTFS", isDirectory: true)
    }

    /// LTFS's own `ltfs.conf`, pointing at `plugins` (the reference file with its paths filled in, a
    /// test keeps the two in step). LTFS reads a plugin's path to the end of its line, so spaces are
    /// fine there; it stops an `include` at the first space, and "Application Support" has one, so the
    /// reference file's `include ltfs.conf.local` is left out (it only adds options of your own).
    static func configText(plugins: String) -> String {
        """
        # Written by AlphaReplica for the LTFS it ships; rewritten when the app moves.
        plugin tape iokit \(plugins)/libtape-iokit.so
        plugin tape file \(plugins)/libtape-file.so
        plugin tape itdtimg \(plugins)/libtape-itdtimg.so
        plugin iosched unified \(plugins)/libiosched-unified.so
        plugin iosched fcfs \(plugins)/libiosched-fcfs.so
        plugin kmi flatfile \(plugins)/libkmi-flatfile.so
        plugin kmi simple \(plugins)/libkmi-simple.so
        default tape iokit
        default iosched unified
        default kmi none

        """
    }

    /// Writes `folder/ltfs.conf` when it differs.
    static func writeConfig(plugins: URL, folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let conf = folder.appendingPathComponent("ltfs.conf")
        let text = configText(plugins: plugins.path)
        if (try? String(contentsOf: conf, encoding: .utf8)) != text {
            try Data(text.utf8).write(to: conf, options: .atomic)
        }
        return conf
    }

    /// `ltfs` arguments with the configuration, when there is one.
    func ltfsArguments(_ args: [String]) -> [String] {
        args + (config.map { ["-o", "config_file=\($0.path)"] } ?? [])
    }

    /// `mkltfs` arguments with the configuration first, when there is one.
    func mkltfsArguments(_ args: [String]) -> [String] {
        (config.map { ["--config=\($0.path)"] } ?? []) + args
    }

    public static var macFUSEVersion: String? {
        for p in ["/Library/Filesystems/macfuse.fs", "/Library/Filesystems/osxfuse.fs"] {
            if let b = Bundle(path: p) { return (b.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "installed" }
        }
        return nil
    }
    public static var macFUSEInstalled: Bool { macFUSEVersion != nil }

    /// "2.4.8.2" from `ltfs -V`; for AlphaReplica's own, the release it was built from.
    public var version: String? {
        if config != nil { return Self.ownVersion }
        guard let ltfs, let out = try? run(ltfs, ["-V"], timeout: 15) else { return nil }
        return out.range(of: #"LTFS version ([0-9.]+[0-9])"#, options: .regularExpression)
            .map { String(out[$0]).replacingOccurrences(of: "LTFS version ", with: "") }
    }

    /// Another LTFS process holding a drive (Canister, another AlphaReplica…): read from the process list only.
    /// `tool` is the program's path: `ltfs` (a mount), `mkltfs` (a format) or `ltfsck` (a check).
    public struct Busy: Equatable, Sendable {
        public var pid: Int32; public var owner: String; public var tape: String?; public var mountPoint: String
        public var tool: String = ""
    }

    public static func busy(drive: String, processList: String? = nil) -> Busy? {
        busyDrives(processList: processList)[drive]
    }

    /// Every drive an LTFS tool holds, by device name, read from the process list only: an `ltfs`
    /// mount (`-o devname=`), and an `mkltfs` or `ltfsck` at work (`--device=`, `-d`), whoever runs them.
    public static func busyDrives(processList: String? = nil) -> [String: Busy] {
        let text = processList ?? processListNow()
        var found: [String: Busy] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " "), let pid = Int32(line[..<sp]) else { continue }
            let cmd = String(line[line.index(after: sp)...])
            // AlphaReplica may run Canister's LTFS binaries: tell them apart by the mount point (ltfs)
            // or by the tool's own folder.
            func owner(_ tool: String) -> String {
                cmd.contains("AlphaReplica/Mounts/") || tool.contains("AlphaReplica") || tool.contains("/build/ltfs/") ? "AlphaReplica"
                    : cmd.contains("/canister/") ? "Canister" : "another program"
            }
            // By the program the line runs (argv[0]), never by a substring of the line.
            guard let p = program(of: cmd) else { continue }
            if p.name == "ltfs" {
                guard let drive = ltfsDevice(p.args) else { continue }
                let tape = ltfsOptions(p.args).last { $0.hasPrefix("volname=") }.map { String($0.dropFirst(8)) }
                let mp = p.args.prefix { !$0.hasPrefix("-") }.joined(separator: " ")
                if found[drive] == nil { found[drive] = Busy(pid: pid, owner: owner(p.path), tape: tape, mountPoint: mp, tool: p.path) }
                continue
            }
            if p.name == "mkltfs" || p.name == "ltfsck", let drive = Self.deviceArgument(of: p.name, p.args), found[drive] == nil {
                let tape = p.args.first { $0.hasPrefix("--volume-name=") }.map { String($0.dropFirst(14)) }
                found[drive] = Busy(pid: pid, owner: owner(p.path), tape: tape, mountPoint: "", tool: p.path)
            }
        }
        return found
    }

    /// `ps -axww -o pid=,command=` now ("" when it cannot run).
    static func processListNow() -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axww", "-o", "pid=,command="]
        let out = Pipe(); p.standardOutput = out
        guard (try? p.run()) != nil else { return "" }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text
    }

    /// A process-list line read as a program and its arguments (`program(of:)`).
    struct ProgramLine: Equatable {
        var path: String
        var args: [String]
        /// argv[0]'s last path component.
        var name: String { (path as NSString).lastPathComponent }
    }

    /// A regular file this user may run (a folder is not a program).
    static func isExecutableFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }

    static let tapeToolNames: Set<String> = ["ltfs", "mkltfs", "ltfsck", "itdt", "tapeutil", "hpe_ltt", "hp_ltt", "ltt_cli", "xtalk"]

    /// The program a process-list line runs and its arguments: argv[0] (a path may hold spaces, as
    /// `ps` joins the arguments with spaces: the shortest run of words that is an executable file
    /// on this Mac, else the shortest that ends in a known tape tool's name, never running over a
    /// word that starts with "/" or "-"), then a wrapper (`sudo`, `env`, `nice`, `nohup`,
    /// `caffeinate`, `arch`, `time`) is looked through. Never a substring of the whole line: a file
    /// in a folder named `ltfs`, opened by an editor or searched by grep, is not LTFS.
    static func program(of cmd: String, isExecutable: (String) -> Bool = isExecutableFile) -> ProgramLine? {
        let words = cmd.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }
        var k = 0
        if words[0].hasPrefix("/") {
            // How far argv[0] may run: up to a word that is surely a new argument.
            var last = 0
            while last + 1 < words.count, !words[last + 1].hasPrefix("/"), !words[last + 1].hasPrefix("-") { last += 1 }
            let candidates = (0...last).map { words[0...$0].joined(separator: " ") }
            if let hit = candidates.firstIndex(where: isExecutable) { k = hit }
            else if let hit = candidates.firstIndex(where: { tapeToolNames.contains(($0 as NSString).lastPathComponent.lowercased()) }) { k = hit }
        }
        let line = ProgramLine(path: words[0...k].joined(separator: " "), args: Array(words[(k + 1)...]))
        // A wrapper: what it runs is the program.
        let withValue: [String: Set<String>] = ["sudo": ["-u", "-g", "-p", "-C", "-D", "-r", "-t", "-U", "-T", "-h"], "nice": ["-n"],
                                                "caffeinate": ["-t", "-w"], "env": ["-u", "-S", "-P"], "nohup": [], "arch": [], "time": []]
        guard let skip = withValue[line.name] else { return line }
        var i = 0
        while i < line.args.count {
            let w = line.args[i]
            if w == "--" { i += 1; break }
            if w.hasPrefix("-") { i += skip.contains(w) ? 2 : 1; continue }
            if line.name == "env", w.contains("=") { i += 1; continue }
            break
        }
        guard i < line.args.count else { return line }
        return program(of: line.args[i...].joined(separator: " "), isExecutable: isExecutable) ?? line
    }

    /// An LTFS command line that opens no drive at all: a help or a version.
    static func ltfsOpensNothing(_ args: [String]) -> Bool {
        args.contains { ["-h", "--help", "-V", "--version"].contains($0) } && !ltfsOptions(args).contains("device_list")
    }

    /// The `-o` options of an ltfs command line (`-o a,b`, `-oa`), one by one.
    static func ltfsOptions(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let w = args[i]
            if w == "-o", i + 1 < args.count { out += args[i + 1].split(separator: ",").map(String.init); i += 2; continue }
            if w.hasPrefix("-o"), w.count > 2 { out += w.dropFirst(2).split(separator: ",").map(String.init) }
            i += 1
        }
        return out
    }

    /// The drive an ltfs command line names (`-o devname=N`), nil when it names none.
    static func ltfsDevice(_ args: [String]) -> String? {
        ltfsOptions(args).last { $0.hasPrefix("devname=") }.map { String($0.dropFirst(8)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Tape tools that may open any drive, whichever it is: IBM ITDT (`itdt`, which scans every
    /// drive and flashes firmware), IBM `tapeutil`, Quantum xTalk, HPE L&TT, and an LTFS tool whose
    /// drive is not on its command line (`ltfs -o device_list`, which LTFS runs to list the drives,
    /// opens every one; an ltfs or ltfsck taking its drive from its configuration; not a help or a
    /// version). While one runs no drive is probed, looked at, mounted or ejected: SCSITaskLib
    /// opens a drive exclusively, so two openers make one of them fail (a firmware update among them).
    /// Read from the process list only, by the program each line runs (`program(of:)`), never by a
    /// substring of the line. `tool` is the program's path, `owner` its name.
    public static func tapeTools(processList: String? = nil) -> [Busy] {
        let text = processList ?? processListNow()
        var found: [Busy] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " "), let pid = Int32(line[..<sp]) else { continue }
            guard let p = program(of: String(line[line.index(after: sp)...])) else { continue }
            func add(_ owner: String) { found.append(Busy(pid: pid, owner: owner, tape: nil, mountPoint: "", tool: p.path)) }
            let name = p.name.lowercased()
            switch name {
            case "itdt": add("ITDT")
            case "tapeutil": add("tapeutil")
            case "hpe_ltt", "hp_ltt", "ltt_cli": add("HPE L&TT")
            case "java" where p.args.contains(where: { ($0 as NSString).lastPathComponent.lowercased().contains("xtalk") }): add("Quantum xTalk")
            case _ where name.contains("xtalk"): add("Quantum xTalk")
            case "ltfs":
                let options = ltfsOptions(p.args)
                if options.contains("device_list") || (ltfsDevice(p.args) == nil && !ltfsOpensNothing(p.args)) { add("an LTFS tool listing the drives") }
            case "mkltfs", "ltfsck":
                if deviceArgument(of: name, p.args) == nil && !p.args.contains(where: { ["-h", "--help", "-V", "--version"].contains($0) }) {
                    add("an LTFS tool with no drive named")
                }
            default: break
            }
        }
        return found
    }

    /// The drive an `mkltfs` or `ltfsck` command line works on, parsed as their getopt_long does
    /// (LTFS 2.4's `src/utils/mkltfs.c` and `ltfsck.c`):
    /// - mkltfs names it with `-d`/`--device` (`--device=2`, `--device 2`, `-d 2`, `-d2`, `-fd 3`, `-fd3`);
    /// - ltfsck takes it as its first operand (`ltfsck 1`, `ltfsck -f 0`, `ltfsck -g 3 1`), after the
    ///   words its `-o` flags count (it reads `argv[optind + number of -o]`); ltfsck has no `-d`.
    /// The process list splits arguments at spaces, so a word with a "/" (the rest of a path such as
    /// `--config=…/Application Support/…`) is never taken as a device: macOS's drives are numbers.
    static func deviceArgument(of tool: String, _ args: [String]) -> String? {
        let mk = tool == "mkltfs"
        let shortWithValue: Set<Character> = mk ? ["i", "e", "d", "b", "s", "n", "r"] : ["i", "e", "g", "v"]
        let longWithValue: Set<String> = mk ? ["config", "backend", "device", "blocksize", "tape-serial", "volume-name", "rules", "kmi-backend"]
                                            : ["config", "backend", "generation", "traverse", "kmi-backend"]
        var device: String?
        var operands: [String] = []
        var oFlags = 0
        var i = 0
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            let w = args[i]
            if w == "--" { operands += args[(i + 1)...]; break }
            if w.hasPrefix("--") {
                let body = w.dropFirst(2)
                let name = String(body.split(separator: "=", maxSplits: 1).first ?? "")
                let inline = body.contains("=") ? String(body.split(separator: "=", maxSplits: 1).dropFirst().first ?? "") : nil
                if longWithValue.contains(name) {
                    let v = inline ?? next()
                    if mk && name == "device" { device = v }
                }
            } else if w.hasPrefix("-"), w.count > 1 {
                let chars = Array(w.dropFirst())
                for (k, c) in chars.enumerated() {
                    if c == "o" { oFlags += 1; continue }
                    if shortWithValue.contains(c) {
                        let rest = String(chars[(k + 1)...])
                        let v = rest.isEmpty ? next() : rest
                        if mk && c == "d" { device = v }
                        break
                    }
                }
            } else {
                operands.append(w)
            }
            i += 1
        }
        if mk { return device.flatMap { $0.isEmpty ? nil : $0 } }
        let candidates = operands.filter { !$0.contains("/") }
        return candidates.count > oFlags ? candidates[oFlags] : nil
    }

    /// Who an ltfs mount belongs to, from its parent process: ltfs runs with `-f` (in the foreground),
    /// so it stays the child of the AlphaReplica process that started it, and becomes launchd's
    /// (parent 1) when that process is gone.
    enum MountOwner: Equatable {
        /// Started by this process (by a driver that no longer holds it), or by an AlphaReplica that
        /// crashed or quit: a leftover, which this driver may read and unmount once it holds the drive.
        case leftover
        /// Another living process started it: never touched.
        case otherProcess(Int32)
        /// No ltfs process found for the mount: left as it is.
        case unknown
    }

    static func mountOwner(ltfsPID: Int32?, parent: Int32?, me: Int32 = getpid()) -> MountOwner {
        guard ltfsPID != nil, let parent else { return .unknown }
        return parent == me || parent == 1 ? .leftover : .otherProcess(parent)
    }

    /// The parent of `pid` (sysctl), nil when there is no such process.
    static func parentPID(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// The owner of the ltfs mounted on this driver's mount point for `drive`.
    func ownerOfMount(_ drive: String) -> (owner: MountOwner, pid: Int32?) {
        let b = busyNow(drive)
        let pid = b.flatMap { $0.mountPoint == mountPoint(drive).path ? $0.pid : nil }
        return (Self.mountOwner(ltfsPID: pid, parent: pid.flatMap(parentOf ?? Self.parentPID)), pid)
    }

    /// Another program's LTFS tool on the drive (an ltfs not on this driver's mount point, an mkltfs
    /// or ltfsck this driver did not start), a tape tool that may open any drive (`tapeTools`: ITDT…),
    /// else another AlphaReplica process holding the drive's lock. The drive itself is not opened.
    public func holder(of drive: String) -> DriveHolder? {
        let ps = processList?() ?? Self.processListNow()
        if let b = Self.busyDrives(processList: ps)[drive], !isOurs(b, drive: drive) {
            return DriveHolder(owner: b.owner, pid: b.pid, tape: b.tape, mountPoint: b.mountPoint.isEmpty ? nil : b.mountPoint)
        }
        // A tool that may open any drive holds them all while it runs.
        if let t = Self.tapeTools(processList: ps).first { return DriveHolder(owner: t.owner, pid: t.pid) }
        return locks.holder(drive)
    }

    /// This driver's own ltfs mount, or its own mkltfs while it holds the drive.
    func isOurs(_ b: Busy, drive: String) -> Bool {
        if !b.mountPoint.isEmpty { return b.mountPoint == mountPoint(drive).path }
        return locks.isClaimed(drive) && b.tool == mkltfs?.path
    }

    /// TEST UNIT READY (`presenceProbe`). Nothing is sent while a tape tool runs that may open any
    /// drive (ITDT, a firmware tool, an LTFS tool listing the drives: `tapeTools`), while another
    /// program's LTFS tool holds this drive or is starting on it, or while this driver claims the
    /// drive (a session, a look, a job that took over a browse mount): the answer is then « not
    /// ready », with why (a tape mounted on this driver's mount point is « loaded »). The drive's
    /// lock is taken exclusively for the probe, checked and taken in one step, so neither another
    /// AlphaReplica process nor a session of this one starts on the drive while the probe has it
    /// open. Each probe sent is written to the drive's probe log (`probeLog`). A drive found empty
    /// or loaded forgets the tape ejected there. nil only without a probe (`presenceProbe` nil).
    public func presence(of drive: String) -> TapePresence? { probe(drive: drive)?.presence }

    public func probe(drive: String) -> TapeProbeAnswer? {
        guard let probe = presenceProbe else { return nil }
        let ps = processList?() ?? Self.processListNow()
        if let tool = Self.tapeTools(processList: ps).first {
            return logged(.notSent(drive, "\(tool.owner) (pid \(tool.pid)) may be opening the drives"))
        }
        if let b = Self.busyDrives(processList: ps)[drive], !isOurs(b, drive: drive) {
            return logged(.notSent(drive, "in use by \(b.owner)\(b.tape.map { " (\($0))" } ?? "")"))
        }
        if mountSign(drive) != nil {
            ejected.forget(drive)
            var a = TapeProbeAnswer.notSent(drive, "mounted by this AlphaReplica", presence: .loaded)
            a.mountedHere = true
            return a
        }
        let exclusive: ExclusiveClaim
        do { exclusive = try locks.claimExclusively(drive) } catch is DriveLocks.HeldHere {
            var a = TapeProbeAnswer.notSent(drive, "in use by this AlphaReplica")
            a.heldHere = true
            return a
        } catch {
            return logged(.notSent(drive, "\(error)".trimmingCharacters(in: CharacterSet(charactersIn: "."))))
        }
        defer { locks.release(exclusive) }
        let a = probe(drive)
        if a.presence == .empty || a.presence == .loaded { ejected.forget(drive) }
        if a.presence == .empty || a.presence == .inMouth { stateLock.lock(); unmountedLoaded[drive] = nil; stateLock.unlock() }
        return logged(a)
    }

    /// Step 0's check that the probe cannot open a drive an ltfs holds (SPEC § 3.8): the probe sent
    /// to a drive **AlphaReplica itself** has mounted **read-only** (its own mount point, its own
    /// ltfs) that **nothing else of AlphaReplica uses** — never a mount open for writing, never one
    /// a session, a look or a job holds, never another program's, never while a tape tool runs.
    /// It is sent under an exclusive claim, checked and taken in one step, so no session starts on
    /// the drive meanwhile: over the mount's own claim when this driver made the mount (and holds
    /// nothing else there), else the drive's lock itself (refused while any AlphaReplica process
    /// holds it — the app's own mount included). `mountFirst` (`replica tape probe --raw`): with
    /// nothing mounted, the cartridge is asked first (TEST UNIT READY: only a loaded one, never one in
    /// the drive's mouth), mounted read-only under that claim, probed, and unmounted. Expected
    /// « cannot open », nothing reaching the drive. Not used by the app.
    public func probeOwnMount(drive: String, mountFirst: Bool = false) -> TapeProbeAnswer? {
        guard let probe = presenceProbe else { return nil }
        let ps = processList?() ?? Self.processListNow()
        if let tool = Self.tapeTools(processList: ps).first { return logged(.notSent(drive, "\(tool.owner) (pid \(tool.pid)) runs")) }
        if let b = Self.busyDrives(processList: ps)[drive], b.mountPoint != mountPoint(drive).path || b.owner != "AlphaReplica" {
            return .notSent(drive, "--raw never goes to a drive another program holds (\(b.owner))")
        }
        stateLock.lock(); let held = mountHeld.contains(drive); stateLock.unlock()
        let exclusive: ExclusiveClaim
        do { exclusive = held ? try locks.claimExclusivelyOverOnlyClaim(drive) : try locks.claimExclusively(drive) }
        catch is DriveLocks.HeldHere {
            return .notSent(drive, "--raw: drive \(drive) is in use by this AlphaReplica (a session, a look or a job), not only mounted read-only")
        } catch {
            return .notSent(drive, "--raw needs the drive to itself: \("\(error)".trimmingCharacters(in: CharacterSet(charactersIn: "."))) (unmount it there first)")
        }
        defer { locks.release(exclusive) }
        var mountedHere = false
        if state(mountPoint(drive)) == nil {
            guard mountFirst, !held else {
                return .notSent(drive, "--raw is only for a drive AlphaReplica itself has mounted read-only")
            }
            // Asked first: a cartridge in the drive's mouth is never loaded, not even for this.
            let first = logged(probe(drive))
            guard first.presence == .loaded else {
                return .notSent(drive, "--raw mounts only a loaded cartridge; the drive answered: \(first.stateWords)")
            }
            do { _ = try mount(drive: drive, readOnly: true); mountedHere = true }
            catch { return .notSent(drive, "--raw could not mount it read-only: \(error)") }
        }
        defer { if mountedHere { try? unmount(drive: drive) } }
        let now = Self.busyDrives(processList: processList?() ?? Self.processListNow())[drive]
        guard let b = now, b.mountPoint == mountPoint(drive).path, b.owner == "AlphaReplica" else {
            return .notSent(drive, "--raw is only for a drive AlphaReplica itself has mounted read-only")
        }
        guard state(mountPoint(drive)) == true else {
            return .notSent(drive, "--raw never goes to a mount open for writing")
        }
        return logged(probe(drive))
    }

    /// The drive's probe log: one line per probe sent (drive, rc, status, sense, state, ms), and a
    /// line when the probe is held back for a new reason. Beside the drive's ltfs log, which every
    /// mount starts afresh; kept under a megabyte (the older half dropped, at a line's end, under the
    /// same lock as the appends: `appendTrimmed`).
    func probeLog(_ drive: String) -> URL {
        logs.appendingPathComponent("probe-drive\(drive.filter { $0.isLetter || $0.isNumber }).log")
    }
    private var lastNotSent: [String: String] = [:]
    private func logged(_ a: TapeProbeAnswer) -> TapeProbeAnswer {
        if case .notSent(let why) = a.outcome {
            stateLock.lock(); let same = lastNotSent[a.drive] == why; lastNotSent[a.drive] = why; stateLock.unlock()
            if same { return a }
        } else {
            stateLock.lock(); lastNotSent[a.drive] = nil; stateLock.unlock()
        }
        let line = "\(ISO8601DateFormatter().string(from: Date())) pid \(getpid()) \(a.line)\n"
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        Self.appendTrimmed(line, to: probeLog(a.drive))
        return a
    }

    /// Appends `line` to a log shared by the app and `replica`, and keeps it under `limit`: every
    /// append and every trim holds the file's own `flock`, so no process appends while another trims
    /// (a line is never lost), and the trim keeps whole lines (the newest `keep` bytes, cut after a
    /// line's end). Trimmed in place (truncated, rewritten): never replaced by another file, which an
    /// appender holding the old one open would write into unseen.
    static func appendTrimmed(_ line: String, to url: URL, limit: Int = 1 << 20, keep: Int = 512 << 10) {
        let fd = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
        defer { flock(fd, LOCK_UN) }
        var st = stat()
        if fstat(fd, &st) == 0, Int(st.st_size) > limit {
            let size = Int(st.st_size)
            var tail = [UInt8](repeating: 0, count: min(keep, size))
            let n = pread(fd, &tail, tail.count, off_t(size - tail.count))
            if n == tail.count {
                // From the first whole line on.
                let start = tail.firstIndex(of: 0x0A).map { $0 + 1 } ?? tail.count
                let kept = tail[start...]
                if ftruncate(fd, 0) == 0 { _ = kept.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
            }
        }
        _ = line.withCString { write(fd, $0, strlen($0)) }
    }

    let ejected: EjectedTapes
    public func ejectedTape(in drive: String) -> EjectedTapes.Entry? { ejected.entry(drive) }
    public func forgetEjected(in drive: String) { ejected.forget(drive) }
    public var ejectedRecordProblem: String? { ejected.problem }

    public func claim(drive: String) throws { try locks.claim(drive) }
    public func claimExclusively(drive: String) throws -> ExclusiveClaim { try locks.claimExclusively(drive) }
    public func releaseExclusive(_ claim: ExclusiveClaim) { locks.release(claim) }
    public func release(drive: String) { locks.release(drive) }

    /// LTFS, mkltfs, macFUSE, then every drive: one another program holds is only named (from the
    /// process list); the drives are listed by LTFS only when no ltfs process holds any of them.
    public func preflight() -> [PreflightCheck] {
        var c: [PreflightCheck] = []
        if let ltfs {
            let v = version
            let origin = config != nil ? " (AlphaReplica's own)" : ltfs.path.hasPrefix("/usr/local/canister/") ? " (installed by Canister)" : ""
            c.append(PreflightCheck(title: "LTFS \(v ?? "")", state: .ok, detail: ltfs.path + origin))
        } else {
            c.append(PreflightCheck(title: "LTFS", state: .failed,
                                    detail: "Not found. AlphaReplica ships its own LTFS for Apple-silicon Macs; on this Mac, install the LTFS from your drive's vendor (or Canister's)."))
        }
        c.append(PreflightCheck(title: "mkltfs", state: mkltfs == nil ? .warning : .ok, detail: mkltfs?.path ?? "Needed only to format new tapes."))
        c.append(PreflightCheck(title: "macFUSE \(Self.macFUSEVersion ?? "")", state: Self.macFUSEInstalled ? .ok : .failed,
                                detail: Self.macFUSEInstalled ? "installed" : "LTFS mounts through macFUSE; it is not installed (macfuse.github.io)."))
        let busy = Self.busyDrives(processList: processList?())
        for (id, b) in busy.sorted(by: { $0.key < $1.key }) {
            let ours = isOurs(b, drive: id)
            c.append(PreflightCheck(title: "Drive \(id)", state: ours ? .ok : .warning,
                                    detail: ours ? "Mounted by AlphaReplica\(b.tape.map { ": \($0)" } ?? "")."
                                                 : "In use by \(b.owner)\(b.tape.map { ": \($0) is mounted" } ?? ""). AlphaReplica leaves it alone until it is unmounted."))
        }
        if ltfs != nil, let why = listingHeldBack() {
            // The drives held are named above; a tape tool or a lock is said here.
            if busy.isEmpty { c.append(PreflightCheck(title: "Drives", state: .warning, detail: why)) }
        } else if busy.isEmpty && ltfs != nil {
            let d = (try? drives()) ?? []
            c.append(PreflightCheck(title: "Drives", state: d.isEmpty ? .warning : .ok,
                                    detail: d.isEmpty ? "No tape drive answered. Check the SAS/Thunderbolt adapter and power."
                                                      : d.map { "\($0.model) (\($0.id))" + (locks.holder($0.id).map { ", in use by \($0.owner)" } ?? "") }.joined(separator: ", ")))
        }
        c.append(PreflightCheck(title: "Firmware", state: .ok,
                                detail: "Drive firmware updates: use Canister's LTO maintenance or the vendor tool (HPE L&TT, IBM ITDT) for now."))
        return c
    }

    @discardableResult
    func run(_ tool: URL?, _ args: [String], timeout: TimeInterval = 600, anyStatus: Bool = false) throws -> String {
        guard let tool else { throw TapeError("LTFS tools are not installed.") }
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        // Read while the tool runs: ltfs and mkltfs print far more than a pipe holds, and a full
        // pipe blocks them forever.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let reader = out.fileHandleForReading
        DispatchQueue.global().async { box.data = reader.readDataToEndOfFile(); done.signal() }
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate(); throw TapeError("\(tool.lastPathComponent) did not answer within \(Int(timeout)) s") }
        // A child the tool left behind may keep the pipe open: do not wait for it.
        let text = done.wait(timeout: .now() + 5) == .success ? String(decoding: box.data, as: UTF8.self) : ""
        guard p.terminationStatus == 0 || anyStatus else {
            throw TapeError("\(tool.lastPathComponent) \(args.joined(separator: " ")) failed (\(p.terminationStatus)): \(Self.errorSummary(text))")
        }
        return text
    }

    /// ltfs's error lines ("LTFS17168E …"), else the end of its output.
    static func errorSummary(_ text: String) -> String {
        let errors = text.split(separator: "\n").filter { $0.range(of: #"LTFS[0-9]+E "#, options: .regularExpression) != nil }
        if !errors.isEmpty { return errors.suffix(3).joined(separator: " · ") }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
    }

    /// `ltfs -o device_list` prints one line per drive: "Device Name = 0, Vender ID = IBM, Product ID = ULTRIUM-HH8, Serial Number = …".
    /// LTFS 2.4.8 exits with 1 even when it lists drives (archive Mac, 2026-12-04): the lines decide.
    /// It opens every drive: refused (`listingHeldBack`, said in the error) while anything uses one.
    public func drives() throws -> [TapeDrive] {
        if let why = listingHeldBack() { throw TapeError(why) }
        return Self.parseDeviceList(try run(ltfs, ltfsArguments(["-o", "device_list"]), timeout: 60, anyStatus: true))
    }

    /// Why the drives are not listed now (`ltfs -o device_list` opens every drive, so it would
    /// disturb whoever uses one, or fail): a tape tool runs (ITDT flashing firmware…), an LTFS tool
    /// holds a drive (anybody's mount, format or check), or a drive's lock is held (a session, a
    /// look, a probe or a firmware update, of this AlphaReplica or another). nil: they may be listed.
    public func listingHeldBack() -> String? {
        let ps = processList?() ?? Self.processListNow()
        let tail = ": LTFS opens every drive to list them, so the list waits."
        if let t = Self.tapeTools(processList: ps).first { return "The drives are not listed while \(t.owner) (pid \(t.pid)) runs\(tail)" }
        if let (id, b) = Self.busyDrives(processList: ps).min(by: { $0.key < $1.key }) {
            return "The drives are not listed while drive \(id) is in use by \(b.owner)\(b.tape.map { " (\($0))" } ?? "")\(tail)"
        }
        if let (id, h) = locks.anyHeld() { return "The drives are not listed while drive \(id) is in use by \(h.owner)\(tail)" }
        return nil
    }

    static func parseDeviceList(_ text: String) -> [TapeDrive] {
        text.split(separator: "\n").compactMap { line in
            guard line.contains("Device Name") else { return nil }
            var f: [String: String] = [:]
            for part in line.split(separator: ",") {
                let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { f[kv[0].components(separatedBy: " ").suffix(2).joined(separator: " ")] = kv[1] }
            }
            guard let id = f["Device Name"] ?? f.first(where: { $0.key.hasSuffix("Name") })?.value else { return nil }
            return TapeDrive(id: id, model: [f["Vender ID"] ?? f["Vendor ID"], f["Product ID"]].compactMap { $0 }.joined(separator: " "),
                             serial: f["Serial Number"] ?? "")
        }
    }

    func mountPoint(_ drive: String) -> URL {
        mounts.appendingPathComponent("LTFS_\(drive.filter { $0.isLetter || $0.isNumber })", isDirectory: true)
    }

    func refuseIfBusy(_ drive: String) throws {
        guard ltfs != nil else { throw TapeError("LTFS is not installed on this Mac.") }
        let ps = processList?() ?? Self.processListNow()
        if let t = Self.tapeTools(processList: ps).first {
            throw TapeError("Drive \(drive) is left alone while \(t.owner) (pid \(t.pid)) runs: it may open any drive.")
        }
        if let b = Self.busyDrives(processList: ps)[drive], !isOurs(b, drive: drive) {
            throw TapeError("Drive \(drive) is in use by \(b.owner)\(b.tape.map { " (\($0) mounted)" } ?? ""). Unmount it there first.")
        }
    }

    /// Mounts the tape read-only to read its name, volume UUID and free space (unless it is already
    /// mounted here), then leaves it as it found it.
    /// nil: a blank tape (never partitioned, or wiped). An empty drive throws "No tape in drive …".
    public func tapeInfo(in drive: String) throws -> TapeInfo? {
        try refuseIfBusy(drive)
        try claim(drive: drive)
        defer { release(drive: drive) }
        // Already mounted here: by this driver, read as it is, writable or not, and left mounted; left
        // by an AlphaReplica that is gone (or by a driver of this process that let it go), read and
        // unmounted, as this driver now holds the drive; started by another living process, not touched.
        let wasMounted = state(mountPoint(drive)) != nil
        stateLock.lock(); let heldHere = mountHeld.contains(drive); stateLock.unlock()
        var leftover = false
        if wasMounted && !heldHere {
            let (owner, pid) = ownerOfMount(drive)
            switch owner {
            case .leftover: leftover = true
            case .otherProcess(let parent):
                throw TapeError("Drive \(drive) is mounted by an ltfs (pid \(pid ?? 0)) that another process (pid \(parent)) started: AlphaReplica leaves it alone.")
            case .unknown: break
            }
        }
        let mp: URL
        if wasMounted { mp = mountPoint(drive) } else { do { mp = try mount(drive: drive, readOnly: true) } catch let e as TapeError {
            if e.description.contains(Self.notPartitioned) { return nil }
            if e.description.contains(Self.noMedium) { throw TapeError.noTape(drive) }
            throw e
        } }
        var info: TapeInfo?
        if let name = Self.volumeName(mp) {
            var s = statfs()
            let space = statfs(mp.path, &s) == 0 ? (free: UInt64(s.f_bavail) * UInt64(s.f_bsize), total: UInt64(s.f_blocks) * UInt64(s.f_bsize)) : nil
            info = TapeInfo(name: name, volumeUUID: Self.attribute(mp, "ltfs.volumeUUID"), free: space?.free, total: space?.total)
        }
        if !wasMounted || leftover {
            let done = (try? unmount(drive: drive)) != nil
            if leftover && done { info?.unmountedLeftover = true }
        }
        return info
    }

    /// LTFS 2.4 messages: "Cannot read volume: medium is not partitioned" (a blank tape), "No medium present".
    static let notPartitioned = "LTFS17168E", noMedium = "LTFS12016E"

    /// Why LTFS made a mount read-only, from its messages (`messages/bin_ltfs` and `libltfs` of LTFS
    /// 2.4): nil when they do not say.
    static func readOnlyReason(log: String) -> String? {
        if log.contains("14019I") { return "the cartridge is write-protected (its tab is set)" }
        if log.contains("14071I") || log.contains("14073I") || log.contains("14074I") || log.contains("12064E") {
            return "the tape is full (LTFS has no room left to write on it)"
        }
        if log.contains("14078I") { return "this drive only reads this cartridge (its generation is too old to write here)" }
        if log.contains("14072I") { return "LTFS mounted an earlier generation of the index (rollback), read-only" }
        if log.contains("12045E") || log.contains("12047E") { return "a write to the tape failed and LTFS went read-only (\(errorSummary(log)))" }
        return nil
    }

    /// The drive's mount point while nothing is mounted there. Nothing is looked at, cleaned or
    /// reported while any sign says a tape may still be mounted (`mountSign`): what is in the folder
    /// is then the tape's, not the Mac's disk's.
    public func bareMountPointProblem(drive: String) -> String? {
        guard mountSign(drive) == nil else { return nil }
        return Self.clearBareMountPoint(mountPoint(drive))
    }

    /// A bare mount point (nothing mounted) should be empty. AlphaReplica's own leftovers — empty
    /// folders, empty `.replica-partial` files (a write that stopped at its first byte) and Finder's
    /// `.DS_Store` — are removed; anything else is data written to the Mac's disk after a tape went
    /// away, or somebody's files: never deleted, described (nil when the folder is empty or absent).
    static func clearBareMountPoint(_ mp: URL) -> String? {
        let fm = FileManager.default
        // lstat: a link in the mount point's place is never followed (it may lead to anybody's files).
        var top = stat()
        guard lstat(mp.path, &top) == 0 else { return nil }
        switch top.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: return "\(mp.path) is a symbolic link, not a folder: AlphaReplica neither follows it nor mounts anything there until it is replaced by an empty folder. Nothing was deleted."
        default: return "\(mp.path) is a file, not a folder: AlphaReplica mounts nothing there until it is moved away."
        }
        var own: [(path: String, isDir: Bool)] = []
        var other: [String] = []
        var otherBytes: UInt64 = 0
        var stack = [""]
        while let rel = stack.popLast() {
            let dir = rel.isEmpty ? mp.path : mp.path + "/" + rel
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { other.append(rel.isEmpty ? "." : rel); continue }
            for n in names {
                let r = rel.isEmpty ? n : rel + "/" + n
                var st = stat()
                guard lstat(mp.path + "/" + r, &st) == 0 else { other.append(r); continue }
                switch st.st_mode & S_IFMT {
                case S_IFDIR: own.append((r, true)); stack.append(r)
                case S_IFREG where (n.hasSuffix(".replica-partial") && st.st_size == 0) || n == ".DS_Store": own.append((r, false))
                default: other.append(r); otherBytes += UInt64(max(0, st.st_size))
                }
            }
        }
        if other.isEmpty {
            // Deepest first: files, then their folders.
            for item in own.sorted(by: { $0.path.count > $1.path.count }) {
                let p = mp.path + "/" + item.path
                if (item.isDir ? rmdir(p) : unlink(p)) != 0 {
                    return "\(mp.path) holds \(item.path), which could not be removed (\(String(cString: strerror(errno)))): AlphaReplica mounts nothing there until the folder is empty."
                }
            }
            return nil
        }
        let shown = other.sorted().prefix(5).joined(separator: ", ")
        return "\(mp.path) holds \(other.count) item\(other.count == 1 ? "" : "s") (\(ByteCount.format(otherBytes))) on the Mac's own disk, not on a tape — written there after a tape went away, or put there by someone: \(shown)\(other.count > 5 ? ", …" : ""). Nothing was deleted. Move them out of that folder (they are not on any tape); AlphaReplica mounts nothing there until it is empty."
    }

    /// LTFS exposes the volume name as an extended attribute on the mount root ("ltfs.volumeName" with LTFS 2.4.8).
    static func volumeName(_ mp: URL) -> String? { attribute(mp, "ltfs.volumeName") }

    /// One of LTFS's volume attributes (`ltfs.volumeName`, `ltfs.volumeUUID`…), under either prefix.
    static func attribute(_ mp: URL, _ name: String) -> String? {
        for key in [name, "user." + name] {
            let n = getxattr(mp.path, key, nil, 0, 0, 0)
            if n > 0 {
                var buf = [UInt8](repeating: 0, count: n)
                getxattr(mp.path, key, &buf, n, 0, 0)
                return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
            }
        }
        return nil
    }

    /// nil when `mp` is not an LTFS mount; otherwise whether it is mounted read-only.
    static func mountState(_ mp: URL) -> Bool? {
        var s = statfs()
        guard statfs(mp.path, &s) == 0 else { return nil }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        guard text(s.f_mntonname) == mp.resolvingSymlinksInPath().path, text(s.f_mntfromname).hasPrefix("ltfs") else { return nil }
        return s.f_flags & UInt32(MNT_RDONLY) != 0
    }

    func logFile(_ drive: String) -> URL {
        logs.appendingPathComponent("ltfs-drive\(drive.filter { $0.isLetter || $0.isNumber }).log")
    }

    /// Formats the loaded tape like Canister does. Without `erase`, mkltfs refuses a tape that already
    /// holds an LTFS volume; with it (the operator typed that volume's name) the volume is destroyed.
    ///
    /// A mount on the drive's mount point is unmounted first only when this driver made it or it is a
    /// leftover (`MountOwner`); one another living process started, or one whose ltfs is not found, is
    /// refused: never pulled from under a session writing to it (the claim alone does not prove that
    /// for a process that takes no lock, as AlphaReplica 0.2.8 and earlier).
    public func format(drive: String, _ format: TapeFormat) throws {
        if let why = format.problems.first { throw TapeError(why) }
        try refuseIfBusy(drive)
        try claim(drive: drive)
        defer { release(drive: drive) }
        try refuseMountNotOurs(drive)
        try unmount(drive: drive)
        guard mkltfs != nil else { throw TapeError("mkltfs is not installed on this Mac.") }
        try run(mkltfs, mkltfsArguments(format.mkltfsArguments(drive: drive)), timeout: 3600)
    }

    /// Before a format: what is on the drive's mount point may be unmounted only when this driver
    /// made it or it is a leftover; an ltfs there that has not mounted yet is never raced.
    func refuseMountNotOurs(_ drive: String) throws {
        let mp = mountPoint(drive)
        stateLock.lock(); let heldHere = mountHeld.contains(drive); stateLock.unlock()
        guard !heldHere else { return }
        let lastResort = "Only if no AlphaReplica is using it any more, unmount it in Terminal as a last resort: umount \"\(mp.path)\""
        guard isMounted(mp) else { return try refuseAnLTFSStillMounting(drive) }
        let (owner, pid) = ownerOfMount(drive)
        switch owner {
        case .leftover: return
        case .otherProcess(let parent):
            throw TapeError("Drive \(drive) is mounted at \(mp.path) by an ltfs (pid \(pid ?? 0)) that another process (pid \(parent)) started, another AlphaReplica session perhaps. Nothing was formatted: wait for it to end. \(lastResort)")
        case .unknown:
            throw TapeError("Drive \(drive) is mounted at \(mp.path) and AlphaReplica cannot tell by whom. Nothing was formatted. \(lastResort)")
        }
    }

    /// An ltfs runs for this drive's mount point but nothing is mounted there: another AlphaReplica
    /// mounting it (one that takes no lock), or an ltfs writing its index on the way out. A second ltfs
    /// or an mkltfs is not started beside it.
    func refuseAnLTFSStillMounting(_ drive: String) throws {
        guard let b = busyNow(drive), b.mountPoint == mountPoint(drive).path else { return }
        throw TapeError("Drive \(drive) is being mounted, or unmounted, by an ltfs (pid \(b.pid)) that this AlphaReplica is not waiting for: try again in a minute.")
    }

    public func mount(drive: String, readOnly: Bool) throws -> URL { try mount(drive: drive, readOnly: readOnly, ejectAtUnmount: false, timeout: 600) }
    public func mount(drive: String, readOnly: Bool, ejectAtUnmount: Bool) throws -> URL {
        try mount(drive: drive, readOnly: readOnly, ejectAtUnmount: ejectAtUnmount, timeout: 600)
    }

    /// Starts `ltfs -f` (it stays running while the tape is mounted) and waits until the mount
    /// point is an LTFS volume, ltfs gives up, or `timeout` passes. A mount already in place is
    /// reused when it fits: a writable one is never handed out read-only — refused while this driver
    /// writes through it, else (left by an earlier run) unmounted and mounted again read-only — and a
    /// read-only one is mounted again for writing. The drive is claimed until `unmount`.
    /// `ejectAtUnmount`: LTFS's `eject` option, the cartridge comes out once unmounted (to confirm on
    /// the archive Mac's drives, SPEC § 3.8 step 0).
    public func mount(drive: String, readOnly: Bool, ejectAtUnmount: Bool, timeout: TimeInterval) throws -> URL {
        try refuseIfBusy(drive)
        stateLock.lock(); let held = mountHeld.contains(drive); stateLock.unlock()
        if held, readOnly, state(mountPoint(drive)) == false {
            throw TapeError("Drive \(drive) is mounted for writing by this AlphaReplica: it is not handed out read-only meanwhile.")
        }
        if !held { try claim(drive: drive) }
        do {
            let mp = try mountClaimed(drive: drive, readOnly: readOnly, eject: ejectAtUnmount, timeout: timeout)
            // Asked for writing, mounted read-only by LTFS: a write-protected or full cartridge, or a
            // generation this drive only reads. Its own reason, from ltfs's messages.
            if !readOnly, state(mp) == true {
                let why = Self.readOnlyReason(log: (try? String(contentsOf: logFile(drive), encoding: .utf8)) ?? "") ?? "LTFS mounted it read-only"
                try? unmountClaimed(drive: drive)
                throw TapeError("The tape in drive \(drive) cannot be written: \(why). Nothing was written.")
            }
            var st = stat()
            stateLock.lock(); mountHeld.insert(drive); if stat(mp.path, &st) == 0 { mountDevices[drive] = st.st_dev }; stateLock.unlock()
            return mp
        } catch {
            if !held { release(drive: drive) }
            throw error
        }
    }

    func mount(drive: String, readOnly: Bool, timeout: TimeInterval) throws -> URL {
        try mount(drive: drive, readOnly: readOnly, ejectAtUnmount: false, timeout: timeout)
    }

    private func mountClaimed(drive: String, readOnly: Bool, eject: Bool, timeout: TimeInterval) throws -> URL {
        let mp = mountPoint(drive)
        if let ro = state(mp) {
            if case .otherProcess(let parent) = ownerOfMount(drive).owner {
                throw TapeError("Drive \(drive) is mounted by an ltfs that another process (pid \(parent)) started: AlphaReplica leaves it alone.")
            }
            if ro == readOnly { return mp }
            // The claim stays as it is: only the mount changes.
            try unmountClaimed(drive: drive)
        }
        guard let ltfs else { throw TapeError("LTFS is not installed on this Mac.") }
        try refuseAnLTFSStillMounting(drive)
        // statfs said nothing is mounted, but the device may (LTFS not answering): never cleaned,
        // never mounted over.
        if isMounted(mp) {
            throw TapeError("Drive \(drive)'s mount point \(mp.path) still holds a mount that LTFS does not answer for: nothing is mounted over it. Unmount it first (or wait for the drive to answer).")
        }
        // macFUSE mounts over a folder that is not empty and hides what it holds: what a write left on
        // the Mac's disk after a tape went away must be seen first.
        if let problem = Self.clearBareMountPoint(mp) { throw TapeError(problem) }
        let fm = FileManager.default
        try fm.createDirectory(at: mp, withIntermediateDirectories: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logFile(drive)
        fm.createFile(atPath: log.path, contents: nil)
        let fh = try FileHandle(forWritingTo: log)
        defer { try? fh.close() }   // ltfs keeps its own copy

        let p = Process()
        p.executableURL = ltfs
        p.arguments = ltfsArguments(Self.mountArguments(mountPoint: mp.path, drive: drive, readOnly: readOnly, eject: eject))
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        stateLock.lock(); startedHere[drive] = eject; unmountedLoaded[drive] = nil; stateLock.unlock()
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // Mounted: the cartridge is loaded, whatever was in the drive's mouth before.
            if state(mp) != nil { ejected.forget(drive); return mp }
            if !p.isRunning {
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                throw TapeError("LTFS could not mount drive \(drive): \(Self.errorSummary(text))")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        p.terminate()
        throw TapeError("LTFS did not mount drive \(drive) within \(Int(timeout)) s (log: \(log.path)).")
    }

    /// Minutes between the indexes LTFS writes by itself while a tape is written.
    /// Each one stops the drive: measured on LTO-8, about half a minute with nothing written. Canister
    /// and LTFS's default write one every 5 minutes — a tenth of the session lost. A session writes
    /// its own index when everything is written (`syncIndex`), so this one only bounds what a power
    /// cut can cost: at most this much writing is redone when the session resumes.
    public static let indexMinutes = 30

    /// Canister's options, with the index written less often; read-only when only the name is needed.
    static func mountArguments(mountPoint: String, drive: String, readOnly: Bool, eject: Bool = false) -> [String] {
        [mountPoint, "-o", "devname=\(drive)", "-o", "sync_type=time@\(indexMinutes)", "-o", "daemon_timeout=600"]
            + (readOnly ? ["-o", "ro"] : []) + (eject ? ["-o", "eject"] : []) + ["-f"]
    }

    /// Asks LTFS to write its index now (its `ltfs.sync` attribute on the volume's root).
    public func syncIndex(drive: String) throws {
        let mp = mountPoint(drive)
        guard state(mp) == false else { throw TapeError("Drive \(drive) is not mounted for writing.") }
        let one = Array("1".utf8)
        guard setxattr(mp.path, "ltfs.sync", one, one.count, 0, 0) == 0 else {
            throw TapeError("LTFS did not write its index: \(String(cString: strerror(errno)))")
        }
    }

    /// Unmounts and waits for ltfs to write its index and exit; the mount's claim on the drive ends.
    /// Refused unless this driver holds the drive: a mount there is then another AlphaReplica
    /// process's, which may be writing.
    public func unmount(drive: String) throws {
        stateLock.lock(); let held = mountHeld.contains(drive); stateLock.unlock()
        guard held || locks.isClaimed(drive) else {
            guard mountSign(drive) != nil else { return }
            throw TapeError("Drive \(drive) is mounted by \(locks.holder(drive)?.owner ?? "another AlphaReplica process"): not unmounted.")
        }
        try unmountClaimed(drive: drive)
        stateLock.lock(); mountDevices[drive] = nil; stateLock.unlock()
        if held {
            stateLock.lock(); mountHeld.remove(drive); stateLock.unlock()
            release(drive: drive)
        }
    }

    /// A mount of this driver given up: it is no longer this driver's (its claim is given back), and
    /// is a leftover the next look reads and unmounts (its ltfs is this process's child).
    func abandonMount(_ drive: String) {
        stateLock.lock()
        let held = mountHeld.remove(drive) != nil
        mountDevices[drive] = nil
        stateLock.unlock()
        if held { release(drive: drive) }
    }

    /// The unmount itself, the claims left as they are. "Mounted" is never decided by statfs alone
    /// (LTFS answers it with drive commands, and fails it while the tape is still mounted when the
    /// drive does not answer): a mount root whose device is not its folder's is unmounted too, and
    /// an ltfs still running for the mount point is waited for. Returns only once nothing is
    /// mounted and no ltfs runs there; otherwise throws, and the caller keeps the drive.
    private func unmountClaimed(drive: String) throws {
        let mp = mountPoint(drive)
        // Every unmount passes here: never another living process's ltfs, whatever claim this driver
        // holds (a job that took a drive over, a look). Started by this process, or left by one that
        // is gone (parent 1): ours to unmount.
        if case .otherProcess(let parent) = ownerOfMount(drive).owner {
            throw TapeError("Drive \(drive) is mounted by an ltfs that another process (pid \(parent)) started: AlphaReplica leaves it alone; nothing was unmounted.")
        }
        if isMounted(mp) {
            let p = Process()
            p.executableURL = umountTool
            p.arguments = [mp.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                throw TapeError("Drive \(drive) could not be unmounted (a file on the tape may still be open).")
            }
        } else if busyNow(drive)?.mountPoint != mp.path {
            stateLock.lock(); startedHere[drive] = nil; stateLock.unlock()
            return
        }
        // ltfs writes its index on the way out, then exits.
        let deadline = Date().addingTimeInterval(ltfsExitTimeout)
        while let b = busyNow(drive), b.mountPoint == mp.path {
            guard Date() < deadline else {
                throw TapeError("Drive \(drive): its ltfs (pid \(b.pid)) still runs \(Int(ltfsExitTimeout)) s after the unmount; AlphaReplica keeps the drive until it exits.")
            }
            Thread.sleep(forTimeInterval: min(0.5, max(0.01, ltfsExitTimeout / 10)))
        }
        if isMounted(mp) { throw TapeError("Drive \(drive) is still mounted at \(mp.path) after the unmount.") }
        // A mount of this driver's without the eject option leaves its cartridge loaded.
        stateLock.lock()
        unmountedLoaded[drive] = startedHere.removeValue(forKey: drive) == false ? Date() : nil
        stateLock.unlock()
    }

    /// The cartridge is known loaded: this driver unmounted its own mount of it (no eject option)
    /// moments ago, and nothing has happened to the drive since as far as it knows.
    func knownLoaded(_ drive: String, now: Date = Date()) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return unmountedLoaded[drive].map { now.timeIntervalSince($0) < Self.loadedMemory } ?? false
    }

    /// The mount point is still an LTFS mount (statfs: mounted there, from `ltfs`), writable when
    /// asked, of the volume named `tape`, and this driver holds the drive.
    public func verifyMount(drive: String, root: URL, tape: String, writable: Bool) throws {
        let mp = mountPoint(drive)
        guard root.standardizedFileURL.path == mp.standardizedFileURL.path else { throw TapeError.mountGone(drive, tape, "\(root.path) is not its mount point") }
        guard locks.isClaimed(drive) else { throw TapeError.mountGone(drive, tape, "this AlphaReplica no longer holds the drive") }
        guard let ro = state(mp) else { throw TapeError.mountGone(drive, tape, "LTFS is not mounted there any more") }
        if writable && ro {
            let why = Self.readOnlyReason(log: (try? String(contentsOf: logFile(drive), encoding: .utf8)) ?? "")
            throw why.map { TapeError("\(tape) in drive \(drive) can no longer be written: \($0); nothing more is written.") }
                ?? TapeError.mountGone(drive, tape, "LTFS mounted it read-only")
        }
        let name = Self.volumeName(mp)
        guard name == tape else { throw TapeError.mountGone(drive, tape, "the volume there is \(name ?? "unnamed")") }
    }

    /// About every second while a session writes: no statfs (LTFS answers it with TEST UNIT READY and
    /// a capacity query to the drive), only a `stat` of the mount root and of its parent — the root is
    /// still the device this driver mounted, not the Mac's own disk — and the volume-name attribute,
    /// which LTFS answers from memory.
    public func verifyMountQuickly(drive: String, root: URL, tape: String) throws {
        let mp = mountPoint(drive)
        guard root.standardizedFileURL.path == mp.standardizedFileURL.path else { throw TapeError.mountGone(drive, tape, "\(root.path) is not its mount point") }
        guard locks.isClaimed(drive) else { throw TapeError.mountGone(drive, tape, "this AlphaReplica no longer holds the drive") }
        var st = stat(), parent = stat()
        guard stat(mp.path, &st) == 0 else { throw TapeError.mountGone(drive, tape, "its mount point cannot be read: \(String(cString: strerror(errno)))") }
        guard stat(mp.deletingLastPathComponent().path, &parent) == 0, st.st_dev != parent.st_dev else {
            throw TapeError.mountGone(drive, tape, "LTFS is not mounted there any more")
        }
        stateLock.lock(); let dev = mountDevices[drive]; stateLock.unlock()
        if let dev, dev != st.st_dev { throw TapeError.mountGone(drive, tape, "another volume is mounted there") }
        let name = Self.volumeName(mp)
        guard name == tape else { throw TapeError.mountGone(drive, tape, "the volume there is \(name ?? "unnamed")") }
    }

    /// LTFS ejects through its `eject` mount option (docs/bridge.md § 7): the tape is mounted
    /// read-only with it, then unmounted, and comes out. Only an idle drive: no mount of anybody's,
    /// no claim of this AlphaReplica's (taken exclusively: nothing of this process slips in), no
    /// other program on it. A blank or non-LTFS tape cannot be mounted, so it is not ejected (the
    /// drive's button does it). With `tape`: unless `identified` (the caller read that name from the
    /// drive seconds ago), the volume is read first (a read-only mount) and only that one is
    /// ejected — two mounts; `identified`, one mount, the name checked on it (a different volume is
    /// still ejected: LTFS's option acts at unmount, so the error says so). Each mount may let LTFS
    /// write an index (§ 10). Not yet tried on the archive Mac's drives (SPEC § 3.8 step 0).
    public var canEjectBlank: Bool { false }
    public func eject(drive: String, tape: String?, identified: Bool) throws {
        try refuseIfBusy(drive)
        stateLock.lock(); let held = mountHeld.contains(drive); stateLock.unlock()
        if held { throw TapeError("Drive \(drive) is mounted: unmount it first (LTFS writes its index), then eject.") }
        let exclusive: ExclusiveClaim
        do { exclusive = try claimExclusively(drive: drive) } catch is DriveLocks.HeldHere { throw TapeError("Drive \(drive) is in use by this AlphaReplica: nothing was ejected.") }
        // The window closes when the eject returns, whatever its unmount did.
        defer { releaseExclusive(exclusive) }
        if let why = mountSign(drive) { throw TapeError("Drive \(drive) is not idle (\(why)): nothing was ejected.") }
        // Ejected already (in the mouth), or empty: a mount would load it only to eject it again.
        // A drive that does not answer may hold a cartridge in its mouth, which the ejecting mount
        // would load: refused, unless this driver unmounted its own mount of the cartridge moments
        // ago (a restore's, or the operator's Mount then Unmount): it is loaded, nothing is pulled in.
        switch presenceProbe.map({ logged($0(drive)) })?.presence {   // under this eject's own claim
        case .inMouth?:
            stateLock.lock(); unmountedLoaded[drive] = nil; stateLock.unlock()
            try TapeEject.alreadyInMouth(drive: drive, tape: tape, remembered: ejected.entry(drive)?.tape); return
        case .empty?:
            stateLock.lock(); unmountedLoaded[drive] = nil; stateLock.unlock()
            throw TapeError.noTape(drive)
        case .notReady(let why)? where !knownLoaded(drive):
            throw TapeError.doesNotAnswer(drive, why)
        default: break
        }
        if let tape, !identified {
            let info = try tapeInfo(in: drive)
            guard let name = info?.name else { throw TapeError("Drive \(drive) holds a blank or non-LTFS tape, not \(tape): LTFS cannot eject it; use the drive's button.") }
            guard name == tape else { throw TapeError("Drive \(drive) holds \(name), not \(tape): nothing was ejected.") }
        }
        let mp: URL
        do { mp = try mount(drive: drive, readOnly: true, ejectAtUnmount: true) } catch let e as TapeError {
            if e.description.contains(Self.notPartitioned) { throw TapeError("Drive \(drive) holds a blank or non-LTFS tape: LTFS cannot eject it; use the drive's button.") }
            if e.description.contains(Self.noMedium) { throw TapeError.noTape(drive) }
            throw e
        }
        let found = Self.volumeName(mp)
        do { try unmount(drive: drive) } catch {
            // The ejecting mount stays. It is let go as a leftover (no longer this driver's mount,
            // its claim given back): the next look at the drive — Check on its card — finds this
            // process's ltfs there, reads it and unmounts it, and the tape comes out then (the
            // mount carries the eject option). Kept, it would hold the drive with nothing to free it.
            abandonMount(drive)
            throw TapeError("Drive \(drive): the tape was mounted to eject it but could not be unmounted (\(error)). Check the drive: AlphaReplica unmounts it then, and the tape comes out.")
        }
        ejected.remember(drive, tape: found)
        if let tape, identified, found != tape {
            throw TapeError("Drive \(drive) held \(found ?? "an unnamed volume"), not \(tape): LTFS ejected it all the same (its eject option acts at unmount).")
        }
    }
}
