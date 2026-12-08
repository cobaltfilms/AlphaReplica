import Foundation

/// Formatting a tape and telling the catalogue, the same way from the TAPE pane, `replica tape
/// format` and a session that finds a blank tape.
public enum TapeFormatting {
    /// The tape in the drive is not the one the operator confirmed: nothing was done.
    public struct NotTheTapeConfirmed: Error, CustomStringConvertible {
        public var drive: String
        /// What the drive holds now (nil: a blank tape) and what the operator confirmed (nil: a blank tape).
        public var found: String?
        public var confirmed: String?
        public var description: String {
            switch (found, confirmed) {
            case (let f?, nil): return "The tape in drive \(drive) holds the LTFS volume \(f): erasing it needs its name confirmed. Nothing was done."
            case (nil, let c?): return "The tape in drive \(drive) is blank now, not \(c). Nothing was done."
            default: return "The tape in drive \(drive) is \(found ?? "blank"), not the \(confirmed ?? "blank tape") confirmed. Nothing was done."
            }
        }
    }

    /// Formats the tape in `drive` as `format.name`, then records it in `catalog` with `now` as its
    /// format date. `confirmed` is the volume the operator agreed to destroy (nil: a blank tape is
    /// expected). Returns warnings (the tape is formatted, but the catalogue took the record late).
    ///
    /// Under one claim of the drive: the tape is identified again, from the tape itself, and
    /// formatting goes ahead only when it is the volume confirmed (or blank when nothing was); a
    /// name read earlier (the TAPE pane's, the CLI's) is never trusted to erase. With a volume
    /// there, `format.erase` is implied by the confirmation.
    ///
    /// Refused before the drive is written when the catalogue knows a tape of that name and the tape
    /// being erased is not that very tape: two cartridges would bear one name, and the other's
    /// catalogue would be lost.
    ///
    /// `askFirst`: the drive is asked first without loading anything (`TapeDriver.presence`): a
    /// cartridge ejected into the drive's mouth is refused (« Reload it first »), never loaded to be
    /// formatted; a drive that does not say what it holds is refused for now. A session that already
    /// asked (`TapeLook.prepareForJob`) and holds the drive passes false.
    @discardableResult
    public static func format(_ format: TapeFormat, drive: String, driver: TapeDriver, catalog: TapeCatalog?,
                              generation: Int?, confirmed: String?, now: Date = Date(), askFirst: Bool = true) throws -> [String] {
        if let why = format.problems.first { throw TapeError(why) }
        if askFirst {
            let ejected = { TapeError("Drive \(drive): \(driver.ejectedTape(in: drive).map { "\($0.tape) is" } ?? "a cartridge is") ejected in the drive's mouth: Reload it first. Nothing was done.") }
            switch driver.presence(of: drive) {
            case .inMouth?: throw ejected()
            case .empty?: throw TapeError.noTape(drive)
            case .notReady(let why)?: throw TapeError.notReady(drive, why)
            case .loaded?: break
            case nil: if driver.ejectedTape(in: drive) != nil { throw ejected() }
            }
        }
        try driver.claim(drive: drive)
        defer { driver.release(drive: drive) }
        let current = try driver.tapeInfo(in: drive)?.name
        guard current == confirmed else { throw NotTheTapeConfirmed(drive: drive, found: current, confirmed: confirmed) }
        if let catalog, current != format.name, let known = try catalog.tape(format.name) {
            throw TapeError("The catalogue already has a tape named \(format.name) (\(known.fileCount) file\(known.fileCount == 1 ? "" : "s")): choose another name.")
        }
        var f = format
        f.erase = current != nil
        try driver.format(drive: drive, f)
        guard let catalog else { return [] }
        let gen = generation ?? TapeName.generation(format.name)
        return try catalog.recordFormatSafely(format.name, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0,
                                          erased: current, at: now)
    }
}
