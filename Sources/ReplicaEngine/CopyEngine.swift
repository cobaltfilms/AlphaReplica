import Foundation
import ReplicaHash
import ReplicaMHL

/// Copies one source to N destinations, reading the source once.
///
/// Pipeline per file: the source is read in large uncached chunks into a ring of
/// buffers (two, or as many as `readAheadBytes` allows); while earlier chunks are
/// hashed (each algorithm on its own thread) and written to every destination in
/// parallel, in order, the next ones are read.
/// A destination that fails drops out for that file without stopping the others; a step that fails
/// there (a share whose server drops the session) is tried again first (`DestinationRetry`).
///
/// After the copy: every destination is read back from the medium (in
/// parallel, one thread per destination) and compared to the source hash; a
/// mismatch is copied again once (heal); a destination with no failures is
/// *sealed* — an ASC MHL generation is appended to its `ascmhl/` history,
/// carrying over the source's own history if the card had one.
public final class CopyEngine {
    public let journal: Journal?
    public var hooks = CopyTestHooks()
    private let cancelled = Locked(false)

    /// A merged job's other copies already found the same (`MergedCopies`), shared by the runs of
    /// one item (a tape session's write and read-back): a copy unchanged since is not read again.
    public var mergeChecks: MergeChecks?

    public init(journal: Journal?) { self.journal = journal }

    public func cancel() {
        cancelled.with { $0 = true }
        readingAhead.get?.stop()                     // a file being read ahead is not waited for
    }
    /// The files read ahead for the run going on, stopped by `cancel`.
    private let readingAhead = Locked<FilePrefetcher?>(nil)
    private var isCancelled: Bool { cancelled.get }

    // MARK: Scan

    struct SourceFile {
        let path: String
        let size: UInt64
        let modified: Date?
        let created: Date?
        /// The folder it is read from when it is not the job's `source` (a merged job).
        var root: URL? = nil
        /// A merged job: the other folders holding a file at this path, of this size. Each is hashed
        /// while the file is copied from `root`, and must give the same hash (`MergedCopies`).
        var others: [URL] = []
    }

    struct Scan {
        var files: [SourceFile] = []
        var directories: [String: Date?] = [:]
        var bytes: UInt64 { files.reduce(0) { $0 + $1.size } }
    }

    func scan(_ source: URL, options: CopyOptions, warn: (String) -> Void) throws -> Scan {
        var s = Scan()
        var empty: [String] = []
        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + options.extraIgnorePatterns)
        try FileScan.walk(root: source, ignore: ignore) { rel, isDir, v in
            if isDir { s.directories[rel] = v.contentModificationDate }
            else {
                let size = UInt64(v.fileSize ?? 0)
                // Hidden marker files (.take_folder, .lock…) are legitimately empty; a 0-byte clip is not.
                let name = (rel as NSString).lastPathComponent
                if size == 0 && !name.hasPrefix(".") { empty.append(rel) }
                s.files.append(SourceFile(path: rel, size: size, modified: v.contentModificationDate, created: v.creationDate))
            }
        }
        if !empty.isEmpty {
            let shown = empty.prefix(3).joined(separator: ", ")
            warn("\(empty.count) empty file\(empty.count == 1 ? "" : "s") (0 bytes): \(shown)\(empty.count > 3 ? ", …" : ""). A card ejected without unmounting often leaves files like this; they are copied as they are.")
        }
        return s
    }

    // MARK: Run

    /// Run (or resume) a job. With a journal, a job id seen before resumes:
    /// files already copied and still present are not read from the source again.
    public func run(_ spec: CopyJobSpec, onEvent: @escaping (CopyEvent) -> Void = { _ in }) throws -> CopyResult {
        let started = Date()
        let opt = spec.options
        let fm = FileManager.default
        guard !spec.destinations.isEmpty else { throw CopyError.noDestinations }
        for src in spec.allSources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue else { throw CopyError.sourceMissing(src) }
            let srcPath = src.standardizedFileURL.path
            for d in spec.destinations where (d.standardizedFileURL.path + "/").hasPrefix(srcPath + "/") {
                throw CopyError.destinationInsideSource(d)
            }
        }
        /// The folder a file is read from: its own in a merged job, else the source.
        func root(_ f: SourceFile) -> URL { f.root ?? spec.source }

        var warnings: [String] = []
        let warn: (String) -> Void = { warnings.append($0); onEvent(.warning($0)) }

        try journal?.saveJob(spec, state: .running)
        let already = (try journal?.copiedFiles(job: spec.id)) ?? [:]

        onEvent(.phase(.scanning))
        var scan = try scan(spec.source, options: opt, warn: warn)
        // A merged job: the other folders' files laid over the first's. A path already there is read
        // from the folder before, and the same path in each later folder is hashed while it is copied
        // (`others`): what the folders hold now decides, not what a comparison saw earlier. Two sizes
        // at one path, or a file where another folder has a folder, are not archived at all.
        var mergeProblems: [(path: String, detail: String)] = []
        if !spec.mergedSources.isEmpty {
            var index = Dictionary(scan.files.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { a, _ in a })
            var dirRoot = Dictionary(scan.directories.keys.map { ($0, spec.source) }, uniquingKeysWith: { a, _ in a })
            for more in spec.mergedSources {
                let other = try self.scan(more, options: opt, warn: warn)
                for var f in other.files {
                    if let i = index[f.path] {
                        let first = scan.files[i]
                        if first.size != f.size {
                            mergeProblems.append((f.path, "differs between \(root(first).path) (\(first.size) bytes) and \(more.path) (\(f.size) bytes): not archived"))
                        } else { scan.files[i].others.append(more) }
                    } else {
                        f.root = more
                        index[f.path] = scan.files.count
                        scan.files.append(f)
                    }
                }
                for (dir, date) in other.directories where scan.directories[dir] == nil { scan.directories[dir] = date; dirRoot[dir] = more }
            }
            for f in scan.files {
                if let d = dirRoot[f.path] { mergeProblems.append((f.path, "a file in \(root(f).path), a folder in \(d.path): not archived")) }
            }
            let refused = Set(mergeProblems.map(\.path))
            scan.files.removeAll { refused.contains($0.path) }
        }
        if let include = spec.include {
            let wanted = include.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            func inside(_ p: String) -> Bool { wanted.contains { p == $0 || p.hasPrefix($0 + "/") } }
            func ancestor(_ p: String) -> Bool { wanted.contains { $0.hasPrefix(p + "/") } }
            scan.files = scan.files.filter { inside($0.path) }
            scan.directories = scan.directories.filter { inside($0.key) || ancestor($0.key) }
            let found = Set(scan.files.map(\.path))
            for w in wanted where !found.contains(w) && !scan.files.contains(where: { $0.path.hasPrefix(w + "/") }) {
                warn("\(w) is not on the source")
            }
        }
        hooks.afterScan?(&scan)
        // The card's own ascmhl/ history is outside input: if it cannot be read safely, the copy goes on
        // without it (read-back still verifies every file) and the operator is told why.
        var sourceHistory: MHLHistory?
        /// The folder whose history that is (a merged job's message names it).
        var historyRoot = spec.source
        // A merged item carries the history of the first of its folders that has one (`TapeMerge`
        // refuses two folders that both have one).
        do {
            for src in spec.allSources {
                let h = try MHLHistory.load(root: src)
                if !h.isEmpty || src == spec.allSources.last { sourceHistory = h; historyRoot = src; break }
            }
        }
        catch { warn("The source's ascmhl/ history was not used (\(error)). The copy is verified by read-back as usual and starts a new history.") }
        let recorded = sourceHistory?.latestEntries() ?? [:]

        let nDest = spec.destinations.count
        var failures = Array(repeating: [FileFailure](), count: nDest)
        var deadDest = Array(repeating: false, count: nDest)
        var healed = Array(repeating: [String](), count: nDest)
        func fail(_ d: Int, _ f: FileFailure) { failures[d].append(f); onEvent(.fileFailed(destination: d, f)) }
        /// The destinations the gate (`hooks.destinationGate`) now closes are dropped for the rest of the job.
        let gate = hooks.destinationGate
        func applyGate() {
            guard let gate else { return }
            for d in 0..<nDest where !deadDest[d] {
                if let why = gate(d) { deadDest[d] = true; fail(d, FileFailure(path: "", kind: .io, detail: why)) }
            }
        }
        // A merged job's paths that cannot be one file (see the scan): failed on every destination.
        for p in mergeProblems { for d in 0..<nDest { fail(d, FileFailure(path: p.path, kind: .conflict, detail: p.detail)) } }

        // Space check, before writing anything.
        for (d, dest) in spec.destinations.enumerated() {
            let present = scan.files.reduce(UInt64(0)) { acc, f in
                acc + (FileIO.fileSize(dest.appendingPathComponent(f.path)) == f.size ? f.size : 0)
            }
            let need = scan.bytes - present
            if let free = FileIO.availableBytes(at: dest), free < need {
                deadDest[d] = true
                fail(d, FileFailure(path: "", kind: .noSpace,
                                    detail: "needs \(ByteCount.format(need)), \(ByteCount.format(free)) free"))
            }
        }

        // Names a destination cannot keep apart (A001.MOV beside a001.mov on a case-insensitive
        // volume, NFC beside NFD everywhere) are refused before anything is written: copying
        // both would make one overwrite the other.
        var blocked = Array(repeating: Set<String>(), count: nDest)
        var collisionVerdicts: [Bool: [(path: String, detail: String)]] = [:]
        for (d, dest) in spec.destinations.enumerated() where !deadDest[d] {
            let insensitive = !PathCollisions.isCaseSensitive(dest)
            if collisionVerdicts[insensitive] == nil {
                collisionVerdicts[insensitive] = PathCollisions.blocked(files: scan.files.map(\.path), directories: Array(scan.directories.keys),
                                                                        caseInsensitive: insensitive)
            }
            for b in collisionVerdicts[insensitive] ?? [] {
                blocked[d].insert(b.path)
                fail(d, FileFailure(path: b.path, kind: .conflict, detail: b.detail))
            }
        }
        let liveAtStart = (0..<nDest).filter { !deadDest[$0] }
        func blockedEverywhere(_ p: String) -> Bool { !liveAtStart.isEmpty && liveAtStart.allSatisfy { blocked[$0].contains(p) } }

        var progress = CopyProgress(phase: .copying, currentFile: nil, totalBytes: scan.bytes, totalFiles: scan.files.count,
                                    sourceBytesRead: 0, destinationBytes: Array(repeating: 0, count: nDest), filesDone: 0)
        let throttle = Throttle(interval: 0.1)
        func emit(force: Bool = false) { if force || throttle.ready() { onEvent(.progress(progress)) } }

        applyGate()
        // Directories first, so empty ones exist too.
        for (d, dest) in spec.destinations.enumerated() where !deadDest[d] {
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                for dir in scan.directories.keys.sorted() {
                    try fm.createDirectory(at: dest.appendingPathComponent(dir), withIntermediateDirectories: true)
                }
            } catch {
                deadDest[d] = true
                fail(d, FileFailure(path: "", kind: .io, detail: "cannot create folders: \(error.localizedDescription)"))
            }
        }

        // MARK: copy phase
        onEvent(.phase(.copying))
        var sourceHashes: [String: [HashAlgorithm: String]] = [:]
        // What each destination already sealed under its own ascmhl/: a file it sealed is never
        // replaced by a different one, and incremental jobs skip what is sealed there unchanged.
        let destRecords: [[String: MHLFileEntry]] = spec.destinations.map { (try? MHLHistory.load(root: $0))?.latestEntries() ?? [:] }
        // Files this job wrote on each destination, in this run or an earlier interrupted one.
        // Only those may be written again; anything else already there is left alone.
        let writtenBefore = (try? journal?.writtenFiles(job: spec.id)) ?? [:]
        var written = (0..<nDest).map { writtenBefore[$0] ?? [] }
        if let j = journal {
            // A job started by an earlier version recorded only what it copied, not where it wrote: its
            // copies count as its own (so a damaged one is healed, as that version did), except a file a
            // destination's MHL records, which is never treated as this job's.
            if !already.isEmpty, (try? j.tracksWrites(job: spec.id)) == false {
                for d in 0..<nDest {
                    let mine = already.keys.filter { destRecords[d][$0] == nil }
                    written[d].formUnion(mine)
                    for p in mine { try? j.recordWritten(job: spec.id, path: p, destinations: [d]) }
                }
            }
            try? j.markTracksWrites(job: spec.id)
        }
        // What this run itself put under its final name on each destination (copy or heal). A file the
        // destination's MHL records is this job's to move only when it is in here: see "set aside".
        var fresh = Array(repeating: Set<String>(), count: nDest)
        var carried = Set<String>()
        let ring = (0..<max(2, opt.readAheadBytes / max(opt.bufferSize, 1))).map { _ in
            UnsafeMutableRawPointer.allocate(byteCount: opt.bufferSize, alignment: 16384)
        }
        defer { for b in ring { b.deallocate() } }
        let sourceRoots = spec.allSources.map(\.path)
        let reads = SourceReads(options: opt, hooks: hooks, sourceGone: { sourceRoots.contains { !FileManager.default.fileExists(atPath: $0) } })
        // Spot check: per file, the hashes of a few windows as first read (window offset → hash).
        let window = Self.spotWindow(bufferSize: opt.bufferSize)
        var spotFirst: [String: [UInt64: String]] = [:]
        // Files read ahead (several at once from a share) while the current one is written. Only those the
        // copy is expected to read: not what an earlier run already copied, nor what an incremental job keeps
        // as sealed, nor a name every destination refuses.
        let prefetch = opt.prefetchFiles > 0
            ? FilePrefetcher(root: spec.source,
                             rootOf: Dictionary(scan.files.compactMap { f in f.root.map { (f.path, $0) } }, uniquingKeysWith: { a, _ in a }),
                             files: scan.files.filter { f in
                                 already[f.path] == nil && !blockedEverywhere(f.path)
                                     && !(opt.incremental && alreadySealed(f, spec: spec, records: destRecords, dead: deadDest, algorithms: opt.algorithms) != nil)
                             }.map { ($0.path, $0.size) },
                             reads: reads, workers: opt.prefetchFiles, budget: opt.prefetchBytes,
                             maxFile: opt.prefetchMaxFile, chunk: opt.bufferSize)
            : nil
        readingAhead.with { $0 = prefetch }
        if isCancelled { prefetch?.stop() }
        defer { prefetch?.stop(); readingAhead.with { $0 = nil } }
        // Files flushed one by one are flushed behind, on their own thread per destination, while the next
        // ones are written, those waiting together in one flush (`FileFinisher`); a file that could not be
        // finished there fails here.
        // A destination step that fails is tried again (a share that reconnects), then reported.
        let retry = DestinationRetry(attempts: opt.writeAttempts, pause: hooks.destinationRetryPause, cancelled: { [weak self] in self?.isCancelled ?? true })
        let finisher = opt.flushEachFile
            ? FileFinisher(destinations: nDest, retry: retry, slowSeconds: hooks.slowFinishSeconds, slowFiles: hooks.slowFinishFiles,
                           attempt: hooks.destinationAttempt.map { hook in { step, path, d, n in try hook(step, path, d, 0, n) } })
            : nil
        defer { finisher?.wait() }
        func applyFinished() {
            for f in finisher?.takeFailures() ?? [] {
                written[f.destination].remove(f.path)
                fresh[f.destination].remove(f.path)
                fail(f.destination, FileFailure(path: f.path, kind: .io, detail: f.detail))
            }
            for n in retry.takeNotes() { warn("Destination \(n.destination + 1): \(n.text)") }
            for s in finisher?.takeSlow() ?? [] {
                let share = CopyOptions.sourceKind(Self.existingAncestor(spec.destinations[s.destination])) == .share
                warn("Destination \(s.destination + 1): giving each file its name and dates takes \(String(format: "%.1f", s.seconds)) s "
                     + "(a few milliseconds is usual), and the copy cannot go faster than that. "
                     + (share ? "On a share, a Finder window that shows the folder being filled does this: close it, or show another folder."
                              : "The drive is very slow at this; another program may be reading the folder being filled."))
            }
        }
        // What an earlier run of this job read back and found right on each destination: not read again
        // while the copy there has the size and date it had then (see the read-back).
        let verifiedBefore = (try? journal?.verifiedFiles(job: spec.id)) ?? [:]
        // A merged job: files whose copy in another folder is not the same file (see `checkOthers`).
        var mergeDiffers = Set<String>()
        /// The verdict on a merged file's other copies, hashed (`got`, by index in `file.others`)
        /// against the hashes of the copy written: a copy that differs, or cannot be read, fails the file.
        func judgeOthers(_ file: SourceFile, _ known: [HashAlgorithm: String], _ got: [Int: Result<String?, Error>]) throws {
            let a = opt.primaryAlgorithm
            for (i, other) in file.others.enumerated() {
                let why: String
                switch got[i] {
                case .success(let h)? where h != nil && h == known[a]:
                    let url = other.appendingPathComponent(file.path)
                    mergeChecks?.note(job: spec.id, path: file.path, root: other, size: FileIO.fileSize(url), modified: modDate(url), hash: h!)
                    continue
                case .success?:
                    why = "differs between \(root(file).path) and \(other.path): not archived"
                case .failure(let e)?:
                    if isCancelled { throw CopyError.cancelled }
                    if e is CancellationError { throw CopyError.cancelled }
                    why = "could not be read in \(other.path) to compare it with \(root(file).path) (\(e)): not archived"
                case nil:
                    if isCancelled { throw CopyError.cancelled }
                    why = "was not compared with \(other.path): not archived"
                }
                mergeDiffers.insert(file.path)
                for d in 0..<nDest where !deadDest[d] { fail(d, FileFailure(path: file.path, kind: .sourceChanged, detail: why)) }
                return
            }
        }
        /// A merged file not read from its own folder now (resumed, or sealed earlier): its other
        /// copies hashed here, unless this job already found them the same, unchanged since.
        func checkOthers(_ file: SourceFile, _ known: [HashAlgorithm: String]) throws {
            var got: [Int: Result<String?, Error>] = [:]
            let a = opt.primaryAlgorithm
            for (i, other) in file.others.enumerated() {
                let url = other.appendingPathComponent(file.path)
                if let h = mergeChecks?.hash(job: spec.id, path: file.path, root: other, size: FileIO.fileSize(url), modified: modDate(url)) {
                    got[i] = .success(h); continue
                }
                got[i] = Result { try FileHasher.hash(url: url, algorithms: [a], bufferSize: opt.bufferSize, shouldContinue: { !self.isCancelled })[a] }
            }
            try judgeOthers(file, known, got)
        }

        do {
            for file in scan.files {
                if isCancelled { throw CopyError.cancelled }
                progress.currentFile = file.path
                applyFinished()
                applyGate()

                if blockedEverywhere(file.path) {                                  // refused on every destination: not even read
                    progress.filesDone += 1
                    emit()
                    continue
                }

                if opt.incremental, let known = alreadySealed(file, spec: spec, records: destRecords, dead: deadDest, algorithms: opt.algorithms) {
                    if !file.others.isEmpty { try checkOthers(file, known) }
                    sourceHashes[file.path] = known
                    carried.insert(file.path)
                    progress.filesDone += 1
                    emit()
                    continue
                }

                // Which destinations still need bytes written for this file?
                var write: [Int] = []
                var replacing = Set<Int>()                                         // a file is there and would be replaced
                for d in 0..<nDest where !deadDest[d] && !blocked[d].contains(file.path) {
                    let target = spec.destinations[d].appendingPathComponent(file.path)
                    if let size = FileIO.fileSize(target) {
                        let mtimeMatches = modDate(target).map { abs($0.timeIntervalSince(file.modified ?? $0)) < 2 } ?? false
                        // Already there: read-back judges it. If it then differs from the source, it is
                        // rewritten only when this job wrote it, or to repair it (see heal).
                        if size == file.size && mtimeMatches { continue }
                        // Written by this very job (an earlier pass or run), at full size, its hashes in the
                        // journal: read-back judges it too, even where the medium kept a coarser date.
                        if size == file.size && written[d].contains(file.path) && Self.asRecorded(already[file.path], file) { continue }
                        if !written[d].contains(file.path) {
                            fail(d, FileFailure(path: file.path, kind: .conflict,
                                                detail: "a different file with this name is already on the destination; it was left untouched"))
                            continue
                        }
                        // This job wrote the copy that is there (an earlier run). If the destination's MHL has
                        // sealed that name since, it is replaced only by the very file that was sealed (a repair),
                        // never by another one: the same job run again with another card under the same path.
                        if let rec = destRecords[d][file.path], rec.size != file.size {
                            fail(d, FileFailure(path: file.path, kind: .conflict,
                                                detail: "the destination's MHL sealed another file under this name (\(rec.size) bytes, the source has \(file.size)); it was left untouched"))
                            continue
                        }
                        replacing.insert(d)
                    }
                    // Missing here, even if the destination's MHL once recorded another file under this name:
                    // nothing is overwritten by copying it, and the seal refuses the contradicting history.
                    // (One exception, checked once the source is hashed: see `passesForSealed`.)
                    write.append(d)
                }

                if write.isEmpty, let known = already[file.path], Self.asRecorded(known, file),
                   Set(opt.algorithms).isSubset(of: Set(known.hashes.keys)) {
                    if !file.others.isEmpty { try checkOthers(file, known.hashes) }
                    sourceHashes[file.path] = known.hashes                             // resumed: nothing to read
                } else {
                    var refused = Set<Int>()
                    let plan = opt.spotCheckSource ? Self.spotPlan(size: file.size, window: window, seed: "\(spec.id)/\(file.path)") : []
                    var firstReads: [UInt64: String] = [:]
                    // A merged file: its copies in the other folders hashed while this one is copied.
                    let others = file.others.isEmpty ? nil
                        : MergedCopies(file.path, in: file.others, algorithm: opt.primaryAlgorithm, bufferSize: opt.bufferSize, cancelled: { self.isCancelled })
                    defer { others?.stop() }
                    let preloaded = prefetch?.take(file.path)
                    if preloaded == nil { prefetch?.copyReading(true) }
                    defer { prefetch?.copyReading(false) }
                    // Written again, a copy has the size and date of the one read back before: that no longer counts.
                    if !write.isEmpty, !verifiedBefore.isEmpty { try journal?.forgetVerified(job: spec.id, path: file.path, destinations: write) }
                    let hashes = try copyFile(file, from: root(file), to: spec.destinations, writeTo: write,
                                              options: opt, buffers: ring, flush: opt.flushEachFile, finisher: finisher,
                                              onFinished: { [journal, id = spec.id] d in try journal?.recordWritten(job: id, path: file.path, destinations: [d]) },
                                              retry: retry,
                                              reads: reads,
                                              preloaded: preloaded,
                                              spot: (plan, window, { firstReads[$0] = $1 }),
                                              onBytes: { read, wrote in
                                                  progress.sourceBytesRead += UInt64(read)
                                                  for d in wrote { progress.destinationBytes[d] += UInt64(read) }
                                                  emit()
                                              },
                                              veto: { d, h in
                                                  replacing.contains(d) ? Self.replacesSealed(record: destRecords[d][file.path], hashes: h)
                                                                        : Self.passesForSealed(file, record: destRecords[d][file.path], hashes: h)
                                              },
                                              onDestFailure: { d, kind, why in
                                                  refused.insert(d)
                                                  fail(d, FileFailure(path: file.path, kind: kind, detail: why))
                                              })
                    let wrote = write.filter { !refused.contains($0) }
                    if !firstReads.isEmpty { spotFirst[file.path] = firstReads }
                    for d in wrote { written[d].insert(file.path); fresh[d].insert(file.path) }
                    // Finished behind: recorded by the finisher once the file is under its name (`onFinished`).
                    if finisher == nil { try journal?.recordWritten(job: spec.id, path: file.path, destinations: wrote) }
                    sourceHashes[file.path] = hashes
                    try journal?.recordCopied(job: spec.id, .init(path: file.path, size: file.size,
                                                                  mtime: file.modified?.timeIntervalSince1970 ?? 0, hashes: hashes))
                    if let others { try judgeOthers(file, hashes, others.wait()) }
                }

                // A card that carries its own MHL must still match it.
                if let rec = recorded[file.path], let mine = sourceHashes[file.path] {
                    for (a, v) in mine { if let r = rec.hash(a), r.lowercased() != v.lowercased() {
                        for d in 0..<nDest where !deadDest[d] {
                            fail(d, FileFailure(path: file.path, kind: .sourceChanged,
                                                detail: spec.mergedSources.isEmpty ? "\(a.name) \(v) differs from the card's own MHL (\(r))"
                                                    : "\(a.name) \(v) of the file read from \(root(file).path) differs from the ascmhl history of \(historyRoot.path) (\(r))"))
                        }
                    } }
                }
                progress.filesDone += 1
                emit()
            }
        } catch let e as CopyError {
            // What was written is finished first, as when each file was finished in turn.
            finisher?.wait()
            try? journal?.setState(spec.id, .interrupted)
            throw e
        }
        finisher?.wait()
        applyFinished()

        applyGate()
        // Files not flushed one by one go to the medium now, all of them, before anything reads them back.
        if !opt.flushEachFile {
            for (d, dest) in spec.destinations.enumerated() where !deadDest[d] {
                for path in fresh[d].sorted() {
                    if isCancelled { break }
                    do {
                        let fd = try FileIO.openRead(dest.appendingPathComponent(path).path)
                        defer { close(fd) }
                        try FileIO.fullSync(fd)
                    } catch {
                        fail(d, FileFailure(path: path, kind: .io, detail: "could not flush the file to the medium: \(error)"))
                    }
                }
            }
        }

        // Directory times last: writing files inside a directory bumps its mtime.
        for (d, dest) in spec.destinations.enumerated() where !deadDest[d] {
            for (dir, date) in scan.directories.sorted(by: { $0.key.count > $1.key.count }) {
                FileIO.setTimes(dest.appendingPathComponent(dir), modified: date, created: nil)
            }
        }
        emit(force: true)

        // MARK: source checks
        // Read-back proves each copy matches what was read from the source, not what is on it: a
        // failing card can return wrong data without an error. Pieces of every file are read again
        // and compared (spot check); at the first doubt (a piece that differs, a read that needed
        // retries or was very slow) every file is read again in full.
        // Files whose two reads differ: no copy of them can be trusted (see "set aside").
        var rereadDiffers = Set<String>()
        // A merged file whose copies differ: set aside as one read differently (none can be trusted).
        rereadDiffers.formUnion(mergeDiffers)
        // A file that changed on the source since it was scanned (a folder still being written) is not
        // the card's fault: it fails, is set aside and the next Start copies it again.
        func changedSinceScan(_ file: SourceFile) -> Bool {
            let url = root(file).appendingPathComponent(file.path)
            return FileIO.fileSize(url) != file.size || modDate(url) != file.modified
        }
        func changedWhileCopied(_ file: SourceFile) {
            rereadDiffers.insert(file.path)
            for d in 0..<nDest where !deadDest[d] {
                fail(d, FileFailure(path: file.path, kind: .sourceChanged, detail: "the file changed on the source while it was copied"))
            }
        }
        if !spotFirst.isEmpty {
            onEvent(.phase(.rereadingSource))
            // Several files at once when the copy read several at once (a share: one round trip per
            // file), else one after the other as a card prefers. Each file's outcome is applied in order.
            struct Spot { var checks = 0; var mismatches: [(off: UInt64, n: Int)] = []; var changed = false
                          var openFailed = false; var gone: String?; var cancelled = false }
            let toCheck = scan.files.filter { spotFirst[$0.path] != nil }
            let nextFile = Locked(0)
            let outcomes = Locked([Int: Spot]())
            let stop = Locked(false)
            DispatchQueue.concurrentPerform(iterations: max(1, min(opt.prefetchFiles, toCheck.count))) { _ in
                let buf = UnsafeMutableRawPointer.allocate(byteCount: window, alignment: 16384)
                defer { buf.deallocate() }
                while true {
                    let i = nextFile.with { v -> Int in defer { v += 1 }; return v }
                    guard i < toCheck.count else { return }
                    let file = toCheck[i]
                    var o = Spot()
                    defer { outcomes.with { $0[i] = o } }
                    if isCancelled || stop.get { o.cancelled = true; continue }
                    let fd: Int32
                    do { fd = try FileIO.openRead(root(file).appendingPathComponent(file.path).path) } catch {
                        if reads.disconnected(error) { o.gone = "the source was disconnected (\(error))"; stop.with { $0 = true } }
                        else { o.openFailed = true }
                        continue
                    }
                    defer { close(fd) }
                    for (off, hash) in spotFirst[file.path]!.sorted(by: { $0.key < $1.key }) {
                        let len = Int(min(UInt64(window), file.size - off))
                        let got: Int
                        do { got = try reads.read(fd, path: file.path, buf, len, off) } catch {
                            if reads.disconnected(error) { o.gone = "\(error)"; stop.with { $0 = true }; break }
                            if changedSinceScan(file) { o.changed = true; break }
                            continue
                        }
                        guard got == len else {
                            if changedSinceScan(file) { o.changed = true; break }
                            continue
                        }
                        let again = Self.windowHash(UnsafeRawBufferPointer(start: buf, count: got))
                        if again != hash && changedSinceScan(file) { o.changed = true; break }
                        o.checks += 1
                        if again != hash { o.mismatches.append((off, got)) }
                    }
                }
            }
            let done = outcomes.get
            for (i, file) in toCheck.enumerated() {
                guard let o = done[i] else { continue }
                if let why = o.gone {
                    try? journal?.setState(spec.id, .interrupted)
                    throw CopyError.sourceRead(path: file.path, detail: why)
                }
                if o.cancelled { try? journal?.setState(spec.id, .interrupted); throw CopyError.cancelled }
                if o.openFailed { reads.health.with { $0.failedReads.append(.init(path: file.path, offset: 0, detail: "could not be opened again")) } }
                reads.health.with { h in
                    h.spotChecks += o.checks
                    for m in o.mismatches { h.spotMismatches.append(.init(path: file.path, offset: m.off, detail: "\(m.n) bytes read differently")) }
                }
                if o.changed { changedWhileCopied(file) }
            }
        }
        if opt.rereadSource || reads.health.get.verdict != .good {
            onEvent(.phase(.rereadingSource))
            let a = opt.primaryAlgorithm
            for file in scan.files where !carried.contains(file.path) && sourceHashes[file.path] != nil && !rereadDiffers.contains(file.path) {
                if isCancelled { try? journal?.setState(spec.id, .interrupted); throw CopyError.cancelled }
                let again: String?
                do { again = try hashSource(file, in: root(file), algorithm: a, reads: reads, buffer: ring[0], size: opt.bufferSize) } catch {
                    if case CopyError.cancelled = error { try? journal?.setState(spec.id, .interrupted); throw error }
                    if reads.disconnected(error) {
                        try? journal?.setState(spec.id, .interrupted)
                        throw CopyError.sourceRead(path: file.path, detail: SourceDisconnected(detail: "\(error)").description)
                    }
                    again = nil
                }
                if again != sourceHashes[file.path]?[a] && changedSinceScan(file) {
                    changedWhileCopied(file)
                } else if again != sourceHashes[file.path]?[a] {
                    rereadDiffers.insert(file.path)
                    reads.health.with { $0.filesReadDifferently.append(file.path) }
                    for d in 0..<nDest where !deadDest[d] {
                        fail(d, FileFailure(path: file.path, kind: .sourceChanged,
                                            detail: again == nil ? "the source could not be read a second time — the card or its reader is failing"
                                                                 : "the source read differently the second time — the card or its reader is failing; no copy of this file can be trusted"))
                    }
                }
            }
            reads.health.with { $0.fullyReread = true }
        }
        let health = reads.health.get
        for line in health.findings { warn("Source: " + line) }
        if health.verdict == .unreliable {
            warn("Do not format or reuse this card: it is failing. Keep it aside until its files are recovered.")
        }

        // MARK: verification
        var verifiedCount = Array(repeating: 0, count: nDest)
        var verifiedEarlier = Array(repeating: 0, count: nDest)
        applyGate()
        if opt.verification == .readBack {
            onEvent(.phase(.verifying))
            progress.phase = .verifying
            progress.destinationBytes = Array(repeating: 0, count: nDest)
            let a = opt.primaryAlgorithm
            let liveDests = (0..<nDest).filter { !deadDest[$0] }
            let alreadyFailed = failures.map { Set($0.map(\.path)) }
            let mismatches = Locked([Int: [(path: String, found: String?)]]())
            let counts = Locked([Int: Int]())
            let readErrors = Locked([Int: [FileFailure]]())
            // Files not read back (sealed earlier, or already failed) count as done, so the bar reaches 100 %.
            let sizeOf = Dictionary(scan.files.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
            let skipped = (0..<nDest).map { d in
                scan.files.reduce(UInt64(0)) { acc, f in acc + ((carried.contains(f.path) || alreadyFailed[d].contains(f.path)) ? (sizeOf[f.path] ?? 0) : 0) }
            }
            let bytesBox = Locked(skipped)
            let filesBox = Locked(0)
            let earlier = Locked([Int: Int]())
            // Read-back runs on one thread per destination; progress is published from them, throttled.
            let base = progress
            let verifyThrottle = Throttle(interval: 0.1)
            let emitLock = NSLock()
            func emitVerify(_ file: String?) {
                emitLock.lock(); defer { emitLock.unlock() }
                guard verifyThrottle.ready() else { return }
                var p = base
                p.destinationBytes = bytesBox.get
                p.currentFile = file
                p.filesDone = filesBox.get / max(liveDests.count, 1)
                onEvent(.progress(p))
            }
            DispatchQueue.concurrentPerform(iterations: liveDests.count) { i in
                let d = liveDests[i]
                for file in scan.files {
                    if self.isCancelled { return }
                    // A destination the gate closes is read no further (its failure is recorded below).
                    if gate?(d) != nil { return }
                    if alreadyFailed[d].contains(file.path) { continue }
                    if carried.contains(file.path) { counts.with { $0[d, default: 0] += 1 }; continue }
                    let url = spec.destinations[d].appendingPathComponent(file.path)
                    // Read back and found right by an earlier run of this job, not written since, the same
                    // size and date as then, and the source hash the same: not read again.
                    if let v = verifiedBefore[d]?[file.path], !fresh[d].contains(file.path), v.hash == sourceHashes[file.path]?[a],
                       FileIO.fileSize(url) == v.size, let m = self.modDate(url), abs(m.timeIntervalSince1970 - v.mtime) < 0.001 {
                        counts.with { $0[d, default: 0] += 1 }
                        earlier.with { $0[d, default: 0] += 1 }
                        filesBox.with { $0 += 1 }
                        bytesBox.with { $0[d] += file.size }
                        emitVerify(file.path)
                        continue
                    }
                    do {
                        // A read that fails (a share that reconnects) is tried again, the file from its start.
                        let h = try retry.run(d, "reading \(file.path) back") { n -> String? in
                            var counted: UInt64 = 0
                            do {
                                try self.hooks.destinationAttempt?(.readBack, file.path, d, 0, n)
                                return try FileHasher.hash(url: url, algorithms: [a], bufferSize: opt.bufferSize,
                                                           progress: { n in counted += UInt64(n); bytesBox.with { $0[d] += UInt64(n) }; emitVerify(file.path) })[a]
                            } catch {
                                bytesBox.with { $0[d] -= min(counted, $0[d]) }
                                throw error
                            }
                        }
                        filesBox.with { $0 += 1 }
                        if let h, h == sourceHashes[file.path]?[a] {
                            counts.with { $0[d, default: 0] += 1 }
                            if let j = self.journal, let size = FileIO.fileSize(url), let m = self.modDate(url) {
                                try? j.recordVerified(job: spec.id, path: file.path, destination: d,
                                                      .init(size: size, mtime: m.timeIntervalSince1970, hash: h))
                            }
                        }
                        else { mismatches.with { $0[d, default: []].append((file.path, h)) } }
                    } catch {
                        readErrors.with { $0[d, default: []].append(FileFailure(path: file.path, kind: FileIO.fileSize(url) == nil ? .missing : .io,
                                                                                detail: "read-back failed: \(error)")) }
                    }
                }
            }
            if isCancelled { try? journal?.setState(spec.id, .interrupted); throw CopyError.cancelled }
            progress.destinationBytes = bytesBox.get
            progress.currentFile = nil
            emit(force: true)
            for (d, n) in counts.get { verifiedCount[d] = n }
            for (d, n) in earlier.get { verifiedEarlier[d] = n }
            for (d, list) in readErrors.get { for f in list { fail(d, f) } }
            for n in retry.takeNotes() { warn("Destination \(n.destination + 1): \(n.text)") }

            applyGate()
            // MARK: heal
            let toHeal = mismatches.get
            if !toHeal.isEmpty { onEvent(.phase(.healing)) }
            for (d, items) in toHeal.sorted(by: { $0.key < $1.key }) where !deadDest[d] {
                for item in items {
                    let path = item.path
                    guard let file = scan.files.first(where: { $0.path == path }) else { continue }
                    let url = spec.destinations[d].appendingPathComponent(path)
                    // A file this job did not write is rewritten only to repair it: the destination's own
                    // MHL must say the copy there is damaged, and the source must be the file it sealed.
                    if !written[d].contains(path),
                       let why = Self.healRefusal(at: url, onDisk: item.found, primary: a, record: destRecords[d][path],
                                                  source: sourceHashes[path], bufferSize: opt.bufferSize) {
                        fail(d, FileFailure(path: path, kind: .conflict, detail: why))
                        continue
                    }
                    var ok = false
                    var attempts = 0
                    try? journal?.forgetVerified(job: spec.id, path: path, destinations: [d])
                    while !ok && attempts < opt.healAttempts {
                        attempts += 1
                        do {
                            var notWritten = false
                            let again = try copyFile(file, from: root(file), to: spec.destinations, writeTo: [d], options: opt,
                                                     buffers: ring, flush: true, retry: retry, reads: reads, spot: ([], window, { _, _ in }),
                                                     onBytes: { _, _ in }, veto: { _, _ in nil },
                                                     onDestFailure: { _, _, _ in notWritten = true })
                            // From here the copy under this name is this job's own (a repaired one included).
                            if !notWritten { fresh[d].insert(path) }
                            if !notWritten && !written[d].contains(path) {
                                written[d].insert(path)
                                try? journal?.recordWritten(job: spec.id, path: path, destinations: [d])
                            }
                            let back = try retry.run(d, "reading \(path) back") { n -> String? in
                                try self.hooks.destinationAttempt?(.readBack, path, d, 0, n)
                                return try FileHasher.hash(url: url, algorithms: [a], bufferSize: opt.bufferSize)[a]
                            }
                            ok = again[a] == sourceHashes[path]?[a] && back == sourceHashes[path]?[a]
                        } catch { ok = false }
                    }
                    if ok, let j = journal, let h = sourceHashes[path]?[a], let size = FileIO.fileSize(url), let m = modDate(url) {
                        try? j.recordVerified(job: spec.id, path: path, destination: d, .init(size: size, mtime: m.timeIntervalSince1970, hash: h))
                    }
                    if ok { healed[d].append(path); verifiedCount[d] += 1 }
                    else {
                        fail(d, FileFailure(path: path, kind: .mismatch,
                                            detail: "the copy does not match the source after \(attempts + 1) attempts"))
                    }
                }
            }
        } else {
            for n in retry.takeNotes() { warn("Destination \(n.destination + 1): \(n.text)") }
            for d in 0..<nDest where !deadDest[d] {
                for file in scan.files where !failures[d].contains(where: { $0.path == file.path }) {
                    if FileIO.fileSize(spec.destinations[d].appendingPathComponent(file.path)) == file.size { verifiedCount[d] += 1 }
                    else { fail(d, FileFailure(path: file.path, kind: .mismatch, detail: "size differs on the destination")) }
                }
            }
        }

        // MARK: set aside what failed
        // A copy this job wrote that failed verification (read back wrong, unreadable, or the source read
        // differently) never stays under its final name, where it would look like a good file and, being
        // another job's file next time, could no longer be replaced. It becomes `.replica-partial` again
        // (ignored by every scan; the next Start resumes from it, so its bytes last only until then) and
        // the next Start copies the file afresh.
        // Never a file the destination's MHL records, unless this run itself put the present bytes there:
        // a sealed copy stays under its name whatever the source or a read error says now (the same job run
        // again after a seal). Set aside, the next Start would truncate it and the sealed bytes would be gone.
        for (d, dest) in spec.destinations.enumerated() {
            if gate?(d) != nil { continue }   // a destination the gate closed is not touched
            var setAside = Set<String>()
            for f in failures[d] where [.mismatch, .io, .sourceChanged].contains(f.kind) && written[d].contains(f.path) && !setAside.contains(f.path) {
                if destRecords[d][f.path] != nil && !fresh[d].contains(f.path) { continue }
                // "Differs from the card's own MHL" is the source's failure, not the copy's: the copy is what
                // the source holds now, read back and matching. It stays (a later job has nothing to replace).
                if f.kind == .sourceChanged && !rereadDiffers.contains(f.path) { continue }
                let final = dest.appendingPathComponent(f.path)
                guard FileIO.fileSize(final) != nil else { continue }
                if rename(final.path, final.path + ".replica-partial") == 0 {
                    setAside.insert(f.path)
                    warn("\(f.path) failed verification on destination \(d + 1); that copy was set aside as \((f.path as NSString).lastPathComponent).replica-partial, so the next Start copies it again")
                }
            }
        }

        // MARK: seal
        applyGate()
        onEvent(.phase(.sealing))
        var results: [DestinationResult] = []
        for (d, dest) in spec.destinations.enumerated() {
            var state = DestinationResult.State.failed
            var mhl: URL?
            // Sealed means every file verified and nothing failed: one failure or conflict and there is no seal and no MHL.
            if !deadDest[d] && failures[d].isEmpty, opt.verification == .readBack, let why = hooks.beforeSeal?(d) {
                deadDest[d] = true
                fail(d, FileFailure(path: "", kind: .io, detail: why))
            }
            if !deadDest[d] && failures[d].isEmpty {
                if opt.verification == .readBack {
                    do {
                        mhl = try MHLSeal.seal(destination: dest, sourceHistory: sourceHistory,
                                               files: scan.files.map { SealFile(path: $0.path, size: $0.size, modified: $0.modified, created: $0.created) },
                                               directories: scan.directories, hashes: sourceHashes, options: opt, skip: carried)
                        state = .sealed
                        // The MHL carries the proof from now on.
                        try? journal?.forgetVerified(job: spec.id, destination: d)
                    } catch let c as MHLSealConflict {
                        for f in c.failures { fail(d, f) }
                        verifiedCount[d] = max(0, verifiedCount[d] - c.failures.count)
                    } catch {
                        fail(d, FileFailure(path: MHLHistory.folderName, kind: .io, detail: "could not write the MHL: \(error)"))
                    }
                } else {
                    state = .copied
                }
            }
            results.append(DestinationResult(url: dest, state: state, filesVerified: verifiedCount[d], failures: failures[d],
                                             healed: healed[d], mhlURL: mhl, unchanged: carried.count, verifiedEarlier: verifiedEarlier[d]))
        }
        for n in retry.takeNotes() { warn("Destination \(n.destination + 1): \(n.text)") }

        // Not sealed everywhere: the job is kept as failed, so that run again it copies what failed and
        // reads back only what no run has verified yet.
        try? journal?.setState(spec.id, results.contains { $0.state == .failed } ? .failed : .finished)
        progress.phase = .done
        onEvent(.progress(progress))
        onEvent(.phase(.done))
        var result = CopyResult(jobID: spec.id, source: spec.source, fileCount: scan.files.count, byteCount: scan.bytes,
                                destinations: results, sourceHashes: sourceHashes, warnings: warnings, started: started, finished: Date())
        result.sourceHealth = reads.health.get
        result.sources = spec.allSources
        return result
    }

    // MARK: Copy one file

    /// Read `file` once, hash it, write it to each destination in `writeTo`.
    /// Resumes a `.replica-partial` left by an interrupted run when every target has one.
    private func copyFile(_ file: SourceFile, from source: URL, to destinations: [URL], writeTo: [Int],
                          options opt: CopyOptions, buffers bufs: [UnsafeMutableRawPointer], flush: Bool,
                          finisher: FileFinisher? = nil, onFinished: @escaping (Int) throws -> Void = { _ in },
                          retry: DestinationRetry,
                          reads: SourceReads, preloaded: FilePrefetcher.Loaded? = nil,
                          spot: (plan: [UInt64], window: Int, record: (UInt64, String) -> Void),
                          onBytes: (Int, [Int]) -> Void,
                          veto: (Int, [HashAlgorithm: String]) -> String?,
                          onDestFailure: (Int, FileFailure.Kind, String) -> Void) throws -> [HashAlgorithm: String] {
        let srcURL = source.appendingPathComponent(file.path)
        // Read ahead already (whole, in memory): the source is not opened again.
        let src: Int32
        if preloaded != nil { src = -1 } else {
            do { src = try FileIO.openRead(srcURL.path) }
            catch { throw CopyError.sourceRead(path: file.path, detail: "\(error)") }
        }
        defer { if src >= 0 { close(src) } }
        /// A chunk of the source at `offset`: from memory when read ahead, else read into `buf`.
        func chunkAt(_ offset: UInt64, _ count: Int, into buf: UnsafeMutableRawPointer) throws -> (UnsafeMutableRawPointer, Int) {
            if let l = preloaded {
                let at = Int(min(offset, UInt64(l.count)))
                return (l.ptr + at, min(count, l.count - at))
            }
            return (buf, try reads.read(src, path: file.path, buf, count, offset))
        }

        let partial: [Int: URL] = Dictionary(uniqueKeysWithValues: writeTo.map {
            ($0, destinations[$0].appendingPathComponent(file.path + ".replica-partial"))
        })
        // Resume point: the shortest partial, on a chunk boundary, if every target has one.
        var resumeAt: UInt64 = 0
        // Size only: nothing reads the copy back, so a partial's head (up to a batch of files finished
        // behind can be left complete but not flushed by a power cut) is written again, never trusted.
        if !writeTo.isEmpty && opt.verification != .sizeOnly {
            let sizes = writeTo.map { FileIO.fileSize(partial[$0]!) }
            if sizes.allSatisfy({ $0 != nil }) {
                let m = sizes.compactMap { $0 }.min() ?? 0
                resumeAt = min(m, file.size) / UInt64(opt.bufferSize) * UInt64(opt.bufferSize)
            }
        }

        /// A destination's open file. Its descriptor changes when a failed write opens the file afresh:
        /// on that destination's queue only while chunks are written, here once they are drained.
        final class Handle { var fd: Int32; init(_ fd: Int32) { self.fd = fd } }
        var fds: [Int: Handle] = [:]
        let destError = Locked([Int: String]())
        let hooks = hooks
        for d in writeTo {
            if let why = hooks.destinationGate?(d) { onDestFailure(d, .io, why); continue }
            do {
                fds[d] = Handle(try retry.run(d, "creating \(file.path)") { n in
                    try hooks.destinationAttempt?(.create, file.path, d, resumeAt, n)
                    return try FileIO.openWrite(partial[d]!.path, truncateTo: resumeAt)
                })
            }
            catch { onDestFailure(d, .io, "cannot create the file: \(error)") }
        }
        defer { for (_, h) in fds { close(h.fd) } }

        let hasher = MultiHasher(opt.algorithms)
        // One serial queue per destination: its chunks are written in order, while the source reads ahead.
        let ioQ = Dictionary(uniqueKeysWithValues: writeTo.map { ($0, DispatchQueue(label: "replica.write.\($0)")) })
        var idx = 0
        var offset: UInt64 = 0
        // The work still using each buffer of the ring: waited on before the buffer is read into again.
        var inFlight = [DispatchGroup?](repeating: nil, count: bufs.count)
        func drain() { for g in inFlight { g?.wait() } }

        let wanted = Set(spot.plan)
        // Spot-check windows that lie in this read: hashed now, before the buffer is reused.
        func sample(_ buf: UnsafeMutableRawPointer, _ n: Int, at start: UInt64) {
            guard !wanted.isEmpty else { return }
            var w = (start + UInt64(spot.window) - 1) / UInt64(spot.window) * UInt64(spot.window)
            while w < start + UInt64(n) {
                let len = min(UInt64(spot.window), file.size - w)
                if wanted.contains(w), w + len <= start + UInt64(n) {
                    spot.record(w, Self.windowHash(UnsafeRawBufferPointer(start: buf + Int(w - start), count: Int(len))))
                }
                w += UInt64(spot.window)
            }
        }

        // Re-hash the part already on the destinations (read only).
        while offset < resumeAt {
            let want = Int(min(UInt64(opt.bufferSize), resumeAt - offset))
            let base: UnsafeMutableRawPointer, n: Int
            do { (base, n) = try chunkAt(offset, want, into: bufs[0]) }
            catch { throw CopyError.sourceRead(path: file.path, detail: "\(error)") }
            if n == 0 { break }
            sample(base, n, at: offset)
            hasher.update(UnsafeRawBufferPointer(start: base, count: n))
            offset += UInt64(n)
            onBytes(n, [])
        }

        while true {
            if isCancelled { drain(); throw CopyError.cancelled }
            inFlight[idx]?.wait()
            inFlight[idx] = nil
            let base: UnsafeMutableRawPointer, n: Int
            do {
                try hooks.beforeChunk?(file.path, offset)
                (base, n) = try chunkAt(offset, opt.bufferSize, into: bufs[idx])
            } catch {
                drain()
                throw CopyError.sourceRead(path: file.path, detail: "\(error)")
            }
            if n == 0 { break }
            sample(base, n, at: offset)
            let chunk = UnsafeRawBufferPointer(start: base, count: n)
            let g = DispatchGroup()
            hasher.updateInOrder(chunk, group: g)
            let at = offset
            if let gate = hooks.destinationGate {
                for d in fds.keys where destError.get[d] == nil { if let why = gate(d) { destError.with { $0[d] = why } } }
            }
            let live = fds.filter { destError.get[$0.key] == nil }
            for (d, handle) in live {
                let path = partial[d]!.path
                ioQ[d]!.async(group: g) {
                    guard destError.get[d] == nil else { return }
                    do {
                        // Tried again, the same bytes go to the same place: the file is opened afresh by its
                        // name first, for the handle a reconnection left behind may be dead.
                        try retry.run(d, "writing \(file.path) at byte \(at)") { attempt in
                            if attempt > 1 {
                                let fresh = try FileIO.reopenWrite(path)
                                close(handle.fd)
                                handle.fd = fresh
                            }
                            try hooks.destinationAttempt?(.write, file.path, d, at, attempt)
                            try FileIO.writeFully(handle.fd, chunk.baseAddress!, n, at)
                        }
                    }
                    catch { destError.with { $0[d] = "write failed at byte \(at): \(error)" } }
                }
            }
            inFlight[idx] = g
            offset += UInt64(n)
            onBytes(n, live.map(\.key))
            idx = (idx + 1) % bufs.count
        }
        drain()
        let hashes = hasher.finalize()

        if offset != file.size {
            for d in writeTo { onDestFailure(d, .io, "the file changed size during the copy (\(file.size) → \(offset) bytes)") }
            for (_, h) in fds { close(h.fd) }
            fds.removeAll()
            return hashes
        }

        for (d, handle) in fds {
            if let e = destError.get[d] { onDestFailure(d, .io, e); continue }
            if let why = veto(d, hashes) {
                unlink(partial[d]!.path)
                onDestFailure(d, .conflict, why)
                continue
            }
            // Flushed to the medium first, then under its final name: a file there by its name is on the medium.
            let from = partial[d]!, final = destinations[d].appendingPathComponent(file.path)
            // May run again after it failed (a share that dropped the session): each step is done once.
            var renamed = false, told = false
            let complete = {
                // A destination dropped meanwhile (a tape that left its drive) is not touched any more.
                if let why = hooks.destinationGate?(d) { throw IOError(why) }
                if !renamed {
                    if rename(from.path, final.path) != 0 {
                        let e = errno
                        // The rename went through but its answer was lost: the file is under its name already.
                        guard e == ENOENT, FileIO.fileSize(from) == nil, FileIO.fileSize(final) == file.size else {
                            throw IOError(FileIO.errnoString(e), code: e)
                        }
                    }
                    renamed = true
                }
                // A later run tells this job's copy from another file by its dates: when the share was away
                // just then, they are set again with the rest. A volume that cannot keep them (no creation
                // date, no right to set dates) is as it always was: the file is copied without.
                if FileIO.setTimesFailure(final, modified: file.modified, created: file.created) != nil,
                   let e = FileIO.setTimesFailure(final, modified: file.modified, created: nil), DestinationRetry.passing.contains(e) {
                    throw IOError("the file's dates could not be set: \(FileIO.errnoString(e))", code: e)
                }
                if !told { told = true; hooks.afterFileWritten?(file.path, d, final) }
            }
            if let finisher {
                // Finished behind, while the next file is written (flushed with the others waiting): the descriptor goes with it.
                fds[d] = nil
                var recorded = false
                finisher.submit(d, path: file.path, partial: from.path, fd: handle.fd) {
                    try complete()
                    if !recorded { try onFinished(d); recorded = true }
                }
                continue
            }
            do {
                try retry.run(d, "finishing \(file.path)") { attempt in
                    if flush && !renamed {
                        if attempt > 1 {
                            let fresh = try FileIO.reopenWrite(from.path)
                            close(handle.fd)
                            handle.fd = fresh
                        }
                        try hooks.destinationAttempt?(.flush, file.path, d, 0, attempt)
                        try FileIO.fullSync(handle.fd)
                    }
                    try hooks.destinationAttempt?(.finish, file.path, d, 0, attempt)
                    try complete()
                }
            } catch {
                onDestFailure(d, .io, "could not finish the file: \(error)")
            }
        }
        return hashes
    }

    /// Whether what an earlier run of the job recorded for a file is of the file now on the source: the
    /// same size and the same date. Only then are its checksums taken from the journal instead of read
    /// again (a file changed since, or another card under the same name, is read).
    static func asRecorded(_ known: Journal.FileRecord?, _ file: SourceFile) -> Bool {
        guard let known else { return false }
        return known.size == file.size && abs(known.mtime - (file.modified?.timeIntervalSince1970 ?? 0)) < 0.001
    }

    /// The nearest folder of `url` that exists (a destination's folder may not be there yet).
    static func existingAncestor(_ url: URL) -> URL {
        var u = url
        while !FileManager.default.fileExists(atPath: u.path) && u.pathComponents.count > 1 { u = u.deletingLastPathComponent() }
        return u
    }

    /// The whole file read again and hashed, through the same retried, timed reads.
    private func hashSource(_ file: SourceFile, in source: URL, algorithm: HashAlgorithm, reads: SourceReads,
                            buffer: UnsafeMutableRawPointer, size: Int) throws -> String? {
        let fd = try FileIO.openRead(source.appendingPathComponent(file.path).path)
        defer { close(fd) }
        let h = MultiHasher([algorithm])
        var off: UInt64 = 0
        while true {
            if isCancelled { throw CopyError.cancelled }
            let n = try reads.read(fd, path: file.path, buffer, size, off)
            if n == 0 { break }
            h.update(UnsafeRawBufferPointer(start: buffer, count: n))
            off += UInt64(n)
        }
        return h.finalize()[algorithm]
    }

    // MARK: Spot check

    /// Size of a spot-check window: 1 MiB, or the buffer if smaller (windows never straddle two reads).
    static func spotWindow(bufferSize: Int) -> Int {
        var w = 1 << 20
        while w > bufferSize && w > 4096 { w >>= 1 }
        return w
    }

    /// Which windows of a file are read twice: the first one (headers), and one more per 512 MiB plus
    /// one, picked from `seed` so a resumed job checks the same ones. At most 64.
    static func spotPlan(size: UInt64, window: Int, seed: String) -> [UInt64] {
        guard size > 0 else { return [] }
        let count = (size + UInt64(window) - 1) / UInt64(window)
        let want = min(count, min(64, 2 + size / (512 << 20)))
        var rng = UInt64(14_695_981_039_346_656_037)
        for b in seed.utf8 { rng = (rng ^ UInt64(b)) &* 1_099_511_628_211 }
        var picked: Set<UInt64> = [0]
        while UInt64(picked.count) < want {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            picked.insert(rng % count)
        }
        return picked.map { $0 * UInt64(window) }.sorted()
    }

    static func windowHash(_ b: UnsafeRawBufferPointer) -> String {
        HashAlgorithm.xxh128.digest(of: Data(b))
    }

    private func modDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    // MARK: Never replace a different file

    static func contradiction(_ hashes: [HashAlgorithm: String], record: MHLFileEntry?) -> (HashAlgorithm, String, String)? {
        MHLSeal.contradiction(hashes, record: record)
    }

    /// A file about to replace the copy this job wrote earlier under a name the destination's MHL has
    /// sealed since: only the file that was sealed may (a repair). Anything else is why it is refused.
    static func replacesSealed(record: MHLFileEntry?, hashes: [HashAlgorithm: String]) -> String? {
        guard let (a, then, now) = contradiction(hashes, record: record) else { return nil }
        return "the destination's MHL sealed another file under this name (\(a.name) \(then) then, \(now) now); the sealed copy was left untouched"
    }

    /// A file for an empty slot whose name, size and date are those the destination's MHL sealed, but not
    /// its content. Copied, it would pass for the sealed file: an incremental run trusts name, size and
    /// date and would call it sealed. So it is not copied (the only case where a missing file is not).
    static func passesForSealed(_ f: SourceFile, record: MHLFileEntry?, hashes: [HashAlgorithm: String]) -> String? {
        guard let rec = record, rec.size == f.size,
              let rm = rec.lastModificationDate, let fm = f.modified, abs(rm.timeIntervalSince(fm)) < 2,
              let (a, then, now) = contradiction(hashes, record: rec) else { return nil }
        return "the destination's MHL sealed a file with this name, size and date but other content (\(a.name) \(then) then, \(now) now); "
            + "it was not copied, because it would pass for the sealed file. To keep both, copy to a new destination folder; "
            + "to start a new history here, move its ascmhl folder aside, then press Start again."
    }

    /// A file already on the destination (not written by this job) read back differently from the source.
    /// It is rewritten only when that repairs it: the destination's own MHL recorded it, the copy no longer
    /// matches that record, and the source is the very file the record sealed. Otherwise: why it is left alone.
    static func healRefusal(at url: URL, onDisk: String?, primary a: HashAlgorithm, record: MHLFileEntry?,
                            source: [HashAlgorithm: String]?, bufferSize: Int) -> String? {
        let untouched = "a different file with this name was already on the destination (this job did not write it); it was left untouched"
        guard let rec = record,
              let algo = ([a] + HashAlgorithm.allCases).first(where: { rec.hash($0) != nil }),
              let sealed = rec.hash(algo)?.lowercased() else { return untouched }
        let disk = algo == a ? onDisk : (try? FileHasher.hash(url: url, algorithms: [algo], bufferSize: bufferSize))?[algo]
        guard let disk = disk?.lowercased() else {
            return "it could not be read to compare with the destination's MHL; it was left untouched"
        }
        if disk == sealed {
            return "the destination holds the file its own MHL sealed under this name (\(algo.name) \(sealed)); the source is a different file (\(source?[algo] ?? source?[a] ?? "?")), so the sealed copy was left untouched"
        }
        guard let src = source?[algo]?.lowercased(), src == sealed else {
            return "the copy on the destination no longer matches its MHL, and the source is not the file that MHL sealed either; it was left untouched"
        }
        return nil
    }

    // MARK: Seal

    /// Incremental: the hashes a file already has on every live destination's MHL, if it is
    /// there unchanged (same size, same date within 2 s, file present at that size).
    private func alreadySealed(_ f: SourceFile, spec: CopyJobSpec, records: [[String: MHLFileEntry]], dead: [Bool],
                               algorithms: [HashAlgorithm]) -> [HashAlgorithm: String]? {
        var hashes: [HashAlgorithm: String]?
        for d in spec.destinations.indices where !dead[d] {
            guard let e = records[d][f.path], e.size == f.size,
                  let rm = e.lastModificationDate, let fm = f.modified, abs(rm.timeIntervalSince(fm)) < 2,
                  FileIO.fileSize(spec.destinations[d].appendingPathComponent(f.path)) == f.size else { return nil }
            var h: [HashAlgorithm: String] = [:]
            for a in algorithms { guard let v = e.hash(a) else { return nil }; h[a] = v }
            if let prev = hashes, prev != h { return nil }
            hashes = h
        }
        return hashes
    }
}

// MARK: - Merged jobs

/// A merged job's file at one path in several folders: the copies in the other folders, hashed on
/// threads of their own while the file is copied from its folder, the same algorithm as the copy's.
final class MergedCopies: @unchecked Sendable {
    private let group = DispatchGroup()
    private let stopped = Locked(false)
    private let results = Locked([Int: Result<String?, Error>]())

    init(_ path: String, in roots: [URL], algorithm: HashAlgorithm, bufferSize: Int, cancelled: @escaping () -> Bool) {
        for (i, r) in roots.enumerated() {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { group.leave() }
                let res = Result { () throws -> String? in
                    try FileHasher.hash(url: r.appendingPathComponent(path), algorithms: [algorithm], bufferSize: bufferSize,
                                        shouldContinue: { !self.stopped.get && !cancelled() })[algorithm]
                }
                results.with { $0[i] = res }
            }
        }
    }

    /// Every copy hashed (or failed): by index in `roots`.
    func wait() -> [Int: Result<String?, Error>] { group.wait(); return results.get }
    /// Stops what is still hashed and waits for the threads.
    func stop() { stopped.with { $0 = true }; group.wait() }
}

/// The other copies of a merged job's files found the same, with their size and date then: a later
/// run of the job (a tape session's read-back) does not read a copy unchanged since.
public final class MergeChecks: @unchecked Sendable {
    private struct Seen { var size: UInt64?; var modified: Date?; var hash: String }
    private let seen = Locked([String: Seen]())
    public init() {}
    private func key(_ job: UUID, _ path: String, _ root: URL) -> String { "\(job.uuidString)\u{0}\(root.path)\u{0}\(path)" }
    func note(job: UUID, path: String, root: URL, size: UInt64?, modified: Date?, hash: String) {
        seen.with { $0[key(job, path, root)] = Seen(size: size, modified: modified, hash: hash) }
    }
    /// The hash found, when the copy still has the size and date it had then.
    func hash(job: UUID, path: String, root: URL, size: UInt64?, modified: Date?) -> String? {
        guard let s = seen.get[key(job, path, root)], size != nil, s.size == size, s.modified == modified else { return nil }
        return s.hash
    }
}

// MARK: - Small helpers

final class Throttle {
    private let interval: TimeInterval
    private var last = Date.distantPast
    init(interval: TimeInterval) { self.interval = interval }
    func ready() -> Bool {
        let now = Date()
        if now.timeIntervalSince(last) >= interval { last = now; return true }
        return false
    }
}

public enum ByteCount {
    /// Decimal units, like Finder and drive labels.
    public static func format(_ n: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(n), i = 0
        while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(n) B" : String(format: "%.2f %@", v, units[i])
    }
}

enum Host {
    /// The short host name without a DNS lookup (`ProcessInfo.hostName` can block).
    static var name: String {
        var buf = [CChar](repeating: 0, count: 256)
        gethostname(&buf, buf.count)
        return String(cString: buf)
    }
}
