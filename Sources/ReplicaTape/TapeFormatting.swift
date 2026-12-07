import Foundation

/// Formatting a tape and telling the catalogue, the same way from the TAPE pane, `replica tape
/// format` and a session that finds a blank tape.
public enum TapeFormatting {
    /// Formats (or, with `format.erase`, erases) the tape in `drive`, then records it in `catalog`
    /// with today's date as its format date. `current` is the volume the tape holds now (nil when
    /// blank or unknown): its catalogue entries go with it.
    ///
    /// Refused before the drive is touched when the catalogue lists files under the new name and the
    /// tape being erased is not that very tape: another tape bears that name, and its catalogue would
    /// be lost.
    public static func format(_ format: TapeFormat, drive: String, driver: TapeDriver, catalog: TapeCatalog?,
                              generation: Int?, current: String?, now: Date = Date()) throws {
        if let why = format.problems.first { throw TapeError(why) }
        if let catalog, current != format.name, let known = try catalog.tape(format.name), known.fileCount > 0 {
            throw TapeError("The catalogue already lists \(known.fileCount) file\(known.fileCount == 1 ? "" : "s") on \(format.name): another tape has that name. Choose another name.")
        }
        try driver.format(drive: drive, format)
        let gen = generation ?? TapeName.generation(format.name)
        try catalog?.recordFormat(format.name, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0,
                                  erased: format.erase ? current : nil, at: now)
    }
}

/// What a mounted tape holds, read from the LTFS index (names, sizes, dates: no file is read).
public enum TapeContents {
    /// Every file on the tape under `root`, as catalogue rows. Hidden files and AlphaReplica's own
    /// folder (the tape's index) are left out. Hashes come from the tape's own index
    /// (`AlphaReplica/<TAPE>.jsonl`) when it lists the file with the same size; otherwise there is none.
    public static func list(root: URL, tape: String) -> [TapeCatalog.FileRow] {
        let known = ownIndex(root: root, tape: tape)
        let base = root.standardizedFileURL.path
        var rows: [TapeCatalog.FileRow] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        while let u = e?.nextObject() as? URL {
            let path = u.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let rel = String(path.dropFirst(base.count + 1))
            if rel == "AlphaReplica" { e?.skipDescendants(); continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let size = UInt64(max(0, v.fileSize ?? 0))
            let k = known[rel].flatMap { $0.size == size ? $0 : nil }
            rows.append(TapeCatalog.FileRow(tape: tape, path: rel, size: size, modified: v.contentModificationDate,
                                            xxh64: k?.xxh64, xxh128: k?.xxh128))
        }
        return rows.sorted { $0.path < $1.path }
    }

    /// The tape's own JSONL index, by path; empty when the tape has none or it cannot be read.
    static func ownIndex(root: URL, tape: String) -> [String: TapeCatalog.FileRow] {
        let u = root.appendingPathComponent("AlphaReplica", isDirectory: true).appendingPathComponent("\(TapeName.safeFileName(tape)).jsonl")
        guard let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { return [:] }
        var out: [String: TapeCatalog.FileRow] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let path = o["path"] as? String, let size = (o["size"] as? NSNumber)?.uint64Value else { continue }
            func hex(_ k: String, _ n: Int) -> String? {
                (o[k] as? String).flatMap { $0.count == n && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
            }
            out[path] = TapeCatalog.FileRow(tape: tape, path: path, size: size, modified: nil, xxh64: hex("xxh64", 16), xxh128: hex("xxh128", 32))
        }
        return out
    }
}
