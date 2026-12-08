import Foundation
import ReplicaHash
import ReplicaEngine

/// *Duplicate* (SPEC § 3.8 step 5, docs/bridge.md § 5): the same items on two tapes, one per drive.
/// The source is read once and written to both drives in step (one copy job, one destination per
/// tape, as OFFLOAD writes several disks); then both tapes are read back and each is sealed on its
/// own. Both tapes are identified and checked for room before a byte is written on either. Once
/// writing, a tape that fails (its mount checks fail, its writes fail) is dropped and the other one
/// is finished, read back and sealed: the result says, per tape, what is sealed and what is not.
///
/// The checks are `write`'s, per tape: the full one (`verifyMount`, retried) before each item, before
/// the index and before each seal; the quick one (`verifyMountQuickly`) about every second while
/// writing, through a `MountWatch` per tape. A watch that fails never stops the other tape: the
/// engine's `destinationGate` drops that tape's destination for the rest of the job.
extension TapeSession {
    /// A tape and the drive it is in.
    public struct Target: Equatable, Sendable {
        public var tape: String
        public var drive: String
        /// A blank tape in that drive may be formatted under `tape`.
        public var formatIfBlank: Bool
        public init(tape: String, drive: String, formatIfBlank: Bool = false) {
            self.tape = tape; self.drive = drive; self.formatIfBlank = formatIfBlank
        }
    }

    /// One `Result` per target, in the order given.
    public struct DuplicateResult: Sendable {
        public var results: [Result]
        public var drives: [String]
        /// Items sealed on every tape: archived (an item counts only when it is sealed on both).
        public var sealedOnAll: [String] {
            guard let first = results.first else { return [] }
            return first.sealedUnits.filter { u in results.allSatisfy { $0.sealedUnits.contains(u) } }
        }
        public var isComplete: Bool { results.allSatisfy(\.isComplete) }
        /// Every item sealed on both tapes, nothing left unresolved on either.
        public var isClean: Bool { results.allSatisfy(\.isClean) }
    }

    /// Writes `units` on both `targets` at once. Throws, with nothing written on either tape, when a
    /// drive cannot be taken, a tape is not the one named (or blank without `formatIfBlank`), a
    /// tape lacks room for every item (a blank one: its generation's nominal room, before any format),
    /// or the tapes are of two generations (unless `mixedGenerations`). A blank tape formatted before
    /// a later refusal is named in the error.
    public func writeDuplicate(units: [Unit], targets: [Target], generation: Int?, options: CopyOptions,
                               allowedSourceRoots: [String] = [], mixedGenerations: Bool = false,
                               onEvent: @escaping (Event) -> Void = { _ in }) throws -> DuplicateResult {
        guard targets.count == 2 else { throw TapeError("A duplicate writes two tapes, one per drive (\(targets.count) given).") }
        guard Set(targets.map(\.drive)).count == 2 else { throw TapeError("A duplicate needs two different drives.") }
        guard Set(targets.map(\.tape)).count == 2 else { throw TapeError("A duplicate needs two different tapes.") }
        for t in targets where !TapeName.isSafe(t.tape) {
            throw TapeError("“\(TapeName.safeFileName(t.tape))” cannot be used as a tape name (no /, \\, :, control characters or leading dot).")
        }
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
        if let why = TapeItems.conflicts(in: units).first { throw TapeError("\(why) Nothing was written on either tape.") }
        // A merged item's folders, looked at again before a drive is touched (names and sizes).
        guard recheckMerged(&units, refused: &refused, options: options, onEvent: onEvent) else {
            let stopped = refused + units.map { ($0.name, Self.stoppedWhy) }
            return DuplicateResult(results: targets.map { Result(tape: $0.tape, sealedUnits: [], failedUnits: stopped, copyResults: []) }, drives: targets.map(\.drive))
        }
        var results = targets.map { Result(tape: $0.tape, sealedUnits: [], failedUnits: refused, copyResults: []) }
        let n = targets.count
        if units.isEmpty { return DuplicateResult(results: results, drives: targets.map(\.drive)) }

        // A cartridge ejected into a drive's mouth is loaded again only if it is that target's tape.
        for t in targets { try TapeLook.prepareForJob(driver: driver, drive: t.drive, tape: t.formatIfBlank ? nil : t.tape, tookOver: tookOver.contains(t.drive)) }
        // Both drives are this session's from the first look to the last write.
        try driver.claim(drive: targets[0].drive)
        defer { driver.release(drive: targets[0].drive) }
        try driver.claim(drive: targets[1].drive)
        defer { driver.release(drive: targets[1].drive) }
        let baseHooks = driver.copyHooks(for: targets.map(\.drive))

        // Identified, both, before anything is written or formatted: the right tape (or a blank one
        // that may be formatted), room for everything.
        let needed = units.reduce(UInt64(0)) { $0 + $1.bytes }
        // Each tape's generation: the one given, else its name's. Two generations in one duplicate
        // only when asked (`mixedGenerations`): the second copy of an archive is expected to be the
        // first one's twin.
        let gens = targets.map { generation ?? TapeName.generation($0.tape) }
        if !mixedGenerations, let a = gens[0], let b = gens[1], a != b {
            throw TapeError("\(targets[0].tape) is LTO-\(a) and \(targets[1].tape) LTO-\(b): a duplicate writes two tapes of one generation. Nothing was written on either tape.")
        }
        /// Room is counted whole: LTFS never gives room back, so what an earlier, stopped attempt left
        /// on a tape is not counted off what the items need (a file already there at full size is not
        /// written again, so the count errs on the safe side).
        func noRoom(_ tape: String, _ free: UInt64, _ when: String) -> TapeError {
            TapeError("\(tape) has \(ByteCount.format(free)) left\(when), the items need \(ByteCount.format(needed)) (counted whole: what an earlier, stopped attempt left on a tape still takes its room). Nothing was written on either tape.")
        }
        var blank = [Bool](repeating: false, count: n)
        for (i, t) in targets.enumerated() {
            onEvent(.status("Checking the tape in drive \(t.drive)"))
            let info = try driver.tapeInfo(in: t.drive)
            guard let name = info?.name else {
                guard t.formatIfBlank else { throw TapeError("The tape in drive \(t.drive) is blank. Format it as \(t.tape) first. Nothing was written on either tape.") }
                blank[i] = true
                continue
            }
            // The name comes from the tape itself; it is only compared, never used as a path.
            guard name == t.tape else { throw TapeError("Drive \(t.drive) holds \(name), not \(t.tape). Insert \(t.tape). Nothing was written on either tape.") }
            if let free = info?.usableFree, needed > free { throw noRoom(t.tape, free, "") }
        }
        // A blank tape's room is known only once it is formatted: the items are checked against its
        // generation's nominal room first, so a plan that cannot fit formats nothing.
        for (i, t) in targets.enumerated() where blank[i] {
            if let g = gens[i], LTOGeneration.capacity[g] != nil, needed > LTOGeneration.usable(g) {
                throw TapeError("The items need \(ByteCount.format(needed)), more than a new LTO-\(g) tape holds (\(ByteCount.format(LTOGeneration.usable(g)))). Nothing was formatted or written.")
            }
        }
        var formatWarnings: [[String]] = Array(repeating: [], count: n)
        var formatted: [String] = []
        /// A refusal after a format says which tapes it formatted: they are new, empty LTFS volumes now.
        func withFormatted(_ error: Error) -> Error {
            formatted.isEmpty ? error : TapeError("\(error) \(formatted.joined(separator: " and ")) \(formatted.count == 1 ? "was" : "were") formatted (empty, in the catalogue).")
        }
        for (i, t) in targets.enumerated() where blank[i] {
            onEvent(.status("Formatting \(t.tape) in drive \(t.drive)"))
            // Identified again under the claim: formatted only if it is still blank.
            do {
                formatWarnings[i] = try TapeFormatting.format(TapeFormat(name: t.tape, serial: Self.serial(for: t.tape)), drive: t.drive, driver: driver,
                                                              catalog: catalog, generation: gens[i], confirmed: nil, askFirst: false)
            } catch { throw withFormatted(error) }
            formatted.append(t.tape)
            if let free = try driver.tapeInfo(in: t.drive)?.usableFree, needed > free {
                throw withFormatted(noRoom(t.tape, free, " once formatted"))
            }
        }
        for (i, t) in targets.enumerated() {
            try catalog.upsertTape(t.tape, generation: gens[i], capacity: gens[i].flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: "replica")
            results[i].warnings += formatWarnings[i]
        }
        if let added = try? catalog.addPending(), added > 0 { onEvent(.status("\(added) files sealed in an earlier session added to the catalogue")) }

        // Both mounted for writing; each unmounted at the end (on an early throw, here: only the
        // drives this session mounted — a mount that was refused may be another process's).
        var roots: [URL] = []
        var mounted: [String] = []
        var unmounted = false
        defer { if !unmounted { for d in mounted { try? driver.unmount(drive: d) } } }
        for t in targets {
            onEvent(.status("Mounting \(t.tape) in drive \(t.drive)"))
            do { roots.append(try driver.mount(drive: t.drive)) }
            catch { throw withFormatted(error) }
            mounted.append(t.drive)
        }
        let tries = max(1, mountTries), pause = mountRetryPause
        func retried(_ check: () throws -> Void) throws {
            for attempt in 1... {
                do { return try check() } catch {
                    if attempt >= tries { throw error }
                    Thread.sleep(forTimeInterval: pause)
                }
            }
        }
        let checks: [() throws -> Void] = targets.indices.map { i in
            { try retried { try self.driver.verifyMount(drive: targets[i].drive, root: roots[i], tape: targets[i].tape, writable: true) } }
        }
        for c in checks { try c() }
        let watches = targets.indices.map { i in
            MountWatch { try retried { try self.driver.verifyMountQuickly(drive: targets[i].drive, root: roots[i], tape: targets[i].tape) } }
        }
        /// Why each tape stopped (nil: still written). Read by the engine's threads through the gate.
        let stoppedBox = StopBox(n)
        func stop(_ i: Int, _ why: String) {
            if stoppedBox.set(i, why) { onEvent(.status("\(targets[i].tape) in drive \(targets[i].drive) stopped: \(why)")) }
        }
        var hooks = baseHooks ?? CopyTestHooks()
        let previous = hooks.beforeChunk
        hooks.beforeChunk = { path, offset in
            try previous?(path, offset)
            // A tape whose watch fails is dropped (the gate), never the other: only when no tape is
            // left does the item stop.
            var alive = 0
            for (i, w) in watches.enumerated() where stoppedBox.reason(i) == nil {
                if (try? w.check()) != nil { alive += 1 }
            }
            if alive == 0, let f = watches.compactMap(\.failure).first { throw f }
        }
        // The gate asks the watch too (at an item's first ask, then at most once a second): the
        // read-back pass reads no source chunk, so without it a tape that left during the read-back
        // would be seen only after the engine wrote its seal (on LTFS: into the bare mount point).
        hooks.destinationGate = { i in
            if let why = stoppedBox.reason(i) { return why }
            if (try? watches[i].check()) == nil { return watches[i].failure.map { "\($0)" } ?? "the tape's mount check failed" }
            return nil
        }
        // Right before each seal on tape `i`: one fresh full check (the watch cannot cover the
        // read-back's last second); a failure stops that tape, and the other is sealed.
        hooks.beforeSeal = { i in
            if let why = stoppedBox.reason(i) { return why }
            if let f = watches[i].failure { stop(i, "\(f)"); return "\(f)" }
            do { try checks[i](); return nil } catch { stop(i, "\(error)"); return "\(error)" }
        }

        /// Before an item or a seal on tape `i`: a failed watch stops it (never asked again), else the full check.
        func checkBeforeNext(_ i: Int) {
            guard stoppedBox.reason(i) == nil else { return }
            if let f = watches[i].failure { stop(i, "\(f)"); return }
            do { try checks[i]() } catch { stop(i, "\(error)") }
        }

        // A non-blank tape the catalogue knows nothing of: its files read from its LTFS index first.
        for (i, t) in targets.enumerated() where !blank[i] {
            guard try catalog.files(onTape: t.tape).isEmpty else { continue }
            let before: [TapeCatalog.FileRow]
            do { before = try TapeIndexer(root: roots[i], tape: t.tape, verify: checks[i]).list() }
            catch { throw TapeError("The files already on \(t.tape) could not be listed (\(error)); nothing was written on either tape.") }
            guard !before.isEmpty else { continue }
            onEvent(.status("\(t.tape) holds \(before.count) file\(before.count == 1 ? "" : "s") the catalogue does not know: reading them from its index"))
            do { try catalog.addFiles(before, mode: .keepKnown) }
            catch {
                try? catalog.keepForLater(before, mode: .keepKnown)
                results[i].warnings.append("The files already on \(t.tape) could not be catalogued now (\(error)); they are kept and added later.")
            }
        }

        var opts = options
        opts.verification = .readBack
        // Two drives fed from one read: deeper read-ahead, flushes once before read-back.
        opts.readAheadBytes = max(opts.readAheadBytes, 1 << 30)
        opts.flushEachFile = false
        opts.prefetchFiles = max(opts.prefetchFiles, 4)
        if !opts.algorithms.contains(.xxh64) { opts.algorithms.append(.xxh64) }

        let jobs: Journal
        var scratch: URL?
        if let j = journal { jobs = j } else {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replica-tape-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            scratch = dir
            jobs = try Journal(url: dir.appendingPathComponent("session.sqlite"))
        }
        defer { if let d = scratch { try? FileManager.default.removeItem(at: d) } }

        func failed(_ u: Unit, on i: Int, _ why: String) {
            if !results[i].failedUnits.contains(where: { $0.unit == u.name }) { results[i].failedUnits.append((u.name, why)) }
        }
        func failedEverywhere(_ u: Unit, _ why: String) { for i in 0..<n { failed(u, on: i, why) } }

        var written: [(unit: Unit, spec: CopyJobSpec, dests: [URL], on: Set<Int>)] = []
        var writeOnly = opts
        writeOnly.verification = .sizeOnly
        let hold = holdFullSpeed ? FullSpeedHold() : nil
        defer { hold?.stop() }
        if hold?.start() == true { onEvent(.status("Keeping the Mac at full speed while writing")) }
        // A merged item's other copies found the same while written are not read again at its read-back.
        let mergeChecks = MergeChecks()

        for u in units {
            if cancelled { failedEverywhere(u, Self.stoppedWhy); continue }
            for i in 0..<n { checkBeforeNext(i) }
            for i in 0..<n { if let why = stoppedBox.reason(i) { failed(u, on: i, why) } }
            var dests: [URL] = []
            var on = Set<Int>()
            for i in 0..<n {
                do { dests.append(try TapePath.destination(for: u.pathOnTape, root: roots[i])); if stoppedBox.reason(i) == nil { on.insert(i) } }
                catch { dests.append(roots[i].appendingPathComponent(u.pathOnTape)); failed(u, on: i, "\(error)") }
            }
            // A tape this item cannot go on is closed to it from the start (the gate), the other written.
            let closed = Set(0..<n).subtracting(on)
            if on.isEmpty { continue }
            for w in watches { w.rearm() }
            onEvent(.status("Writing \(u.name) to \(on.sorted().map { targets[$0].tape }.joined(separator: " and "))"))
            let engine = CopyEngine(journal: jobs)
            engine.mergeChecks = mergeChecks
            var itemHooks = hooks
            itemHooks.destinationGate = { i in closed.contains(i) ? "not written on this tape" : hooks.destinationGate?(i) }
            engine.hooks = itemHooks
            self.engine = engine
            var spec = CopyJobSpec(source: u.source, destinations: dests, options: TapeMerge.options(writeOnly, for: u), mergedSources: u.merged)
            do {
                let r = try engine.run(spec) { onEvent(.unit(u.name, $0)) }
                for i in on {
                    if let f = watches[i].failure { stop(i, "\(f)") }
                    if let why = stoppedBox.reason(i) { failed(u, on: i, why); on.remove(i); continue }
                    if let why = r.destinations[i].failures.first, r.destinations[i].state != .copied {
                        onEvent(.status("\(u.name) on \(targets[i].tape): written with errors (\(why.description)); read-back decides"))
                    }
                }
                spec.options = TapeMerge.options(opts, for: u)
                if !on.isEmpty { written.append((u, spec, dests, on)) }
            } catch {
                // Every tape left (the watches) or the source failed: the item fails where it was written.
                for i in on {
                    if let f = watches[i].failure { stop(i, "\(f)"); failed(u, on: i, "\(f)") }
                    else if case CopyError.cancelled = error { failed(u, on: i, Self.stoppedWhy) }
                    else { failed(u, on: i, "\(error)") }
                }
            }
        }
        hold?.stop()

        // Each tape's index of what was just written, before reading back (see `write`).
        for i in 0..<n where !cancelled && written.contains(where: { $0.on.contains(i) }) {
            checkBeforeNext(i)
            guard stoppedBox.reason(i) == nil else { continue }
            onEvent(.status("Writing the LTFS index of \(targets[i].tape)"))
            do { try driver.syncIndex(drive: targets[i].drive) }
            catch { stop(i, "LTFS did not write the index of what was just written (\(error)). Nothing written on \(targets[i].tape) in this session is sealed or catalogued. Write it again.") }
        }

        for w in written {
            if cancelled { for i in w.on { failed(w.unit, on: i, Self.stoppedWhy) }; continue }
            for i in w.on { checkBeforeNext(i) }
            var on = w.on
            for i in w.on { if let why = stoppedBox.reason(i) { failed(w.unit, on: i, why); on.remove(i) } }
            if on.isEmpty { continue }
            for x in watches { x.rearm() }
            onEvent(.status("Reading back \(w.unit.name) from \(on.sorted().map { targets[$0].tape }.joined(separator: " and "))"))
            let closed = Set(0..<n).subtracting(on)
            let engine = CopyEngine(journal: jobs)
            engine.mergeChecks = mergeChecks
            var itemHooks = hooks
            itemHooks.destinationGate = { i in closed.contains(i) ? "not on this tape" : hooks.destinationGate?(i) }
            engine.hooks = itemHooks
            self.engine = engine
            do {
                let r = try engine.run(w.spec) { onEvent(.unit(w.unit.name, $0)) }
                for i in on {
                    // A watch that failed during the read-back (the gate saw it): the tape stops,
                    // with the watch's own reason rather than the engine's "io —" failure.
                    if let f = watches[i].failure { stop(i, "\(f)") }
                    let dest = w.dests[i]
                    if (r.destinations[i].state == .sealed) { checkBeforeNext(i) }
                    if let why = stoppedBox.reason(i) { failed(w.unit, on: i, why); continue }
                    guard (r.destinations[i].state == .sealed) else {
                        failed(w.unit, on: i, r.destinations[i].failures.first?.description ?? "not sealed")
                        continue
                    }
                    results[i].copyResults.append(r)
                    let rows = r.sourceHashes.map { path, h in
                        TapeCatalog.FileRow(tape: targets[i].tape, path: w.unit.pathOnTape + "/" + path,
                                            size: FileIO2.size(dest.appendingPathComponent(path)) ?? 0,
                                            modified: (try? dest.appendingPathComponent(path).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                                            xxh64: h[.xxh64], xxh128: h[.xxh128])
                    }
                    do { try catalog.addFiles(rows) }
                    catch {
                        do {
                            try catalog.keepForLater(rows)
                            results[i].warnings.append("\(w.unit.name) is sealed on \(targets[i].tape), but the catalogue could not take its files now (\(error)); they are kept and added at the next session or export.")
                        } catch let kept {
                            results[i].addUnresolved("\(w.unit.name) is sealed on \(targets[i].tape), but its files are not in the catalogue (\(error); \(kept)). The tape's own index lists them.")
                        }
                    }
                    results[i].sealedUnits.append(w.unit.name)
                }
            } catch {
                for i in on {
                    if let f = watches[i].failure { stop(i, "\(f)"); failed(w.unit, on: i, "\(f)") }
                    else if case CopyError.cancelled = error { failed(w.unit, on: i, Self.stoppedWhy) }
                    else { failed(w.unit, on: i, "\(error)") }
                }
            }
        }
        self.engine = nil

        for (i, t) in targets.enumerated() {
            try? catalog.touch(t.tape)
            checkBeforeNext(i)
            if stoppedBox.reason(i) == nil {
                onEvent(.status("Writing the tape index of \(t.tape)"))
                try? CatalogExport.writeJSONL(tape: t.tape, catalog: catalog,
                                              to: roots[i].appendingPathComponent("AlphaReplica", isDirectory: true).appendingPathComponent("\(TapeName.safeFileName(t.tape)).jsonl"))
            }
            results[i].stopped = stoppedBox.reason(i)
        }
        unmounted = true
        for (i, t) in targets.enumerated() {
            onEvent(.status("Unmounting \(t.tape): LTFS writes its index"))
            do { try driver.unmount(drive: t.drive) }
            catch { results[i].addUnresolved("\(t.tape) could not be unmounted from drive \(t.drive) (\(error)). It stays mounted; unmount it before taking the tape out, or LTFS's last index is not on it.") }
            if results[i].stopped != nil, let problem = driver.bareMountPointProblem(drive: t.drive) { results[i].addUnresolved(problem) }
        }
        return DuplicateResult(results: results, drives: targets.map(\.drive))
    }
}

/// Why each tape of a duplicate stopped, read from the engine's threads.
final class StopBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String?]
    init(_ n: Int) { reasons = Array(repeating: nil, count: n) }
    func reason(_ i: Int) -> String? { lock.lock(); defer { lock.unlock() }; return reasons[i] }
    /// True the first time a reason is set.
    @discardableResult func set(_ i: Int, _ why: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard reasons[i] == nil else { return false }
        reasons[i] = why
        return true
    }
}
