import Foundation

/// Formatting a tape and telling the catalogue, the same way from the TAPE pane, `replica tape
/// format` and a session that finds a blank tape.
public enum TapeFormatting {
    /// Formats (or, with `format.erase`, erases) the tape in `drive`, then records it in `catalog`
    /// with today's date as its format date. `current` is the volume the tape holds now (nil when
    /// blank or unknown): its catalogue entries go with it.
    ///
    /// Refused before the drive is touched when the catalogue knows a tape of that name and the tape
    /// being erased is not that very tape: two cartridges would bear one name, and the other's
    /// catalogue would be lost.
    public static func format(_ format: TapeFormat, drive: String, driver: TapeDriver, catalog: TapeCatalog?,
                              generation: Int?, current: String?, now: Date = Date()) throws {
        if let why = format.problems.first { throw TapeError(why) }
        if let catalog, current != format.name, let known = try catalog.tape(format.name) {
            throw TapeError("The catalogue already has a tape named \(format.name) (\(known.fileCount) file\(known.fileCount == 1 ? "" : "s")): choose another name.")
        }
        try driver.format(drive: drive, format)
        let gen = generation ?? TapeName.generation(format.name)
        try catalog?.recordFormat(format.name, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0,
                                  erased: format.erase ? current : nil, at: now)
    }
}
