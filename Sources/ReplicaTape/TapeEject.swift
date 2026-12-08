import Foundation

/// An eject, and the look that says whether the tape came out (docs/bridge.md § 7, § 10).
///
/// A driver's `eject` returning is not proof: LTFS's eject option acts at unmount and nothing tells
/// whether the drive let the cartridge go. So the drive is asked right after — without loading
/// anything (`TapeDriver.presence`, TEST UNIT READY): an LTO drive leaves an ejected cartridge in its
/// mouth, and any mount (LTFS's) would load it back. Only a drive that still has its cartridge loaded
/// is read (a mount of a loaded tape loads nothing). A driver that cannot ask without a mount gets no
/// look: "not confirmed".
public enum TapeEject {
    public enum Outcome: Equatable, Sendable {
        /// The drive answered empty: the cartridge is out (taken from the mouth too).
        case ejected
        /// The drive answered that its cartridge is unloaded, in its mouth: ejected.
        case inMouth
        /// The drive still has a cartridge loaded (its name when read; nil: a blank or non-LTFS one).
        case stillIn(String?)
        /// The drive could not be asked, or did not say: why.
        case unknown(String)

        /// The cartridge is out of the drive's reach: empty, or in its mouth.
        public var isEjected: Bool { self == .ejected || self == .inMouth }

        /// In words, for the log and the CLI.
        public func words(drive: String, tape: String?) -> String {
            switch self {
            case .ejected: return "drive \(drive): \(tape ?? "the tape") ejected"
            case .inMouth: return "drive \(drive): \(tape ?? "the tape") ejected (still in the drive's mouth: take it out, or Reload it)"
            case .stillIn(let t?): return "drive \(drive): \(t) is still in the drive (the eject did not take it out)"
            case .stillIn(nil): return "drive \(drive): a blank or non-LTFS tape is still in the drive (the eject did not take it out)"
            case .unknown(let why): return "drive \(drive): whether \(tape ?? "the tape") came out is not known (\(why)); look at the drive"
            }
        }
    }

    /// What the drive holds now, asked without loading anything: `.ejected` (empty) or `.inMouth`
    /// when the cartridge is out. Never mounts a cartridge that is not loaded; a driver that cannot
    /// ask without a mount answers `.unknown`.
    public static func look(driver: TapeDriver, drive: String) -> Outcome {
        switch driver.presence(of: drive) {
        case .empty?: return .ejected
        case .inMouth?: return .inMouth
        case .notReady(let why)?: return .unknown(why)
        case nil: return .unknown("the drive cannot be asked without loading the cartridge again, so it was not looked at")
        case .loaded?:
            do { return .stillIn(try driver.tapeInfo(in: drive)?.name) }
            catch let e as TapeError where e.isNoTape { return .ejected }
            catch { return .unknown("\(error)") }
        }
    }

    /// The drive's cartridge is already ejected, in its mouth: nothing to do for an eject of any tape
    /// or of the tape remembered there. Asked for another `tape`, refused: the remembered one is not
    /// it, or no name is known (ejected by hand) — never « ✓ ejected » for a name nobody checked.
    static func alreadyInMouth(drive: String, tape: String?, remembered: String?) throws {
        guard let tape, remembered != tape else { return }
        if let remembered {
            throw TapeError("Drive \(drive) holds \(remembered), already ejected (in the drive's mouth), not \(tape): nothing was done.")
        }
        throw TapeError("Drive \(drive): a cartridge is in the drive's mouth; its name is unknown, so it is not taken for \(tape): nothing was done.")
    }

    /// Ejects (throws as `TapeDriver.eject` does: refused, nothing done), then looks.
    public static func ejectAndLook(driver: TapeDriver, drive: String, tape: String?, identified: Bool = false) throws -> Outcome {
        try driver.eject(drive: drive, tape: tape, identified: identified)
        return look(driver: driver, drive: drive)
    }
}
