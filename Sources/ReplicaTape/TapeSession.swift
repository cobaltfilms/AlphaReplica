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
        /// A merged item (Paul, 2026-12-08): more folders of the same name, written with `source` as
        /// one folder on the tape (`TapeMerge`). Empty for every other item.
        public var merged: [URL] = []
        /// Every folder the item is read from, `source` first.
        public var sources: [URL] { [source] + merged }
        public var isMerged: Bool { !merged.isEmpty }
        public init(name: String, source: URL, pathOnTape: String, bytes: UInt64, merged: [URL] = []) {
            self.name = name; self.source = source; self.pathOnTape = pathOnTape; self.bytes = bytes; self.merged = merged
        }
        enum CodingKeys: String, CodingKey { case name, source, pathOnTape, bytes, merged }
        /// An item saved before merges existed decodes with none.
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            source = try c.decode(URL.self, forKey: .source)
            pathOnTape = try c.decode(String.self, forKey: .pathOnTape)
            bytes = try c.decodeIfPresent(UInt64.self, forKey: .bytes) ?? 0
            merged = try c.decodeIfPresent([URL].self, forKey: .merged) ?? []
        }
        public func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(source, forKey: .source)
            try c.encode(pathOnTape, forKey: .pathOnTape)
            try c.encode(bytes, forKey: .bytes)
            if !merged.isEmpty { try c.encode(merged, forKey: .merged) }
        }
    }

    public struct Result: Sendable {
        public var tape: String
        public var sealedUnits: [String]
        public var failedUnits: [(unit: String, why: String)]
        public var copyResults: [CopyResult]
        /// Sealed on tape, but something to know (rows kept to be catalogued later…).
        public var warnings: [String] = []
        /// The warnings (also in `warnings`) that mean something is not as the rest of the result
        /// says: the tape could not be unmounted (LTFS's last index is not on it), bytes a stop left
        /// on the Mac's own disk, sealed files that are in no catalogue and kept nowhere. A CLI run
        /// with any of them exits non-zero.
        public var unresolved: [String] = []
        /// Why the session stopped before its end (the tape was no longer mounted…): every item not
        /// sealed by then is in `failedUnits`.
        public var stopped: String?
        public var isComplete: Bool { failedUnits.isEmpty }
        /// Every item sealed and nothing left unresolved.
        public var isClean: Bool { isComplete && unresolved.isEmpty }
        /// A warning that leaves something not as reported (see `unresolved`).
        mutating func addUnresolved(_ text: String) { warnings.append(text); unresolved.append(text) }
    }

    public enum Event: Sendable {
        case status(String)
        case unit(String, CopyEvent)
    }

    let driver: TapeDriver
    let catalog: TapeCatalog
    let journal: Journal?
    public internal(set) var engine: CopyEngine?
    var cancelled = false
    /// Keep the Mac out of its idle power state while writing (see `FullSpeedHold`).
    public var holdFullSpeed = true
    /// The drives the caller took over from a browse mount (`TapeDriver.takeOverBrowseMount`) and
    /// holds for this session: only there does this driver's own claim let what AlphaReplica
    /// remembers decide (`TapeLook.prepareForJob(tookOver:)`). Set by that caller only.
    public var tookOver: Set<String> = []
    /// A mount check that fails is tried this many times, this far apart, before the session stops:
    /// on LTFS a check asks the drive, which may fail once without the tape going anywhere.
    public var mountTries = 3
    public var mountRetryPause: TimeInterval = 0.5

    public init(driver: TapeDriver, catalog: TapeCatalog, journal: Journal? = nil) {
        self.driver = driver; self.catalog = catalog; self.journal = journal
    }

    public func cancel() { cancelled = true; engine?.cancel() }

    /// Why an item a stop left unsealed failed. Not the copy engine's "resume the job": a tape
    /// session is not resumed, it is run again; what it sealed stays on the tape and in the catalogue.
    public static let stoppedWhy = "Stopped: not sealed on the tape. Run the session again to write it; what is already sealed stays."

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
                for src in u.sources where !TapePath.isAllowed(source: src, roots: allowedSourceRoots) {
                    throw TapePath.Refusal("\(src.path) is outside the folders this Mac archives from (Settings › Archive only from)")
                }
                return false
            } catch {
                refused.append((u.name, "\(error)"))
                onEvent(.status("Refused \(u.name): \(error)"))
                return true
            }
        }
        // Names are items' identities, tape paths their places: two alike are refused, before the drive.
        if let why = TapeItems.conflicts(in: units).first { throw TapeError("\(why) Nothing was written.") }
        // A merged item's folders, looked at again before the drive is touched (names and sizes).
        guard recheckMerged(&units, refused: &refused, options: options, onEvent: onEvent) else {
            return Result(tape: tape, sealedUnits: [], failedUnits: refused + units.map { ($0.name, Self.stoppedWhy) }, copyResults: [])
        }
        if units.isEmpty && !refused.isEmpty {
            return Result(tape: tape, sealedUnits: [], failedUnits: refused, copyResults: [])
        }
        // A cartridge ejected into the drive's mouth is loaded again only if it is this very tape.
        try TapeLook.prepareForJob(driver: driver, drive: drive, tape: formatIfBlank ? nil : tape, tookOver: tookOver.contains(drive))
        // The drive is this session's from the first look to the last write: no other AlphaReplica
        // process (the CLI beside the app) can take it in between.
        try driver.claim(drive: drive)
        defer { driver.release(drive: drive) }
        let baseHooks = driver.copyHooks(for: [drive])
        onEvent(.status("Checking the tape in drive \(drive)"))
        let loaded = try driver.loadedTape(in: drive)
        let gen = generation ?? TapeName.generation(tape)
        var blank = false
        var formatWarnings: [String] = []
        if loaded == nil {
            guard formatIfBlank else { throw TapeError("The tape in the drive is blank. Format it as \(tape) first.") }
            onEvent(.status("Formatting \(tape)"))
            // Identified again under the claim: formatted only if it is still blank.
            formatWarnings = try TapeFormatting.format(TapeFormat(name: tape, serial: Self.serial(for: tape)), drive: drive, driver: driver,
                                                       catalog: catalog, generation: gen, confirmed: nil, askFirst: false)
            blank = true
        } else if loaded != tape {
            // The loaded name comes from the tape itself; it is only compared, never used as a path.
            throw TapeError("The drive holds \(loaded!), not \(tape). Insert \(tape).")
        }
        try catalog.upsertTape(tape, generation: gen, capacity: gen.flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: "replica")
        var result = Result(tape: tape, sealedUnits: [], failedUnits: refused, copyResults: [])
        result.warnings += formatWarnings
        if let n = try? catalog.addPending(), n > 0 { onEvent(.status("\(n) files sealed in an earlier session added to the catalogue")) }

        onEvent(.status("Mounting \(tape)"))
        let root = try driver.mount(drive: drive)
        // Unmounted at the end, where a failure is reported; on an early throw, here.
        var unmounted = false
        defer { if !unmounted { try? driver.unmount(drive: drive) } }
        let tries = max(1, mountTries), pause = mountRetryPause
        /// A check that fails is tried again (`mountTries`) before it counts.
        func retried(_ check: () throws -> Void) throws {
            for attempt in 1... {
                do { return try check() } catch {
                    if attempt >= tries { throw error }
                    Thread.sleep(forTimeInterval: pause)
                }
            }
        }
        // Before each item and each seal: still this tape, still mounted for writing (else a write
        // would land in the empty mount point, on the Mac's own disk).
        let stillMounted = { try retried { try self.driver.verifyMount(drive: drive, root: root, tape: tape, writable: true) } }
        try stillMounted()
        // And while an item is written, about every second, and at the first chunk of each item: a
        // write stops within a buffer of the tape going away, instead of filling the Mac's disk until
        // the next item. This check is the cheap one (no statfs: no command to the drive).
        var hooks = baseHooks ?? CopyTestHooks()
        let watch = MountWatch { try retried { try self.driver.verifyMountQuickly(drive: drive, root: root, tape: tape) } }
        let previous = hooks.beforeChunk
        hooks.beforeChunk = { path, offset in try previous?(path, offset); try watch.check() }
        // Right before an item's seal: one fresh full check (the watch runs once a second at most and
        // the read-back reads no source chunk, so it cannot cover the read-back's last second). A
        // failure fails the seal, and the session stops on it below.
        let sealCheck = SealCheck()
        hooks.beforeSeal = { _ in
            if let f = watch.failure { sealCheck.failed(f); return "\(f)" }
            do { try stillMounted(); return nil } catch { sealCheck.failed(error); return "\(error)" }
        }

        // A tape that holds files the catalogue does not know (written by Canister, by another Mac, or
        // catalogued in a file since lost): its file list is read from the LTFS index first, so the
        // catalogue and the export describe the whole tape, not only what this session adds. A list
        // that cannot be read whole stops the session before anything is written.
        if !blank, try catalog.files(onTape: tape).isEmpty {
            let before: [TapeCatalog.FileRow]
            do { before = try TapeIndexer(root: root, tape: tape, verify: stillMounted).list() }
            catch { throw TapeError("The files already on \(tape) could not be listed (\(error)); nothing was written.") }
            if !before.isEmpty {
                onEvent(.status("\(tape) holds \(before.count) file\(before.count == 1 ? "" : "s") the catalogue does not know: reading them from its index"))
                do { try catalog.addFiles(before, mode: .keepKnown) }
                catch {
                    try? catalog.keepForLater(before, mode: .keepKnown)
                    result.warnings.append("The files already on \(tape) could not be catalogued now (\(error)); they are kept and added later.")
                }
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
        // A merged item's other copies found the same while written are not read again at its read-back.
        let mergeChecks = MergeChecks()
        var writeOnly = opts
        writeOnly.verification = .sizeOnly
        let hold = holdFullSpeed ? FullSpeedHold() : nil
        defer { hold?.stop() }
        if hold?.start() == true { onEvent(.status("Keeping the Mac at full speed while writing")) }
        /// The tape went away: every item not sealed fails with the reason, and nothing more is written.
        func stop(_ error: Error) { if result.stopped == nil { result.stopped = "\(error)"; onEvent(.status("Stopped: \(error)")) } }
        /// Before an item or a seal: a check the watch saw fail stops the session (it is never asked
        /// again: a drive that answers once more is not a tape that came back); else the full check.
        func checkBeforeNext() {
            guard result.stopped == nil else { return }
            if let f = watch.failure { stop(f); return }
            do { try stillMounted() } catch { stop(error) }
        }
        for u in units {
            if cancelled { result.failedUnits.append((u.name, Self.stoppedWhy)); continue }
            checkBeforeNext()
            if let why = result.stopped { result.failedUnits.append((u.name, why)); continue }
            watch.rearm()   // the item's first chunk is checked
            let dest: URL
            do { dest = try TapePath.destination(for: u.pathOnTape, root: root) }
            catch { result.failedUnits.append((u.name, "\(error)")); continue }
            onEvent(.status("Writing \(u.name) to \(tape)/\(u.pathOnTape)"))
            let engine = CopyEngine(journal: jobs)
            engine.hooks = hooks
            engine.mergeChecks = mergeChecks
            self.engine = engine
            var spec = CopyJobSpec(source: u.source, destinations: [dest], options: TapeMerge.options(writeOnly, for: u), mergedSources: u.merged)
            do {
                let r = try engine.run(spec) { onEvent(.unit(u.name, $0)) }
                if let why = r.destinations.first?.failures.first, r.destinations.first?.state != .copied {
                    onEvent(.status("\(u.name): written with errors (\(why.description)); read-back decides"))
                }
                if let f = watch.failure { stop(f); result.failedUnits.append((u.name, result.stopped!)); continue }
                spec.options = TapeMerge.options(opts, for: u)
                written.append((u, spec, dest))
            } catch {
                // The engine reports a failed check as a failed read of the source: the check's own
                // reason is the item's, and the session stops.
                if let f = watch.failure { stop(f); result.failedUnits.append((u.name, result.stopped!)) }
                else if case CopyError.cancelled = error { result.failedUnits.append((u.name, Self.stoppedWhy)) }
                else { result.failedUnits.append((u.name, "\(error)")) }
            }
        }

        hold?.stop()   // reading back runs at the drive's speed without it

        // The index of what was just written goes to the tape now, while the drive stands at the end of
        // the data: left to LTFS's timer, it would be written in the middle of the read-back, and the
        // drive would wind to the end of the data and back for it.
        // It is also what makes an item sealed below durable: an item is read back only once the index
        // naming its files is on the tape. If it cannot be written, the session stops before reading
        // back: nothing written in this session is sealed or catalogued yet, so nothing true is lost;
        // the files stay on the tape (LTFS writes its index again at the unmount) and the next session
        // writes and verifies them.
        if !written.isEmpty && !cancelled { checkBeforeNext() }
        if !written.isEmpty && !cancelled && result.stopped == nil {
            onEvent(.status("Writing the LTFS index"))
            do { try driver.syncIndex(drive: drive) }
            catch {
                stop(TapeError("LTFS did not write the index of what was just written (\(error)). The session stopped before reading back: nothing written in it is sealed or catalogued. Write it again."))
            }
        }

        for (u, spec, dest) in written {
            if cancelled { result.failedUnits.append((u.name, Self.stoppedWhy)); continue }
            checkBeforeNext()
            if let why = result.stopped { result.failedUnits.append((u.name, why)); continue }
            watch.rearm()
            onEvent(.status("Reading back \(u.name) from \(tape)"))
            let engine = CopyEngine(journal: jobs)
            engine.hooks = hooks
            engine.mergeChecks = mergeChecks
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
                if let f = sealCheck.failure { stop(f) }
                // What was read back came from this tape only if it is still mounted.
                if r.isSealed { checkBeforeNext() }
                if let why = result.stopped {
                    result.failedUnits.append((u.name, why))
                } else if r.isSealed {
                    // Sealed on tape is sealed: rows the catalogue cannot take now (another program
                    // holds it too long, the disk is full) are kept beside it and added later.
                    do { try catalog.addFiles(rows) }
                    catch {
                        do {
                            try catalog.keepForLater(rows)
                            result.warnings.append("\(u.name) is sealed on \(tape), but the catalogue could not take its files now (\(error)); they are kept and added at the next session or export.")
                        } catch let kept {
                            result.addUnresolved("\(u.name) is sealed on \(tape), but its files are not in the catalogue (\(error); \(kept)). The tape's own index lists them.")
                        }
                    }
                    result.sealedUnits.append(u.name)
                } else {
                    result.failedUnits.append((u.name, r.destinations.first?.failures.first?.description ?? "not sealed"))
                }
            } catch {
                if let f = watch.failure { stop(f); result.failedUnits.append((u.name, result.stopped!)) }
                else if case CopyError.cancelled = error { result.failedUnits.append((u.name, Self.stoppedWhy)) }
                else { result.failedUnits.append((u.name, "\(error)")) }
            }
        }
        self.engine = nil
        try? catalog.touch(tape)

        // The tape's own index of everything AlphaReplica knows is on it.
        checkBeforeNext()
        if result.stopped == nil {
            onEvent(.status("Writing the tape index"))
            try? CatalogExport.writeJSONL(tape: tape, catalog: catalog,
                                          to: root.appendingPathComponent("AlphaReplica", isDirectory: true).appendingPathComponent("\(TapeName.safeFileName(tape)).jsonl"))
        }

        // Unmounting writes LTFS's last index: a failure is the operator's to know.
        onEvent(.status("Unmounting \(tape): LTFS writes its index"))
        unmounted = true
        do { try driver.unmount(drive: drive) }
        catch { result.addUnresolved("\(tape) could not be unmounted from drive \(drive) (\(error)). It stays mounted; unmount it before taking the tape out, or LTFS's last index is not on it.") }
        // A stop may have left bytes in the bare mount point, on the Mac's own disk: said, never deleted.
        if result.stopped != nil, let problem = driver.bareMountPointProblem(drive: drive) { result.addUnresolved(problem) }
        return result
    }

    /// LTFS volume serial: 6 characters. Digits of the tape number, padded with the label's letters.
    static func serial(for tape: String) -> String { TapeFormat.serial(forName: tape) }
}

/// The check made right before a seal failed: why (read after the engine's run).
final class SealCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return first }
    func failed(_ e: Error) { lock.lock(); if first == nil { first = e }; lock.unlock() }
}

/// Checks the mount at most once a second (the driver's quick check: on LTFS two `stat`s and an
/// attribute LTFS answers from memory), and at the first call after `rearm`. A check that fails
/// stays failed: every later call throws it, and the session stops on it (`failure`).
final class MountWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private var failed: Error?
    private let checkNow: () throws -> Void
    init(check: @escaping () throws -> Void) { checkNow = check }
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return failed }
    /// The next call checks, however recent the last check.
    func rearm() { lock.lock(); last = .distantPast; lock.unlock() }
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if let failed { throw failed }
        guard Date().timeIntervalSince(last) >= 1 else { return }
        last = Date()
        do { try checkNow() } catch { failed = error; throw error }
    }
}

/// Restore files from tape and prove they are the bytes that were archived.
public enum TapeRestore {
    public struct Result: Sendable {
        public var copy: CopyResult
        /// Restored files whose hash differs from the catalogue's.
        public var catalogMismatches: [String]
        /// Restored, but something to know (the tape could not be unmounted, nor ejected…).
        public var warnings: [String] = []
        /// When the restore was asked to eject: what the drive said after the eject (nil: no eject
        /// was made — not asked, or the restore is not verified and the tape stays in the drive).
        public var ejected: TapeEject.Outcome?
        /// The restore's mount could not be unmounted: it is still there, this AlphaReplica's (Unmount
        /// on the drive's card). The tape is not ejected then.
        public var stillMounted: URL?
        /// Restored, but the catalogue does not list them (an item never catalogued: a stopped
        /// session, a read-back that failed): copied and checked against the tape only.
        public var notInCatalogue: [String] = []
        /// The catalogue lists them under what was asked, but they were not restored (not on the
        /// tape any more, or not readable).
        public var notRestored: [String] = []
        /// Restored and listed, but the catalogue has no hash for them (some Canister tapes):
        /// checked against the tape only.
        public var withoutHash = 0
        /// Paths were asked and nothing under them was found on the tape.
        public var nothingFound = false
        /// Verified: every file asked for came back, each one the catalogue knows with its hash, and
        /// nothing restored that the catalogue does not know (Fable's review, 2026-12-08: a folder
        /// restore reads everything in the folder, the catalogue must cover all of it).
        public var isVerified: Bool {
            copy.isSealed && !nothingFound && catalogMismatches.isEmpty && notInCatalogue.isEmpty && notRestored.isEmpty
        }
        public init(copy: CopyResult, catalogMismatches: [String]) { self.copy = copy; self.catalogMismatches = catalogMismatches }
    }

    /// A restore that failed and whose mount could not be unmounted either: both are said, and the
    /// mount (still this AlphaReplica's) is named so the drive's card offers Unmount.
    public struct StillMounted: Error, CustomStringConvertible {
        public var error: Error
        public var unmountError: Error
        public var tape: String, drive: String
        public var root: URL
        public var description: String {
            "\(error) — and \(tape) could not be unmounted from drive \(drive) (\(unmountError)): it stays mounted read-only; unmount it before taking the tape out."
        }
    }

    /// Whether a restore that failed (thrown, or not verified) ejects its tape all the same. Paul,
    /// 2026-12-08: no. The tape stays loaded in the drive, unmounted, so the restore can be tried
    /// again — from Cockpit too — without loading it back; only a verified restore ejects.
    public static let ejectAfterFailedRestore = false

    /// `paths` are relative to the tape root (files or folders). They land under `destination` with the same structure.
    /// One read-only mount (never the eject option). `eject`: once the restore is verified, the tape
    /// is ejected (`TapeDriver.eject`, identified: on LTFS one more mount, with its eject option) and
    /// the drive asked whether it came out (`Result.ejected`, without loading anything); a restore that
    /// throws or is not verified leaves the tape in the drive. `identified`: the caller read the
    /// tape's name from the drive seconds ago, so it is not read again before the restore's mount
    /// (that mount checks it: a different volume is not read). A cartridge ejected into the drive's
    /// mouth is loaded again only if it is the tape AlphaReplica ejected under this name
    /// (`TapeLook.prepareForJob`). `tookOver`: the caller took the drive over from its browse mount
    /// and holds it (only it passes true). `expected`: the files the restore is checked against when
    /// they do not come from the catalogue (a planner's volume consulted live, docs/bridge.md § 1c).
    public static func restore(paths: [String], tape: String, drive: String, driver: TapeDriver, catalog: TapeCatalog,
                               destination: URL, eject: Bool = false, identified: Bool = false, tookOver: Bool = false,
                               expected: [TapeCatalog.FileRow]? = nil,
                               onEvent: @escaping (CopyEvent) -> Void = { _ in }) throws -> Result {
        try TapeLook.prepareForJob(driver: driver, drive: drive, tape: tape, tookOver: tookOver)
        var result = try restoreClaimed(paths: paths, tape: tape, drive: drive, driver: driver, catalog: catalog,
                                        destination: destination, identified: identified, expected: expected, onEvent: onEvent)
        // The eject comes once the restore's claim is given back (an eject claims the drive exclusively).
        if eject { ejectIfDue(&result, tape: tape, drive: drive, driver: driver) }
        return result
    }

    /// After a restore: ejects the tape when the restore is verified (`ejectAfterFailedRestore`
    /// otherwise), then asks the drive whether it came out (`Result.ejected`). For a caller that held
    /// the drive around the restore (a browse mount handed over): it calls this once it let go.
    public static func ejectIfDue(_ result: inout Result, tape: String, drive: String, driver: TapeDriver) {
        guard result.isVerified || ejectAfterFailedRestore, result.stillMounted == nil else { return }
        do { result.ejected = try TapeEject.ejectAndLook(driver: driver, drive: drive, tape: tape, identified: true) }
        catch {
            result.ejected = .unknown("\(error)")
            result.warnings.append("\(tape) was not ejected from drive \(drive): \(error)")
        }
    }

    private static func restoreClaimed(paths: [String], tape: String, drive: String, driver: TapeDriver, catalog: TapeCatalog,
                                       destination: URL, identified: Bool, expected: [TapeCatalog.FileRow]?,
                                       onEvent: @escaping (CopyEvent) -> Void) throws -> Result {
        try driver.claim(drive: drive)
        defer { driver.release(drive: drive) }
        if !identified {
            let loaded = try driver.loadedTape(in: drive)
            guard loaded == tape else { throw TapeError("Insert \(tape) (the drive holds \(loaded ?? "a blank tape")).") }
        }
        // Read-only: a restore never writes to the tape.
        let root = try driver.mount(drive: drive, readOnly: true)
        var result: Result
        do { result = try restoreMounted(root: root, paths: paths, tape: tape, drive: drive, driver: driver, catalog: catalog, expected: expected, destination: destination, onEvent: onEvent) }
        catch {
            // The unmount's own failure is said with the restore's, never swallowed.
            do { try driver.unmount(drive: drive) } catch let u { throw StillMounted(error: error, unmountError: u, tape: tape, drive: drive, root: root) }
            throw error
        }
        do { try driver.unmount(drive: drive) }
        catch {
            result.stillMounted = root
            result.warnings.append("\(tape) could not be unmounted from drive \(drive) (\(error)). It stays mounted; unmount it before taking the tape out.")
        }
        return result
    }

    private static func restoreMounted(root: URL, paths: [String], tape: String, drive: String, driver: TapeDriver, catalog: TapeCatalog,
                                       expected given: [TapeCatalog.FileRow]?, destination: URL, onEvent: @escaping (CopyEvent) -> Void) throws -> Result {
        try driver.verifyMount(drive: drive, root: root, tape: tape, writable: false)
        let expected = try given ?? catalog.files(onTape: tape)
        let byPath = Dictionary(expected.map { (TapeCatalog.key($0.path), $0) }, uniquingKeysWith: { a, _ in a })
        // Hash with what the catalogue has: xxh128 for our tapes, xxh64 for Canister's.
        var algos: [HashAlgorithm] = [.xxh128]
        if expected.contains(where: { $0.xxh128 == nil && $0.xxh64 != nil }) { algos.append(.xxh64) }
        var o = CopyOptions(); o.algorithms = algos
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: root, destinations: [destination], options: o, include: paths), onEvent: onEvent)
        // Files read from a mount point the tape has left would come from a folder on the Mac's disk.
        do { try driver.verifyMount(drive: drive, root: root, tape: tape, writable: false) }
        catch { throw TapeError("The restore stopped and nothing it copied is verified: \(error)") }
        var mismatches: [String] = [], unlisted: [String] = [], withoutHash = 0
        for (path, h) in r.sourceHashes {
            guard let row = byPath[TapeCatalog.key(path)] else {
                if !CanisterImport.noise.contains((path as NSString).lastPathComponent) { unlisted.append(path) }
                continue
            }
            if let want = row.xxh128, let got = h[.xxh128] { if want != got { mismatches.append(path) } }
            else if let want = row.xxh64, let got = h[.xxh64] { if !XXH64Forms.same(expected: want, computed: got) { mismatches.append(path) } }
            else { withoutHash += 1 }
        }
        // What the catalogue lists under what was asked and did not come back (files every copy
        // leaves out — ascmhl/, .DS_Store, ._* — are not expected).
        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise)
        let wanted = paths.map { TapeCatalog.key($0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }.filter { !$0.isEmpty }
        let restored = Set(r.sourceHashes.keys.map(TapeCatalog.key))
        let missing = expected.map { TapeCatalog.key($0.path) }.filter { p in
            wanted.contains { p == $0 || p.hasPrefix($0 + "/") } && !restored.contains(p) && !ignore.isIgnored(relativePath: p, isDirectory: false)
        }
        var result = Result(copy: r, catalogMismatches: mismatches.sorted())
        result.notInCatalogue = unlisted.sorted()
        result.notRestored = missing.sorted()
        result.withoutHash = withoutHash
        result.nothingFound = !wanted.isEmpty && r.fileCount == 0
        return result
    }
}

/// The catalogue in an open, stable form for other tools (Cockpit, a MAM, a script).
/// One JSON object per line: {"tape","path","size","mtime","xxh64","xxh128"}.
public enum CatalogExport {
    /// Origins the export leaves out: tapes imported from a planner (docs/bridge.md § 1b).
    public static let notExported: Set<String> = ["cockpit"]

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

    /// `<folder>/tapes/<TAPE>.jsonl` for every tape, then `<folder>/tapes.json` (the list, with each
    /// tape's `formatted` date when known), then `<folder>/erased.json` (tapes AlphaReplica erased
    /// under another name), then the `.jsonl` no tape claims any more (a tape erased or removed) are
    /// deleted — unless the catalogue lists no tape at all: a new or wrong catalogue must not empty
    /// an export folder, so it deletes nothing and leaves an existing `tapes.json` and `erased.json`
    /// as they are (it writes them only where there are none). One export at a time, app and CLI
    /// alike (`<folder>/.export.lock`).
    public static func exportAll(catalog: TapeCatalog, to folder: URL) throws -> Int {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tapes", isDirectory: true), withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent(".export.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw TapeError("Cannot open the export lock in \(folder.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }   // closing releases the lock
        while flock(fd, LOCK_EX) != 0 { guard errno == EINTR else { throw TapeError("Cannot lock the export: \(String(cString: strerror(errno)))") } }

        _ = try? catalog.addPending()
        // Tapes imported from a planner's catalogue are the planner's own (docs/bridge.md § 1b).
        let tapes = try catalog.tapes().filter { !CatalogExport.notExported.contains($0.origin) }
        // Names come from tapes and Canister catalogues: one safe file name each, never a path.
        var claimed: Set<String> = []
        for t in tapes {
            let name = "\(TapeName.safeFileName(t.name)).jsonl"
            claimed.insert(name)
            try writeJSONL(tape: t.name, catalog: catalog, to: folder.appendingPathComponent("tapes/\(name)"))
        }
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        let list = folder.appendingPathComponent("tapes.json"), erased = folder.appendingPathComponent("erased.json")
        let fm = FileManager.default
        if !tapes.isEmpty || !fm.fileExists(atPath: list.path) { try e.encode(tapes).write(to: list, options: .atomic) }
        if !tapes.isEmpty || !fm.fileExists(atPath: erased.path) { try e.encode(try catalog.erasedTapes()).write(to: erased, options: .atomic) }
        guard !tapes.isEmpty else { return 0 }
        let dir = folder.appendingPathComponent("tapes", isDirectory: true)
        for n in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasSuffix(".jsonl") && !claimed.contains(n) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
        }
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
