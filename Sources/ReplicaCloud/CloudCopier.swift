import Foundation
import CryptoKit
import ReplicaHash
import ReplicaMHL
import ReplicaEngine

/// Copies a local folder to one cloud folder with rclone, then proves it arrived.
///
/// The folder is normally the sealed copy on the primary RAID (a cascade): the card can be ejected
/// while the upload goes on, and the expected hashes are the ones that copy's MHL sealed. A folder
/// without an MHL (a COPY source sent straight to the cloud) is hashed first.
///
/// The same rules as on a drive:
/// - a file already in the cloud under the same name and size is read back, never sent blindly;
///   one of another size is never replaced unless this stage sent it (an earlier, interrupted run);
/// - read-back (the default) downloads every file again and hashes it; a mismatch this stage caused
///   is sent again once (heal); only when every file matched is an ASC MHL generation appended to
///   the cloud folder's `ascmhl/` (carrying the local copy's history over when the cloud has none);
/// - provider verification compares the service's own checksum instead: "verified", not "sealed".
public final class CloudCopier {
    public let rclone: Rclone
    public let journal: Journal?
    public var hooks = CloudTestHooks()
    private let cancelToken = CancelToken()

    public init(rclone: Rclone, journal: Journal?) {
        self.rclone = rclone
        self.journal = journal
    }

    public func cancel() { cancelToken.cancel() }
    private var isCancelled: Bool { cancelToken.isCancelled }

    struct RemoteFile { let size: Int64 }

    // MARK: Run

    /// Run (or resume) a stage. With a journal, a stage id seen before resumes: what it already sent
    /// is not sent again (it is read back), and what it hashed is not hashed again. Anything that stops
    /// it (cancel, a drive gone, the cloud unreachable) leaves it interrupted, ready to resume.
    public func run(_ spec: CloudStageSpec, onEvent: @escaping (CloudEvent) -> Void = { _ in }) throws -> CloudResult {
        do {
            return try runBody(spec, onEvent: onEvent)
        } catch is CancellationError {
            try? journal?.setStageState(spec.id, .interrupted)
            throw CloudError.cancelled
        } catch {
            try? journal?.setStageState(spec.id, .interrupted)
            throw error
        }
    }

    private func runBody(_ spec: CloudStageSpec, onEvent: @escaping (CloudEvent) -> Void) throws -> CloudResult {
        let started = Date()
        let opt = spec.options
        let target = spec.target
        let fm = FileManager.default
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: spec.source.path, isDirectory: &isDir), isDir.boolValue else { throw CloudError.sourceMissing(spec.source) }
        if target.remote.isEmpty, (target.path + "/").hasPrefix(spec.source.standardizedFileURL.path + "/") {
            throw CloudError.invalidTarget("it is inside the folder being uploaded")
        }

        var warnings: [String] = []
        let warn: (String) -> Void = { warnings.append($0); onEvent(.warning($0)) }
        var failures: [FileFailure] = []
        func fail(_ f: FileFailure) { failures.append(f); onEvent(.fileFailed(f)) }

        try journal?.saveStage(id: spec.id, kind: CloudStageSpec.journalKind, spec: try JSONEncoder().encode(spec), state: .running)

        let work = fm.temporaryDirectory.appendingPathComponent("AlphaReplica-cloud-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // MARK: scan
        onEvent(.phase(.scanning))
        var files: [SealFile] = []
        var directories: [String: Date?] = [:]
        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + opt.extraIgnorePatterns)
        try FileScan.walk(root: spec.source, ignore: ignore) { rel, dir, v in
            if dir { directories[rel] = v.contentModificationDate }
            else { files.append(SealFile(path: rel, size: UInt64(v.fileSize ?? 0), modified: v.contentModificationDate, created: v.creationDate)) }
        }
        // rclone reads file lists one name per line: a name with a line break cannot be sent safely.
        let unlistable = Set(files.map(\.path).filter { $0.contains("\n") || $0.contains("\r") })
        for p in unlistable { fail(FileFailure(path: p, kind: .conflict, detail: "the name contains a line break; it cannot be sent to a cloud")) }
        let sizeOf = Dictionary(files.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
        let byPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })

        // MARK: expected hashes
        // The sealed copy's own MHL says what each file is (same size and date); anything it does not
        // cover, or a folder without one, is hashed from the local folder before it is sent.
        let algorithms = opt.copyOptions.algorithms
        var localHistory: MHLHistory?
        do { localHistory = try MHLHistory.load(root: spec.source) }
        catch { warn("The local folder's ascmhl/ history could not be read (\(error)); its files are hashed again before the upload.") }
        let localRecords = localHistory?.latestEntries() ?? [:]
        let journaled = (try? journal?.copiedFiles(job: spec.id)) ?? [:]
        var expected: [String: [HashAlgorithm: String]] = [:]
        var toHash: [SealFile] = []
        for f in files where !unlistable.contains(f.path) {
            if let rec = localRecords[f.path], rec.size == f.size, Self.sameDate(rec.lastModificationDate, f.modified),
               let h = Self.complete(algorithms, { rec.hash($0) }) {
                expected[f.path] = h
            } else if let j = journaled[f.path], j.size == f.size, abs(j.mtime - (f.modified?.timeIntervalSince1970 ?? 0)) < 2,
                      let h = Self.complete(algorithms, { j.hashes[$0] }) {
                expected[f.path] = h
            } else {
                toHash.append(f)
            }
        }
        if !toHash.isEmpty {
            onEvent(.phase(.hashing))
            onEvent(.info("Hashing \(toHash.count) file\(toHash.count == 1 ? "" : "s") the local folder's MHL does not cover"))
            var p = CloudProgress(phase: .hashing, totalBytes: toHash.reduce(0) { $0 + $1.size }, totalFiles: toHash.count)
            let throttle = Throttle(0.2)
            for f in toHash {
                if isCancelled { throw CancellationError() }
                p.current = [f.path]
                do {
                    let h = try FileHasher.hash(url: spec.source.appendingPathComponent(f.path), algorithms: algorithms, bufferSize: 16 << 20,
                                                progress: { n in p.bytes += UInt64(n); if throttle.ready() { onEvent(.progress(p)) } },
                                                shouldContinue: { !self.isCancelled })
                    expected[f.path] = h
                    try? journal?.recordCopied(job: spec.id, .init(path: f.path, size: f.size, mtime: f.modified?.timeIntervalSince1970 ?? 0, hashes: h))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    fail(FileFailure(path: f.path, kind: .io, detail: "could not be read from the local folder: \(error)"))
                }
                p.filesDone += 1
            }
            onEvent(.progress(p))
        }

        // MARK: what the cloud holds
        onEvent(.phase(.listing))
        let remote = try list(target)
        // The cloud folder's own history: fetched into a local stand-in, sealed there, sent back.
        let shadow = work.appendingPathComponent(target.folderName, isDirectory: true)
        try fm.createDirectory(at: shadow, withIntermediateDirectories: true)
        var cloudHistory: MHLHistory?
        var cloudHistoryProblem: String?
        let remoteMHL = remote.keys.filter { $0.hasPrefix(MHLHistory.folderName + "/") }
        if !remoteMHL.isEmpty {
            do {
                let out = try rclone.run(["copy", target.appending(MHLHistory.folderName).rcloneSpec,
                                          shadow.appendingPathComponent(MHLHistory.folderName).path, "--no-traverse"], cancel: cancelToken)
                if out.exitCode != 0 { throw CloudError.remote(out.failureSummary) }
                cloudHistory = try MHLHistory.load(root: shadow)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                cloudHistoryProblem = "\(error)"
                warn("The cloud folder's ascmhl/ history could not be read (\(error)). Files are still checked, but the folder will not be sealed.")
            }
        } else {
            cloudHistory = try? MHLHistory.load(root: shadow)
        }
        let cloudRecords = cloudHistory?.latestEntries() ?? [:]
        var written = (try? journal?.writtenFiles(job: spec.id))?[0] ?? []
        let primary = algorithms[0]

        // MARK: decide
        var carried = Set<String>()
        var toUpload: [String] = []
        var present: [String] = []
        for f in files where expected[f.path] != nil {
            let there = remote[f.path]
            if opt.incremental, let rec = cloudRecords[f.path], rec.size == f.size, Self.sameDate(rec.lastModificationDate, f.modified),
               let r = there, r.size == Int64(f.size), let v = rec.hash(primary), v.lowercased() == expected[f.path]?[primary]?.lowercased() {
                carried.insert(f.path)
                continue
            }
            guard let r = there else { toUpload.append(f.path); continue }
            if r.size == Int64(f.size) { present.append(f.path); continue }
            if !written.contains(f.path) {
                fail(FileFailure(path: f.path, kind: .conflict, detail: "a different file with this name is already in the cloud (\(r.size) bytes, the local file has \(f.size)); it was left untouched"))
                continue
            }
            if let rec = cloudRecords[f.path], rec.size != f.size {
                fail(FileFailure(path: f.path, kind: .conflict, detail: "the cloud folder's MHL sealed another file under this name (\(rec.size) bytes, the local file has \(f.size)); it was left untouched"))
                continue
            }
            toUpload.append(f.path)                                         // this stage's own earlier copy
        }
        if !carried.isEmpty { onEvent(.info("Incremental: \(carried.count) file\(carried.count == 1 ? "" : "s") already sealed in the cloud, left as they are")) }

        // MARK: upload
        var uploadedBytes: UInt64 = 0
        var uploaded = Set<String>()
        if !toUpload.isEmpty {
            onEvent(.phase(.uploading))
            // New files never overwrite one that appeared since the listing; only this stage's own copies are replaced.
            let fresh = toUpload.filter { remote[$0] == nil }, own = toUpload.filter { remote[$0] != nil }
            var r = try upload(fresh, from: spec.source, to: target, options: opt, sizes: sizeOf, work: work, phase: .uploading,
                               replace: false, onEvent: onEvent)
            if !own.isEmpty {
                let o = try upload(own, from: spec.source, to: target, options: opt, sizes: sizeOf, work: work, phase: .uploading,
                                   replace: true, onEvent: onEvent)
                r.sent.formUnion(o.sent)
                r.failed.merge(o.failed) { a, _ in a }
            }
            if isCancelled { throw CancellationError() }
            uploaded = r.sent
            for (p, why) in r.failed.sorted(by: { $0.key < $1.key }) { fail(FileFailure(path: p, kind: .io, detail: why)) }
            written.formUnion(uploaded)
            for p in uploaded { try? journal?.recordWritten(job: spec.id, path: p, destinations: [0]) }
            uploadedBytes = uploaded.reduce(0) { $0 + (sizeOf[$1] ?? 0) }
        }
        // Empty folders (a card's empty CLIP folder): rclone sends files, so they are made here. Object
        // stores keep them as directory markers; a service that cannot keep them at all is named.
        let emptyDirs = Self.leafEmptyDirectories(directories: Array(directories.keys), files: files.map(\.path))
        if !emptyDirs.isEmpty {
            let missing = try makeDirectories(emptyDirs, in: target)
            if !missing.isEmpty {
                warn("\(missing.count) empty folder\(missing.count == 1 ? "" : "s") cannot exist on this service (\(missing.prefix(3).joined(separator: ", "))\(missing.count > 3 ? ", …" : "")). Every file is there; a check of a downloaded copy against the MHL will name \(missing.count == 1 ? "it" : "them") missing.")
            }
        }
        hooks.afterUpload?(target)

        // MARK: verify
        onEvent(.phase(.verifying))
        let failedPaths = Set(failures.map(\.path))
        let toCheck = (present + toUpload).filter { !failedPaths.contains($0) }.sorted()
        let method = try verificationMethod(opt, target: target, warn: warn)
        var verified = Set<String>()
        var mismatched: [String: String?] = [:]                             // path → what the cloud read as (primary), if known
        let checked = try check(toCheck, method: method, spec: spec, expected: expected, sizes: sizeOf, work: work, onEvent: onEvent)
        verified = checked.matched
        mismatched = checked.mismatched
        for (p, why) in checked.missing.sorted(by: { $0.key < $1.key }) { fail(FileFailure(path: p, kind: .missing, detail: why)) }
        if checked.fellBack > 0 {
            warn("The provider has no checksum for \(checked.fellBack) file\(checked.fellBack == 1 ? "" : "s"); \(checked.fellBack == 1 ? "it was" : "they were") read back instead.")
        }

        // MARK: heal
        var healed: [String] = []
        if !mismatched.isEmpty { onEvent(.phase(.healing)) }
        for (path, found) in mismatched.sorted(by: { $0.key < $1.key }) {
            if isCancelled { throw CancellationError() }
            // A file this stage did not send is replaced only to repair it: the cloud's own MHL recorded
            // the very file we hold, and the copy there no longer matches that record.
            if !written.contains(path) {
                let rec = cloudRecords[path]?.hash(primary)?.lowercased()
                let mine = expected[path]?[primary]?.lowercased()
                let repair = rec != nil && rec == mine && found?.lowercased() != rec && method.isReadBack
                if !repair {
                    fail(FileFailure(path: path, kind: .conflict, detail: rec != nil && rec != mine
                        ? "the cloud holds the file its own MHL sealed under this name; the local file is a different one, so the sealed copy was left untouched"
                        : "a different file with this name was already in the cloud (this upload did not send it); it was left untouched"))
                    continue
                }
            }
            var ok = false
            var attempts = 0
            while !ok && attempts < max(opt.healAttempts, 0) {
                attempts += 1
                let r = try upload([path], from: spec.source, to: target, options: opt, sizes: sizeOf, work: work, phase: .healing,
                                   replace: true, onEvent: onEvent)
                if isCancelled { throw CancellationError() }
                guard r.sent.contains(path) else { continue }
                if !written.contains(path) { written.insert(path); try? journal?.recordWritten(job: spec.id, path: path, destinations: [0]) }
                uploadedBytes += sizeOf[path] ?? 0
                // A healed file is always read back, whatever the verification mode.
                let again = try check([path], method: method.readBackEquivalent, spec: spec, expected: expected, sizes: sizeOf, work: work, onEvent: { _ in })
                ok = again.matched.contains(path)
            }
            if ok { healed.append(path); verified.insert(path) }
            else {
                fail(FileFailure(path: path, kind: .mismatch, detail: method.isReadBack
                                 ? "the copy in the cloud does not match the local file after \(attempts + 1) attempts"
                                 : "the provider's \(method.hashName) does not match the local file after \(attempts + 1) attempts"))
            }
        }

        // MARK: seal
        onEvent(.phase(.sealing))
        var state = CloudResult.State.failed
        var generation: String?
        var generationSHA: String?
        if failures.isEmpty {
            if case .provider = method {
                // Nothing new is asserted in the cloud: the local history goes along if the cloud has none.
                if cloudHistory?.isEmpty ?? true, let lh = localHistory, !lh.isEmpty, cloudHistoryProblem == nil {
                    do { try sendHistory(from: lh.folder, names: lh.generations.map(\.fileName) + [MHLHistory.chainFileName], to: target) }
                    catch let e where !(e is CancellationError) { warn("The local ascmhl/ history could not be copied to the cloud: \(e)") }
                }
                state = .verified
            } else if let problem = cloudHistoryProblem {
                fail(FileFailure(path: MHLHistory.folderName, kind: .io, detail: "the cloud folder's MHL history could not be read (\(problem)); not sealed"))
            } else {
                do {
                    let carry = (cloudHistory?.isEmpty ?? true) ? localHistory : nil
                    let sealFiles = files.filter { expected[$0.path] != nil }
                    if let gen = try MHLSeal.seal(destination: shadow, sourceHistory: carry, files: sealFiles, directories: directories,
                                                  hashes: expected, options: opt.copyOptions, skip: carried) {
                        generation = gen.lastPathComponent
                        if let data = try? Data(contentsOf: gen) {
                            generationSHA = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        }
                    }
                    let folder = shadow.appendingPathComponent(MHLHistory.folderName)
                    let local = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }
                    let new = local.filter { !remote.keys.contains(MHLHistory.folderName + "/" + $0) || $0 == MHLHistory.chainFileName }
                    // Nothing new to say (incremental, all carried): the cloud's history stays as it is.
                    let changed = generation.map { !remote.keys.contains(MHLHistory.folderName + "/" + $0) } ?? false
                    if changed { try sendHistory(from: folder, names: new, to: target) }
                    state = .sealed
                } catch let c as MHLSealConflict {
                    for f in c.failures { fail(f) }
                } catch let e as CancellationError {
                    throw e
                } catch {
                    fail(FileFailure(path: MHLHistory.folderName, kind: .io, detail: "could not write the MHL in the cloud: \(error)"))
                }
            }
        }

        try? journal?.setStageState(spec.id, .finished)
        onEvent(.phase(.done))
        let failedNow = Set(failures.map(\.path))
        return CloudResult(jobID: spec.id, source: spec.source, target: target, state: state,
                           fileCount: files.count, byteCount: files.reduce(0) { $0 + $1.size },
                           uploadedFiles: uploaded.count, uploadedBytes: uploadedBytes,
                           filesVerified: verified.subtracting(failedNow).count + carried.count, unchanged: carried.count,
                           healed: healed, failures: failures,
                           verification: method.describe(), verificationHash: method.hashName,
                           mhlGeneration: generation, mhlSHA256: generationSHA,
                           hashes: expected, sizes: sizeOf.filter { byPath[$0.key] != nil }, warnings: warnings,
                           started: started, finished: Date())
    }

    // MARK: Listing

    /// Every file under `target`, relative to it. A folder that does not exist yet is empty.
    func list(_ target: CloudTarget) throws -> [String: RemoteFile] {
        let out = try rclone.run(["lsjson", target.rcloneSpec, "-R", "--files-only", "--no-mimetype", "--fast-list"], cancel: cancelToken)
        if out.exitCode != 0 {
            // Only "this folder does not exist yet" is an empty listing. Any other error stops the upload:
            // read as empty, it would make every file look absent and send it over whatever is there.
            let text = out.log.map(\.message).joined(separator: " ").lowercased()
            if out.exitCode == 3 && text.contains("directory not found") { return [:] }
            throw CloudError.remote(out.failureSummary)
        }
        guard let items = try? JSONSerialization.jsonObject(with: out.stdout) as? [[String: Any]] else {
            throw CloudError.remote("rclone's listing could not be read")
        }
        var r: [String: RemoteFile] = [:]
        for i in items {
            guard let p = i["Path"] as? String, (i["IsDir"] as? Bool) != true else { continue }
            r[p] = RemoteFile(size: (i["Size"] as? NSNumber)?.int64Value ?? -1)
        }
        return r
    }

    // MARK: Folders

    /// Folders with nothing under them (no file, no folder): making these makes every empty folder.
    static func leafEmptyDirectories(directories: [String], files: [String]) -> [String] {
        var occupied = Set<String>()
        for p in files + directories {
            var parts = p.split(separator: "/").dropLast()
            while !parts.isEmpty { occupied.insert(parts.joined(separator: "/")); parts = parts.dropLast() }
        }
        let filesSet = Set(files)
        return directories.filter { !occupied.contains($0) && !filesSet.contains($0) }.sorted()
    }

    /// `rclone mkdir` each folder (S3, GCS and Azure keep a directory marker), then list what exists.
    /// Returns the folders the service does not show.
    func makeDirectories(_ dirs: [String], in target: CloudTarget) throws -> [String] {
        for d in dirs {
            if isCancelled { throw CancellationError() }
            _ = try rclone.run(["mkdir", target.appending(d).rcloneSpec, "--s3-directory-markers", "--gcs-directory-markers",
                                "--azureblob-directory-markers", "--retries", "3"], cancel: cancelToken)
        }
        let out = try rclone.run(["lsjson", target.rcloneSpec, "-R", "--dirs-only", "--no-mimetype", "--no-modtime"], cancel: cancelToken)
        let there = Set(((try? JSONSerialization.jsonObject(with: out.stdout)) as? [[String: Any]] ?? []).compactMap { $0["Path"] as? String })
        return dirs.filter { !there.contains($0) }
    }

    // MARK: Upload

    struct UploadResult { var sent = Set<String>(); var failed: [String: String] = [:] }

    /// Send `paths` (relative to `source`) with one rclone process, `transfers` at a time. `replace`: the
    /// files are this stage's own earlier copies, sent over whatever is there (`--no-check-dest`);
    /// otherwise a file that appeared in the cloud since the listing is left alone (`--ignore-existing`)
    /// and reported as not sent.
    func upload(_ paths: [String], from source: URL, to target: CloudTarget, options opt: CloudOptions, sizes: [String: UInt64],
                work: URL, phase: CloudPhase, replace: Bool, onEvent: @escaping (CloudEvent) -> Void) throws -> UploadResult {
        guard !paths.isEmpty else { return UploadResult() }
        let list = work.appendingPathComponent("upload-\(UUID().uuidString).txt")
        try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: list)
        let n = opt.safeTransfers
        var args = ["copy", source.path, target.rcloneSpec, "--files-from-raw", list.path, "--no-traverse",
                    replace ? "--no-check-dest" : "--ignore-existing",
                    "--transfers", "\(n)", "--checkers", "\(n * 2)", "--retries", "3", "--low-level-retries", "10",
                    "--stats", "1s", "--stats-log-level", "NOTICE", "-v"]
        if !opt.bandwidthLimit.trimmingCharacters(in: .whitespaces).isEmpty { args += ["--bwlimit", opt.bandwidthLimit.trimmingCharacters(in: .whitespaces)] }
        var result = UploadResult()
        let total = paths.reduce(UInt64(0)) { $0 + (sizes[$1] ?? 0) }
        let box = LockedBox(result)
        let throttle = Throttle(0.25)
        let out = try rclone.run(args, cancel: cancelToken, onLog: { line in
                if line.isCopied, let o = line.object { box.with { _ = $0.sent.insert(o) } }
                else if line.level == .error, let o = line.object { box.with { $0.failed[o] = line.message } }
                if let s = line.stats, throttle.ready() {
                    let done = box.with { $0.sent.count }
                    onEvent(.progress(CloudProgress(phase: phase, totalBytes: total, bytes: UInt64(max(s.bytes, 0)), totalFiles: paths.count,
                                                    filesDone: done, speed: s.speed, current: s.transferring.map(\.name))))
                }
            })
        result = box.get
        result.failed = result.failed.filter { !result.sent.contains($0.key) }
        for p in paths where !result.sent.contains(p) && result.failed[p] == nil {
            result.failed[p] = out.exitCode != 0 ? "not sent: \(out.failureSummary)"
                : replace ? "rclone did not report it as sent"
                : "not sent: a file with this name appeared in the cloud meanwhile; it was left untouched"
        }
        onEvent(.progress(CloudProgress(phase: phase, totalBytes: total, bytes: result.sent.reduce(0) { $0 + (sizes[$1] ?? 0) },
                                        totalFiles: paths.count, filesDone: result.sent.count)))
        return result
    }

    /// Copy named files of a local `ascmhl/` folder into the cloud folder's `ascmhl/`, then read them back.
    func sendHistory(from folder: URL, names: [String], to target: CloudTarget) throws {
        guard !names.isEmpty else { return }
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("AlphaReplica-mhl-\(UUID().uuidString).txt")
        try Data((names.joined(separator: "\n") + "\n").utf8).write(to: list)
        defer { try? FileManager.default.removeItem(at: list) }
        let dest = target.appending(MHLHistory.folderName)
        let out = try rclone.run(["copy", folder.path, dest.rcloneSpec, "--files-from-raw", list.path, "--no-traverse", "--no-check-dest",
                                  "--retries", "3"], cancel: cancelToken)
        if out.exitCode != 0 { throw CloudError.remote(out.failureSummary) }
        // The history is small: read every file back and compare, so a sealed folder never carries a broken MHL.
        let back = try hashes(names, at: dest, rcloneHash: "md5", download: true, transfers: 4, onStats: nil)
        for n in names {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(n)) else { continue }
            if back[n] != HashAlgorithm.md5.digest(of: data).lowercased() {
                throw CloudError.remote("\(MHLHistory.folderName)/\(n) did not read back as written")
            }
        }
    }

    // MARK: Verification

    enum Method {
        /// Download and hash with rclone's own implementation of one of the job's algorithms.
        case download(HashAlgorithm, rcloneName: String)
        /// Download (`rclone cat`) into AlphaReplica's hasher: for algorithms rclone does not have (xxh64, C4).
        case stream(HashAlgorithm)
        /// The provider's own checksum compared with the same checksum of the local file.
        case provider(rcloneName: String, fallback: HashAlgorithm, fallbackName: String?)

        var isReadBack: Bool { if case .provider = self { return false }; return true }
        var hashName: String {
            switch self {
            case .download(let a, _), .stream(let a): return a.name
            case .provider(let n, _, _): return n
            }
        }
        var readBackEquivalent: Method {
            if case .provider(_, let a, let name) = self { return name.map { .download(a, rcloneName: $0) } ?? .stream(a) }
            return self
        }
        func describe() -> String {
            switch self {
            case .download(let a, _), .stream(let a): return "Read-back: every file downloaded from the cloud and hashed (\(a.name))"
            case .provider(let n, _, _): return "Provider checksum: the service's \(n) compared with the local file (no download)"
            }
        }
    }

    /// rclone's name for an algorithm it can compute on downloaded bytes.
    static func rcloneName(_ a: HashAlgorithm) -> String? {
        switch a {
        case .xxh128: return "xxh128"
        case .xxh3: return "xxh3"
        case .md5: return "md5"
        case .sha1: return "sha1"
        case .xxh64, .c4: return nil
        }
    }

    /// The provider's checksums AlphaReplica prefers, strongest and most common first.
    static let providerPreference = ["sha256", "sha1", "md5", "quickxor", "dropbox", "xxh128", "blake3", "sha512", "whirlpool",
                                     "hidrive", "mailru", "xxh3", "crc32c", "crc32"]

    func verificationMethod(_ opt: CloudOptions, target: CloudTarget, warn: (String) -> Void) throws -> Method {
        let algos = opt.copyOptions.algorithms
        let readBack: Method = algos.lazy.compactMap { a in Self.rcloneName(a).map { Method.download(a, rcloneName: $0) } }.first
            ?? .stream(algos[0])
        guard opt.verification == .provider else { return readBack }
        let offered = try providerHashes(target)
        guard let name = Self.providerPreference.first(where: offered.contains) else {
            warn("\(target.remote.isEmpty ? "This folder" : target.remote) keeps no checksum rclone can read: every file is read back instead.")
            return readBack
        }
        let fallback: (HashAlgorithm, String?) = {
            if case .download(let a, let n) = readBack { return (a, n) }
            if case .stream(let a) = readBack { return (a, nil) }
            return (algos[0], nil)
        }()
        return .provider(rcloneName: name, fallback: fallback.0, fallbackName: fallback.1)
    }

    /// The checksums the remote keeps for its files (`rclone backend features`).
    func providerHashes(_ target: CloudTarget) throws -> [String] {
        let root = target.remote.isEmpty ? target.path : target.remote + ":"
        let out = try rclone.run(["backend", "features", root], cancel: cancelToken)
        guard out.exitCode == 0, let o = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else {
            throw CloudError.remote(out.failureSummary)
        }
        return (o["Hashes"] as? [String]) ?? []
    }

    struct CheckResult {
        var matched = Set<String>()
        var mismatched: [String: String?] = [:]
        var missing: [String: String] = [:]
        var fellBack = 0
    }

    func check(_ paths: [String], method: Method, spec: CloudStageSpec, expected: [String: [HashAlgorithm: String]],
               sizes: [String: UInt64], work: URL, onEvent: @escaping (CloudEvent) -> Void) throws -> CheckResult {
        var r = CheckResult()
        guard !paths.isEmpty else { return r }
        let n = spec.options.safeTransfers
        let total = paths.reduce(UInt64(0)) { $0 + (sizes[$1] ?? 0) }
        let throttle = Throttle(0.25)
        let progress: (RcloneStats) -> Void = { s in
            if throttle.ready() {
                onEvent(.progress(CloudProgress(phase: .verifying, totalBytes: total, bytes: UInt64(max(s.bytes, 0)), totalFiles: paths.count,
                                                filesDone: s.transfers + s.checks, speed: s.speed, current: s.transferring.map(\.name))))
            }
        }
        func judge(_ p: String, found: String?, against a: HashAlgorithm) {
            guard let found else { r.missing[p] = "could not be read back from the cloud (missing, or every attempt failed)"; return }
            if found.lowercased() == expected[p]?[a]?.lowercased() { r.matched.insert(p) } else { r.mismatched[p] = found }
        }
        switch method {
        case .download(let a, let name):
            let got = try hashes(paths, at: spec.target, rcloneHash: name, download: true, transfers: n, onStats: progress)
            for p in paths { judge(p, found: got[p], against: a) }
        case .stream(let a):
            var done: UInt64 = 0
            for (i, p) in paths.enumerated() {
                if isCancelled { throw CancellationError() }
                let h = try streamHash(p, at: spec.target, algorithm: a) { k in
                    done += UInt64(k)
                    if throttle.ready() {
                        onEvent(.progress(CloudProgress(phase: .verifying, totalBytes: total, bytes: done, totalFiles: paths.count, filesDone: i, current: [p])))
                    }
                }
                judge(p, found: h, against: a)
            }
        case .provider(let name, let fallback, let fallbackName):
            let theirs = try hashes(paths, at: spec.target, rcloneHash: name, download: false, transfers: n, onStats: nil)
            let present = paths.filter { theirs[$0] != nil }
            let mine = try hashes(present, at: CloudTarget(remote: "", path: spec.source.path), rcloneHash: name, download: false,
                                  transfers: n, onStats: nil)
            for p in present {
                if let m = mine[p], m == theirs[p] { r.matched.insert(p) } else { r.mismatched.updateValue(nil, forKey: p) }
            }
            // No checksum from the provider for these (an S3 multipart upload without one, a file being
            // processed): read back instead. Absent altogether: reported as missing by the read-back.
            let rest = paths.filter { theirs[$0] == nil }
            if !rest.isEmpty {
                let again = try check(rest, method: fallbackName.map { .download(fallback, rcloneName: $0) } ?? .stream(fallback),
                                      spec: spec, expected: expected, sizes: sizes, work: work, onEvent: onEvent)
                r.matched.formUnion(again.matched)
                r.mismatched.merge(again.mismatched) { a, _ in a }
                r.missing.merge(again.missing) { a, _ in a }
                r.fellBack = rest.count - again.missing.count
            }
        }
        return r
    }

    /// `rclone hashsum` for `paths` under `target` (relative path → lowercase digest). With `download`,
    /// rclone reads every file and hashes the bytes itself; without, it asks the remote for the hash it keeps.
    func hashes(_ paths: [String], at target: CloudTarget, rcloneHash: String, download: Bool, transfers: Int,
                onStats: ((RcloneStats) -> Void)?) throws -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("AlphaReplica-hash-\(UUID().uuidString).txt")
        try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: list)
        defer { try? FileManager.default.removeItem(at: list) }
        var args = ["hashsum", rcloneHash, target.rcloneSpec, "--files-from-raw", list.path,
                    "--checkers", "\(transfers)", "--transfers", "\(transfers)", "--retries", "3"]
        if download { args.append("--download") }
        if onStats != nil { args += ["--stats", "1s", "--stats-log-level", "NOTICE"] }
        let out = try rclone.run(args, cancel: cancelToken, onLog: { l in if let s = l.stats { onStats?(s) } })
        let got = HashsumOutput.parse(String(decoding: out.stdout, as: UTF8.self))
        if out.exitCode != 0 && got.isEmpty && !out.errors.isEmpty { throw CloudError.remote(out.failureSummary) }
        return got
    }

    /// One file downloaded (`rclone cat`) straight into AlphaReplica's hasher. Nil when it is not there.
    func streamHash(_ path: String, at target: CloudTarget, algorithm: HashAlgorithm, progress: @escaping (Int) -> Void) throws -> String? {
        let hasher = MultiHasher([algorithm])
        let out = try rclone.run(["cat", target.appending(path).rcloneSpec, "--retries", "3"], cancel: cancelToken, onStdoutData: { chunk in
            chunk.withUnsafeBytes { hasher.update($0) }
            progress(chunk.count)
        })
        if out.exitCode != 0 { return nil }
        return hasher.finalize()[algorithm]
    }

    // MARK: Helpers

    static func sameDate(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return false }
        return abs(a.timeIntervalSince(b)) < 2
    }

    /// Every algorithm's digest, or nil if one is missing.
    static func complete(_ algorithms: [HashAlgorithm], _ get: (HashAlgorithm) -> String?) -> [HashAlgorithm: String]? {
        var h: [HashAlgorithm: String] = [:]
        for a in algorithms { guard let v = get(a) else { return nil }; h[a] = v }
        return h
    }
}

final class Throttle {
    private let interval: TimeInterval
    private var last = Date.distantPast
    private let lock = NSLock()
    init(_ interval: TimeInterval) { self.interval = interval }
    func ready() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if now.timeIntervalSince(last) >= interval { last = now; return true }
        return false
    }
}
