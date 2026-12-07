import Foundation
import CTapeProbe

/// What a drive holds, asked without loading anything (SPEC § 3.8, "Looks never load a cartridge").
///
/// An LTO drive that ejects a cartridge leaves it in its mouth, unloaded; LTFS loads such a cartridge
/// back at every mount (`tape_load_tape`: TEST UNIT READY's "initializing command required" counts as
/// loadable, then a SCSI LOAD). So a look that mounts — reading a tape's name — pulls back in a tape
/// the operator, or AlphaReplica, has just ejected. Every automatic look asks this first.
public enum TapePresence: Equatable, Sendable {
    /// No cartridge (TEST UNIT READY: NOT READY, medium not present).
    case empty
    /// A cartridge unloaded and still in the drive's mouth (NOT READY, initializing command
    /// required): ejected, by AlphaReplica or by the drive's button. Only a LOAD brings it back.
    case inMouth
    /// A cartridge loaded and ready.
    case loaded
    /// The drive did not say (becoming ready, a unit attention, in use): asked again later, nothing mounted.
    case notReady(String)

    /// From one TEST UNIT READY: its status and autosense.
    public static func from(good: Bool, senseKey: UInt8, asc: UInt8, ascq: UInt8) -> TapePresence {
        if good { return .loaded }
        let sense = String(format: "sense %X/%02X/%02X", senseKey, asc, ascq)
        switch (senseKey, asc, ascq) {
        case (0x2, 0x3A, _): return .empty
        case (0x2, 0x04, 0x02): return .inMouth
        case (0x2, 0x04, 0x01): return .notReady("the drive is loading the cartridge (\(sense))")
        case (0x6, _, _): return .notReady("the drive reports a change (\(sense))")
        default: return .notReady("the drive is not ready (\(sense))")
        }
    }

    /// TEST UNIT READY to the drive LTFS calls `devname=<drive>` (the N-th tape drive IOKit lists).
    /// nil when it cannot be asked at all (no such device, an id that is not a number, no SCSI task
    /// interface): the caller cannot tell without a mount. Not yet tried on the archive Mac's drives
    /// (SPEC § 3.8 step 0).
    public static func probeIOKit(drive: String) -> TapePresence? {
        guard let n = Int32(drive), n >= 0, String(n) == drive else { return nil }
        var r = replica_probe_result()
        switch replica_tape_probe(n, &r) {
        case Int32(REPLICA_PROBE_OK): return from(good: r.good != 0, senseKey: r.senseKey, asc: r.asc, ascq: r.ascq)
        case Int32(REPLICA_PROBE_BUSY): return .notReady("another program has the drive open")
        case Int32(REPLICA_PROBE_FAILED): return .notReady("the drive did not answer TEST UNIT READY")
        default: return nil
        }
    }
}

public extension TapeError {
    /// The drive's cartridge is ejected, in its mouth: a look that may not load it stops there.
    static func inMouth(_ drive: String) -> TapeError {
        TapeError("The tape in drive \(drive) is ejected, still in the drive's mouth: it is not loaded again unless asked (Reload).")
    }
    var isInMouth: Bool { description.hasPrefix("The tape in drive ") && description.contains("still in the drive's mouth") }
}

/// A look at a drive: what it holds, by its name when a cartridge is loaded.
public enum TapeLook {
    /// The tape in `drive` (nil: blank or not LTFS), as `TapeDriver.tapeInfo`, but a cartridge in
    /// the drive's mouth is loaded only when `mayLoad` — Reload (the card's, `replica tape load`); a
    /// job asking for that very tape goes through `prepareForJob`; Check never loads. The drive is asked first without
    /// loading (`presence`): empty throws `noTape` and in the mouth `inMouth`, both without a mount;
    /// not ready throws without a mount unless `mayLoad`. A driver that cannot ask (`presence` nil)
    /// is looked at as before (a mount), except a drive `knownEjected` (AlphaReplica ejected its
    /// cartridge and nobody acted on the drive since): never looked at then without `mayLoad`.
    public static func info(driver: TapeDriver, drive: String, mayLoad: Bool, knownEjected: Bool = false) throws -> TapeInfo? {
        switch driver.presence(of: drive) {
        case .empty?: throw TapeError.noTape(drive)
        case .inMouth?: if !mayLoad { throw TapeError.inMouth(drive) }
        case .notReady(let why)?: if !mayLoad { throw TapeError("Drive \(drive) did not say what it holds (\(why)); looked at again later.") }
        case .loaded?: break
        case nil: if (knownEjected || driver.ejectedTape(in: drive) != nil) && !mayLoad { throw TapeError.inMouth(drive) }
        }
        return try driver.tapeInfo(in: drive)
    }
}

/// The tapes AlphaReplica ejected, per drive, while their cartridge stays in the drive's mouth: the
/// name it had and when. Kept in a file beside the drive locks, so the app and `replica` share it.
/// Forgotten as soon as the drive answers empty (taken out) or loaded (pushed back in, reloaded).
public final class EjectedTapes {
    public struct Entry: Codable, Equatable, Sendable {
        public var tape: String
        public var at: Date
    }
    let url: URL
    private let lock = NSLock()
    init(folder: URL) { url = folder.appendingPathComponent(".ejected.json") }

    private func read() -> [String: Entry] {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode([String: Entry].self, from: Data(contentsOf: url))) ?? [:]
    }
    private func change(_ f: (inout [String: Entry]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var all = read()
        let before = all
        f(&all)
        guard all != before else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? e.encode(all).write(to: url, options: .atomic)
    }
    public func entry(_ drive: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return read()[drive] }
    public func remember(_ drive: String, tape: String?, at date: Date = Date()) {
        change { $0[drive] = tape.map { Entry(tape: $0, at: date) } }
    }
    public func forget(_ drive: String) { change { $0[drive] = nil } }
}

public extension TapeLook {
    /// Before a job asking for `tape` (nil: a new, blank tape) uses `drive`: a cartridge ejected into
    /// the drive's mouth is loaded again only when it is the tape AlphaReplica ejected there under that
    /// very name (the job then identifies it as always, so another volume is refused). Any other job
    /// is refused without loading it. A cartridge loaded, or a drive empty, changes nothing here.
    static func prepareForJob(driver: TapeDriver, drive: String, tape: String?) throws {
        let presence = driver.presence(of: drive)
        let remembered = driver.ejectedTape(in: drive)?.tape
        let inMouth = presence == .inMouth || (presence == nil && remembered != nil)
        guard inMouth else { return }
        guard let tape, remembered == tape else {
            let what = remembered.map { "\($0), ejected" } ?? "an ejected tape"
            throw TapeError("Drive \(drive) holds \(what) (still in the drive's mouth): it is loaded again only for a job asking for that tape\(tape.map { ", not \($0)" } ?? ""). Take it out and insert \(tape ?? "a blank tape"), or Reload it.")
        }
        // Asked for by name: loaded on purpose by the job's own identification, which checks the name.
        driver.forgetEjected(in: drive)
    }

    /// Reload: a cartridge in the drive's mouth loaded on purpose (the operator's Reload, or
    /// `replica tape load`), then identified. With `tape`, only that volume is accepted: another one
    /// is named in the error (it stays loaded, unused).
    static func reload(driver: TapeDriver, drive: String, tape: String? = nil) throws -> TapeInfo? {
        let info = try info(driver: driver, drive: drive, mayLoad: true)
        driver.forgetEjected(in: drive)
        if let tape, info?.name != tape {
            throw TapeError("Drive \(drive) loaded \(info?.name ?? "a blank or non-LTFS tape"), not \(tape): it is not used for \(tape).")
        }
        return info
    }
}
