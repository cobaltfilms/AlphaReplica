import Foundation

/// An eject, and the look that says whether the tape came out (docs/bridge.md § 7, § 10).
///
/// A driver's `eject` returning is not proof: LTFS's eject option acts at unmount and nothing tells
/// whether the drive let the cartridge go. So the drive is looked at right after: an empty drive
/// answers at once, without a mount (LTFS: "No medium present"); a tape still there is read
/// (a read-only mount) and named.
public enum TapeEject {
    public enum Outcome: Equatable, Sendable {
        /// The look found the drive empty.
        case ejected
        /// The look found a tape still in the drive (nil: a blank or non-LTFS one).
        case stillIn(String?)
        /// The look could not tell (the drive did not answer): why.
        case unknown(String)

        /// In words, for the log and the CLI.
        public func words(drive: String, tape: String?) -> String {
            switch self {
            case .ejected: return "drive \(drive): \(tape ?? "the tape") ejected"
            case .stillIn(let t?): return "drive \(drive): \(t) is still in the drive (the eject did not take it out)"
            case .stillIn(nil): return "drive \(drive): a blank or non-LTFS tape is still in the drive (the eject did not take it out)"
            case .unknown(let why): return "drive \(drive): whether \(tape ?? "the tape") came out is not known (\(why)); look at the drive"
            }
        }
    }

    /// What the drive holds now: `.ejected` only when it answers that it is empty.
    public static func look(driver: TapeDriver, drive: String) -> Outcome {
        do {
            let info = try driver.tapeInfo(in: drive)
            return .stillIn(info?.name)
        } catch let e as TapeError where e.isNoTape {
            return .ejected
        } catch {
            return .unknown("\(error)")
        }
    }

    /// Ejects (throws as `TapeDriver.eject` does: refused, nothing done), then looks.
    public static func ejectAndLook(driver: TapeDriver, drive: String, tape: String?, identified: Bool = false) throws -> Outcome {
        try driver.eject(drive: drive, tape: tape, identified: identified)
        return look(driver: driver, drive: drive)
    }
}
