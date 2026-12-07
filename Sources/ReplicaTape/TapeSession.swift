import Foundation
import ReplicaHash
import ReplicaEngine
import ReplicaMHL

/// Writes planned units to one tape and records them in the catalogue.
///
/// Each unit goes through the normal copy engine onto the LTFS mount with
/// read-back verification, so a unit on tape is sealed exactly like a card on a
/// RAID: an `ascmhl/` history inside the unit's folder. The catalogue gets every
/// file with its hashes, and a JSONL index of the tape is also written on the tape
/// itself (`AlphaReplica/<tape>.jsonl`), so the tape describes itself without us.
public final class TapeSession {
    public struct Unit: Equatable, Sendable, Codable, Identifiable {
        public var id: String { name }
        public var name: String
        /// The folder to archive (usually on the primary RAID).
        public var source: URL
        /// Where it lands on the tape, relative to the tape root.
        public var pathOnTape: String
        public var bytes: UInt64
        public init(name: String, source: URL, pathOnTape: String, bytes: UInt64) {
            self.name = name; self.source = source; self.pathOnTape = pathOnTape; self.bytes = bytes
        }
    }

    public struct Result: Sendable {
        public var tape: String
        public var sealedUnits: [String]
        public var failedUnits: [(unit: String, why: String)]
        public var copyResults: [CopyResult]
        public var isComplete: Bool { failedUnits.isEmpty }
    }

    public enum Event: Sendable {
        case status(String)
        case unit(String, CopyEvent)
    }

    let driver: TapeDriver
    let catalog: TapeCatalog
    let journal: Journal?
    public private(set) var engine: CopyEngine?
    private var cancelled = false
    /// Keep the Mac out of its idle power state while writing (see `FullSpeedHold`).
    public var holdFullSpeed = true

    public init(driver: TapeDriver, catalog: TapeCatalog, journal: Journal? = nil) {
        self.driver = driver; self.catalog = catalog; self.journal = journal
    }

    public func cancel() { cancelled = true; engine?.cancel() }

    /// Write `units` onto the tape loaded in `drive`, which must be `tape` (or blank when `formatIfBlank`).
    /// A unit whose tape path is not a plain relative path, or whose source lies outside
    /// `allowedSourceRoots` (when that list is not empty), is refused before the drive is touched.
    public func write(units: [Unit], to tape: String, drive: String, generation: Int?, formatIfBlank: Bool,
                      options: CopyOptions, allowedSourceRoots: [String] = [],
                      onEvent: @escaping (Event) -> Void = { _ in }) throws -> Result {
        guard TapeName.isSafe(tape) else { throw TapeError("“\(TapeName.safeFileName(tape))” cannot be used as a tape name (no /, \\, :, control characters or leading dot).") }
        var refused: [(unit: String, why: String)] = []
        var units = units
        units.removeAll { u in
            do {
                try TapePath.validate(u.pathOnTape)
                guard TapePath.isAllowed(source: u.source, roots: allowedSourceRoots) else {
                    throw TapePath.Refusal("\(u.source.path) is outside the folders this Mac archives from (Settings › Archive only from)")
                }
                return false
            } catch {
                refused.append((u.name, "\(error)"))
                onEvent(.status("Refused \(u.name): \(error)"))
                return true
            }
        }
        if units.isEmpty && !refused.isEmpty {
            return Result(tape: tape, sealedUnits: [], failedUnits: refused, copyResults: [])
        }
        onEvent(.status("Checking the tape in drive \(drive)"))
        let loaded = try driver.loadedTape(in: drive)
        if loaded == nil {
            guard formatIfBlank else { throw TapeError("The tape in the drive is blank. Format it as \(tape) first.") }
            onEvent(.status("Formatting \(tape)"))
            try driver.format(drive: drive, name: tape, serial: Self.serial(for: tape))
        } else if loaded != tape {
            // The loaded name comes from the tape itself; it is only compared, never used as a path.
            throw TapeError("The drive holds \(loaded!), not \(tape). Insert \(tape).")
        }
        let gen = generation ?? TapeName.generation(tape)
        try catalog.upsertTape(tape, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: "replica")

        onEvent(.status("Mounting \(tape)"))
        let root = try driver.mount(drive: drive)
        defer { try? driver.unmount(drive: drive) }
        // The tape mounted must be the one checked above (reading the name of a mounted tape costs nothing).
        let mounted = try driver.loadedTape(in: drive)
        guard mounted == tape else {
            throw TapeError("Drive \(drive) now holds \(mounted ?? "a blank tape"), not \(tape). Nothing was written.")
        }
        // The mounted volume's identity: if the tape is unmounted behind the session's back (ltfs killed,
        // `umount` by hand, another AlphaReplica), the mount point becomes a plain folder on the Mac's
        // disk and anything "written" or "read back" there is not on the tape. Checked before every step.
        let device = driver.mountIdentity(root)
        var sealedSoFar: [String] = []
        func requireMount(_ step: String) throws {
            guard let device, driver.mountIdentity(root) == device else {
                let sealed = sealedSoFar.isEmpty ? "Nothing was sealed in this session."
                    : "Sealed before that, and catalogued: \(sealedSoFar.joined(separator: ", ")). Nothing after it is."
                throw MountLost("\(tape) is no longer mounted (\(root.path)), noticed before \(step). The session stopped. \(sealed)")
            }
        }

        var opts = options
        opts.verification = .readBack
        // Keep the drive streaming: read 512 MB ahead, and flush the files once, before read-back,
        // not after each one (each flush drains the drive while nothing is read).
        opts.readAheadBytes = max(opts.readAheadBytes, 512 << 20)
        opts.flushEachFile = false
        // A folder of mid-size files on a share comes one round trip per file: read four ahead at once.
        opts.prefetchFiles = max(opts.prefetchFiles, 4)
        if !opts.algorithms.contains(.xxh64) { opts.algorithms.append(.xxh64) }   // what Cockpit and Canister catalogues read
        var result = Result(tape: tape, sealedUnits: [], failedUnits: refused, copyResults: [])

        // One queue for the whole batch: every item is written first, one after the other, so the drive
        // streams from the first byte to the last; then everything is read back in one pass, in the order
        // written, and sealed. (Verifying each item before writing the next made the drive rewind to the
        // item's start and wind forward again for every item.)
        // The second pass is the same job run again: the engine's journal knows each file is written and
        // its source hashes, so nothing is read from the source or written again; it reads back and seals.
        let jobs: Journal
        var scratch: URL?
        if let j = journal { jobs = j } else {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replica-tape-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            scratch = dir
            jobs = try Journal(url: dir.appendingPathComponent("session.sqlite"))
        }
        defer { if let d = scratch { try? FileManager.default.removeItem(at: d) } }

        var written: [(unit: Unit, spec: CopyJobSpec, dest: URL)] = []
        var writeOnly = opts
        writeOnly.verification = .sizeOnly
        let hold = holdFullSpeed ? FullSpeedHold() : nil
        defer { hold?.stop() }
        if hold?.start() == true { onEvent(.status("Keeping the Mac at full speed while writing")) }
        for u in units {
            if cancelled { result.failedUnits.append((u.name, "stopped")); continue }
            try requireMount("writing \(u.name)")
            let dest: URL
            do { dest = try TapePath.destination(for: u.pathOnTape, root: root) }
            catch { result.failedUnits.append((u.name, "\(error)")); continue }
            onEvent(.status("Writing \(u.name) to \(tape)/\(u.pathOnTape)"))
            let engine = CopyEngine(journal: jobs)
            self.engine = engine
            var spec = CopyJobSpec(source: u.source, destinations: [dest], options: writeOnly)
            do {
                let r = try engine.run(spec) { onEvent(.unit(u.name, $0)) }
                if let why = r.destinations.first?.failures.first, r.destinations.first?.state != .copied {
                    onEvent(.status("\(u.name): written with errors (\(why.description)); read-back decides"))
                }
                spec.options = opts
                written.append((u, spec, dest))
            } catch {
                result.failedUnits.append((u.name, "\(error)"))
            }
        }

        hold?.stop()   // reading back runs at the drive's speed without it

        // The index of what was just written goes to the tape now, while the drive stands at the end of
        // the data: left to LTFS's timer, it would be written in the middle of the read-back, and the
        // drive would wind to the end of the data and back for it.
        // It is also what makes a unit sealed below durable: a unit is read back only once the index
        // naming its files is on the tape. If it cannot be written, the session stops before reading
        // back: nothing of this session has been verified or catalogued yet, so nothing true is lost;
        // the files stay on the tape (LTFS writes its index again when the tape is unmounted) and
        // running the session again writes and verifies them.
        if !written.isEmpty && !cancelled {
            try requireMount("writing the LTFS index")
            onEvent(.status("Writing the LTFS index"))
            do { try driver.syncIndex(drive: drive) }
            catch {
                throw TapeError("LTFS did not write the index of what was just written (\(error)). The session stopped before reading back: nothing from it is sealed or catalogued. Write it again.")
            }
        }

        for (u, spec, dest) in written {
            if cancelled { result.failedUnits.append((u.name, "stopped")); continue }
            try requireMount("reading back \(u.name)")
            onEvent(.status("Reading back \(u.name) from \(tape)"))
            let engine = CopyEngine(journal: jobs)
            self.engine = engine
            do {
                let r = try engine.run(spec) { onEvent(.unit(u.name, $0)) }
                result.copyResults.append(r)
                let rows = r.sourceHashes.map { path, h in
                    TapeCatalog.FileRow(tape: tape, path: u.pathOnTape + "/" + path,
                                        size: FileIO2.size(dest.appendingPathComponent(path)) ?? 0,
                                        modified: (try? dest.appendingPathComponent(path).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                                        xxh64: h[.xxh64], xxh128: h[.xxh128])
                }
                if r.isSealed {
                    try requireMount("cataloguing \(u.name)")   // read back from the tape, not from a folder left behind
                    try catalog.addFiles(rows)
                    result.sealedUnits.append(u.name)
                    sealedSoFar.append(u.name)
                } else {
                    result.failedUnits.append((u.name, r.destinations.first?.failures.first?.description ?? "not sealed"))
                }
            } catch let e as MountLost {
                throw e
            } catch {
                result.failedUnits.append((u.name, "\(error)"))
            }
        }
        self.engine = nil

        // The tape's own index of everything AlphaReplica knows is on it. Every unit sealed above was
        // read back from the tape after LTFS's index named it, so a mount lost only now changes none
        // of that: the file is not written (it would land in a folder on the Mac's disk), and the session says so.
        do {
            try requireMount("writing the tape index")
            onEvent(.status("Writing the tape index"))
            try? CatalogExport.writeJSONL(tape: tape, catalog: catalog,
                                          to: root.appendingPathComponent("AlphaReplica", isDirectory: true).appendingPathComponent("\(TapeName.safeFileName(tape)).jsonl"))
        } catch {
            onEvent(.status("\(tape) is no longer mounted: its own index (AlphaReplica/\(TapeName.safeFileName(tape)).jsonl) was not written on it"))
        }
        return result
    }

    /// The tape's mount went away during a session: it stops, and nothing is sealed after that point.
    public struct MountLost: Error, CustomStringConvertible {
        public let description: String
        init(_ d: String) { description = d }
    }

    /// LTFS volume serial: 6 characters. Digits of the tape number, padded with the label's letters.
    static func serial(for tape: String) -> String {
        let alnum = tape.uppercased().filter { $0.isLetter || $0.isNumber }
        return String(alnum.suffix(6)).padding(toLength: 6, withPad: "0", startingAt: 0)
    }
}

/// Restore files from tape and prove they are the bytes that were archived.
public enum TapeRestore {
    public struct Result: Sendable {
        public var copy: CopyResult
        /// Restored files whose hash differs from the catalogue's.
        public var catalogMismatches: [String]
        public var isVerified: Bool { copy.isSealed && catalogMismatches.isEmpty }
    }

    /// `paths` are relative to the tape root (files or folders). They land under `destination` with the same structure.
    public static func restore(paths: [String], tape: String, drive: String, driver: TapeDriver, catalog: TapeCatalog,
                               destination: URL, onEvent: @escaping (CopyEvent) -> Void = { _ in }) throws -> Result {
        let loaded = try driver.loadedTape(in: drive)
        guard loaded == tape else { throw TapeError("Insert \(tape) (the drive holds \(loaded ?? "a blank tape")).") }
        let root = try driver.mount(drive: drive)
        defer { try? driver.unmount(drive: drive) }
        let mounted = try driver.loadedTape(in: drive)
        guard mounted == tape else { throw TapeError("Drive \(drive) now holds \(mounted ?? "a blank tape"), not \(tape). Nothing was restored.") }
        // Files copied from a mount point the tape has left would come from a folder on the Mac's disk.
        let device = driver.mountIdentity(root)
        func requireMount() throws {
            guard let device, driver.mountIdentity(root) == device else {
                throw TapeError("\(tape) is no longer mounted (\(root.path)): the restore stopped and nothing it copied is verified.")
            }
        }
        try requireMount()
        let expected = try catalog.files(onTape: tape)
        let byPath = Dictionary(expected.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // Hash with what the catalogue has: xxh128 for our tapes, xxh64 for Canister's.
        var algos: [HashAlgorithm] = [.xxh128]
        if expected.contains(where: { $0.xxh128 == nil && $0.xxh64 != nil }) { algos.append(.xxh64) }
        var o = CopyOptions(); o.algorithms = algos
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: root, destinations: [destination], options: o, include: paths), onEvent: onEvent)
        try requireMount()
        var mismatches: [String] = []
        for (path, h) in r.sourceHashes {
            guard let row = byPath[path] else { continue }
            if let want = row.xxh128, let got = h[.xxh128], want != got { mismatches.append(path) }
            else if row.xxh128 == nil, let want = row.xxh64, let got = h[.xxh64], want.lowercased() != got.lowercased() { mismatches.append(path) }
        }
        return Result(copy: r, catalogMismatches: mismatches.sorted())
    }
}

/// The catalogue in an open, stable form for other tools (Cockpit, a MAM, a script).
/// One JSON object per line: {"tape","path","size","mtime","xxh64","xxh128"}.
public enum CatalogExport {
    public static func writeJSONL(tape: String, catalog: TapeCatalog, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var out = Data()
        let iso = ISO8601DateFormatter()
        for f in try catalog.files(onTape: tape) {
            var o: [String: Any] = ["tape": f.tape, "path": f.path, "size": f.size]
            if let m = f.modified { o["mtime"] = iso.string(from: m) }
            if let h = f.xxh64 { o["xxh64"] = h }
            if let h = f.xxh128 { o["xxh128"] = h }
            out.append(try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]))
            out.append(0x0A)
        }
        try out.write(to: url, options: .atomic)
    }

    /// `<folder>/tapes/<TAPE>.jsonl` for every tape plus `<folder>/tapes.json` (the list).
    public static func exportAll(catalog: TapeCatalog, to folder: URL) throws -> Int {
        let tapes = try catalog.tapes()
        // Names come from tapes and Canister catalogues: one safe file name each, never a path.
        for t in tapes { try writeJSONL(tape: t.name, catalog: catalog, to: folder.appendingPathComponent("tapes/\(TapeName.safeFileName(t.name)).jsonl")) }
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try e.encode(tapes).write(to: folder.appendingPathComponent("tapes.json"), options: .atomic)
        return tapes.count
    }
}

enum FileIO2 {
    static func size(_ url: URL) -> UInt64? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_size)
    }
}
