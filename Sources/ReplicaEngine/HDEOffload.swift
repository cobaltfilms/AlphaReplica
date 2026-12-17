import Foundation
import ReplicaHash
import ReplicaMHL

/// Runs one copy job and can be stopped: the copy engine, or the HDE offload.
public protocol CopyRunner: AnyObject {
    func run(_ spec: CopyJobSpec, onEvent: @escaping (CopyEvent) -> Void) throws -> CopyResult
    func cancel()
}

extension CopyEngine: CopyRunner {}

/// Offloads a card of ARRIRAW clips as HDE (CODEX High Density Encoding: lossless, about 40 %
/// smaller) on every destination, so that no destination holds the ARRIRAW (Paul, 2026-12-09:
/// the point of HDE is the space it saves).
///
/// ARRI's `arrirawhde` reads each folder of clips from the card once and writes the HDE to every
/// destination in the same pass: one encode, so every destination holds the same bytes (each encode
/// writes a new MXF Instance UID; two encodes of one clip never match). It also rewrites the ALE
/// with the HDE names and writes its own ASC MHL in each folder, with the checksums it computed as
/// it wrote. The card's other files are copied as they are, hashed from the card.
///
/// Then every destination is read back: HDE files against the transcoder's checksums, the other
/// files against the card, every destination against the first. A destination that passes is
/// sealed with an ASC MHL generation at its root, listing every file it holds.
///
/// Each destination is written under a temporary name (`<folder>.replica-partial`, which scans
/// ignore) and takes the card's folder name only once sealed: a stopped or failed encode never
/// leaves a half folder under the real name. There is no resume (a new encode gives new
/// checksums): a stopped job starts again, and the leftover partial folder is removed first.
///
/// The ARRIRAW then exists only on the card. ARRI recommends keeping it until the HDE has passed QC.
public final class HDEOffloadEngine: CopyRunner {
    public let tool: URL
    /// New-style ARRIRAW clip names (`…_a####.mxf`), the only clips the transcoder takes.
    public let isARRIRAW: (String) -> Bool
    private let cancelled = Locked(false)
    private let running = Locked<Process?>(nil)

    public init(tool: URL, isARRIRAW: @escaping (String) -> Bool) {
        self.tool = tool
        self.isARRIRAW = isARRIRAW
    }

    public func cancel() {
        cancelled.with { $0 = true }
        running.with { p in if p?.isRunning == true { p?.terminate() } }
    }

    private var isCancelled: Bool { cancelled.get }

    struct Item { let path: String; let size: UInt64; let modified: Date?; let created: Date? }

    /// The partial folder a destination is written into before it takes its real name.
    public static func partialFolder(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(destination.lastPathComponent + ".replica-partial", isDirectory: true)
    }

    public func run(_ spec: CopyJobSpec, onEvent: @escaping (CopyEvent) -> Void = { _ in }) throws -> CopyResult {
        let started = Date()
        let fm = FileManager.default
        let src = spec.source
        guard fm.fileExists(atPath: src.path) else { throw CopyError.sourceMissing(src) }
        guard !spec.destinations.isEmpty else { throw CopyError.noDestinations }
        let srcPath = src.standardizedFileURL.path
        for d in spec.destinations where d.standardizedFileURL.path == srcPath || d.standardizedFileURL.path.hasPrefix(srcPath + "/") {
            throw CopyError.destinationInsideSource(d)
        }
        let opt = spec.options
        let algorithms = opt.algorithms.isEmpty ? [HashAlgorithm.xxh128] : opt.algorithms
        let n = spec.destinations.count
        var failures = Array(repeating: [FileFailure](), count: n)
        var warnings: [String] = []
        func warn(_ s: String) { warnings.append(s); onEvent(.warning(s)) }

        // MARK: Scan the card
        onEvent(.phase(.scanning))
        let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + opt.extraIgnorePatterns)
        var files: [Item] = []
        try FileScan.walk(root: src, ignore: ignore) { rel, isDir, v in
            if !isDir { files.append(Item(path: rel, size: UInt64(max(0, v.fileSize ?? 0)), modified: v.contentModificationDate, created: v.creationDate)) }
        }
        let clips = files.filter { isARRIRAW(($0.path as NSString).lastPathComponent) }
        // The transcoder takes a folder whole, subfolders included: only the outermost folders that hold clips.
        let holding = Set(clips.map { ($0.path as NSString).deletingLastPathComponent })
        let folders = holding.filter { f in !holding.contains { o in o != f && Self.isInside(f, o) } }.sorted()
        func inFolder(_ p: String) -> String? { folders.first { Self.isInside(p, $0) } }
        let plain = files.filter { inFolder($0.path) == nil }
        let others = files.filter { inFolder($0.path) != nil && !isARRIRAW(($0.path as NSString).lastPathComponent) }
        let sourceBytes = files.reduce(UInt64(0)) { $0 + $1.size }
        if clips.isEmpty { warn("No ARRIRAW clip on this card: its files are copied as they are.") }

        // MARK: Destinations: each written under a partial name
        let partials = spec.destinations.map(Self.partialFolder)
        var alive = Array(repeating: true, count: n)
        for i in 0..<n {
            let d = spec.destinations[i]
            if Self.holdsFiles(d, ignore: ignore) {
                failures[i].append(FileFailure(path: d.lastPathComponent, kind: .conflict, detail:
                    "\(d.path) already exists. Every HDE encode gives new checksums, so AlphaReplica never encodes into a folder that holds files: move it aside, then press Start again."))
                alive[i] = false
                continue
            }
            do {
                if fm.fileExists(atPath: partials[i].path) { try fm.removeItem(at: partials[i]) }
                try fm.createDirectory(at: partials[i], withIntermediateDirectories: true)
            } catch {
                failures[i].append(FileFailure(path: d.lastPathComponent, kind: .io, detail: "could not create \(partials[i].path): \(error.localizedDescription)"))
                alive[i] = false
            }
        }
        func fail(_ i: Int, _ f: FileFailure) {
            failures[i].append(f)
            onEvent(.fileFailed(destination: i, f))
        }

        var progress = CopyProgress(phase: .copying, totalBytes: sourceBytes, totalFiles: files.count, sourceBytesRead: 0,
                                    destinationBytes: Array(repeating: 0, count: n), filesDone: 0)
        func report(_ bytes: UInt64, file: String?, filesDone: Int? = nil) {
            progress.sourceBytesRead = bytes
            progress.currentFile = file
            if let filesDone { progress.filesDone = filesDone }
            for i in 0..<n where alive[i] { progress.destinationBytes[i] = bytes }
            onEvent(.progress(progress))
        }

        // MARK: Encode: each folder of clips once, to every destination at the same time
        onEvent(.phase(.copying))
        var transcoded: [String: String] = [:]          // HDE path → ARRIRAW clip it came from
        var transcoder: String?
        var bytesDone: UInt64 = 0
        let work = fm.temporaryDirectory.appendingPathComponent("replica-hde-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        for (k, folder) in folders.enumerated() where alive.contains(true) {
            let live = (0..<n).filter { alive[$0] }
            let input = folder.isEmpty ? src : src.appendingPathComponent(folder, isDirectory: true)
            let outputs = live.map { folder.isEmpty ? partials[$0] : partials[$0].appendingPathComponent(folder, isDirectory: true) }
            for o in outputs { try? fm.createDirectory(at: o, withIntermediateDirectories: true) }
            let reportURL = work.appendingPathComponent("report-\(k + 1).json")
            let sizes = Dictionary(clips.map { (src.appendingPathComponent($0.path).standardizedFileURL.path, $0.size) }, uniquingKeysWith: { a, _ in a })
            let base = bytesDone, baseFiles = progress.filesDone
            let run = try encode(input: input, outputs: outputs, algorithm: algorithms[0], report: reportURL, sizes: sizes) { done, clipsDone, file in
                report(base + done, file: file, filesDone: baseFiles + clipsDone)
            }
            if transcoder == nil { transcoder = (run.version ?? Self.version(of: tool)).map { "arrirawhde \($0)" } ?? "arrirawhde" }
            if isCancelled { cleanUp(partials, alive); throw CopyError.cancelled }
            let folderClips = clips.filter { Self.isInside($0.path, folder) }
            // The clips, and the folder's other files the transcoder copies with them.
            let folderOthers = others.filter { Self.isInside($0.path, folder) }
            bytesDone += (folderClips + folderOthers).reduce(UInt64(0)) { $0 + $1.size }
            progress.filesDone = baseFiles + folderClips.count + folderOthers.count
            report(bytesDone, file: nil)
            if let problem = run.problem {
                for i in live { fail(i, FileFailure(path: folder.isEmpty ? "/" : folder, kind: .io, detail: problem)); alive[i] = false }
                continue
            }
            // Every clip must be in the transcoder's report, done.
            for c in folderClips {
                let key = src.appendingPathComponent(c.path).standardizedFileURL.path
                guard let item = run.items[key], item.status == "done" else {
                    let why = run.items[key].map { "the transcoder reported “\($0.status)”" } ?? "the transcoder did not report it"
                    for i in live { fail(i, FileFailure(path: c.path, kind: .missing, detail: "not encoded to HDE: \(why)")) }
                    continue
                }
                let dir = (c.path as NSString).deletingLastPathComponent
                let name = (item.output as NSString).lastPathComponent
                transcoded[dir.isEmpty ? name : dir + "/" + name] = c.path
            }
        }
        if isCancelled { cleanUp(partials, alive); throw CopyError.cancelled }

        // MARK: The card's other files, copied as they are and hashed from the card
        var cardHashes: [String: [HashAlgorithm: String]] = [:]
        for f in plain where alive.contains(true) {
            if isCancelled { cleanUp(partials, alive); throw CopyError.cancelled }
            report(bytesDone, file: f.path)
            let live = (0..<n).filter { alive[$0] }
            let (h, bad) = try copyPlain(src.appendingPathComponent(f.path), to: live.map { partials[$0].appendingPathComponent(f.path) },
                                         modified: f.modified, algorithms: algorithms)
            cardHashes[f.path] = h
            for (j, e) in bad { fail(live[j], FileFailure(path: f.path, kind: .io, detail: e)) }
            bytesDone += f.size
            progress.filesDone += 1
        }
        report(bytesDone, file: nil)

        // MARK: Read every destination back
        onEvent(.phase(.verifying))
        let live = (0..<n).filter { alive[$0] && failures[$0].isEmpty }
        // What each file must hash to: the transcoder's checksums (it wrote them as it wrote the files), the card's for the others.
        var expected = Array(repeating: [String: [HashAlgorithm: String]](), count: n)
        var held = Array(repeating: [Item](), count: n)
        for i in live {
            removeNoise(in: partials[i])
            for (p, h) in cardHashes { expected[i][p] = h }
            for folder in folders {
                do {
                    let sums = try Self.transcoderChecksums(in: partials[i], folder: folder)
                    if sums.isEmpty { throw MHLReadError.malformed(MHLHistory.folderName, "no checksums") }
                    for (p, h) in sums where !ignore.isIgnored(relativePath: p, isDirectory: false) { expected[i][p] = h }
                } catch {
                    fail(i, FileFailure(path: folder.isEmpty ? "/" : folder, kind: .missing, detail: "the transcoder's checksums could not be read (\(error)): its files cannot be verified"))
                }
            }
            // Everything the card holds must be there: each clip as HDE, every other file under its own name.
            for (hde, clip) in transcoded where expected[i][hde] == nil {
                fail(i, FileFailure(path: hde, kind: .missing, detail: "the HDE of \(clip) is not in the transcoder's checksums"))
            }
            for c in clips where !transcoded.values.contains(c.path) && !failures[i].contains(where: { $0.path == c.path }) {
                fail(i, FileFailure(path: c.path, kind: .missing, detail: "no HDE clip for it"))
            }
            for o in others where expected[i][o.path] == nil {
                fail(i, FileFailure(path: o.path, kind: .missing, detail: "the transcoder did not copy this file of the card"))
            }
            do {
                try FileScan.walk(root: partials[i], ignore: ignore) { rel, isDir, v in
                    if !isDir { held[i].append(Item(path: rel, size: UInt64(max(0, v.fileSize ?? 0)), modified: v.contentModificationDate, created: v.creationDate)) }
                }
            } catch { fail(i, FileFailure(path: "/", kind: .io, detail: "could not list \(partials[i].path): \(error.localizedDescription)")) }
            let names = Set(held[i].map(\.path))
            for p in expected[i].keys.sorted() where !names.contains(p) { fail(i, FileFailure(path: p, kind: .missing, detail: "not on the destination")) }
            for p in names.sorted() where expected[i][p] == nil {
                fail(i, FileFailure(path: p, kind: .conflict, detail: "on the destination but neither on the card nor in the transcoder's checksums"))
            }
        }
        let readBack = live.filter { failures[$0].isEmpty }
        let total = readBack.map { i in held[i].reduce(UInt64(0)) { $0 + $1.size } }.max() ?? 0
        progress = CopyProgress(phase: .verifying, totalBytes: total, totalFiles: held.map(\.count).max() ?? 0, sourceBytesRead: bytesDone,
                                destinationBytes: Array(repeating: 0, count: n), filesDone: 0)
        let shared = Locked(progress)
        let found = Locked(Array(repeating: [String: [HashAlgorithm: String]](), count: n))
        let readFailures = Locked(Array(repeating: [FileFailure](), count: n))
        let exp = expected, hl = held
        DispatchQueue.concurrentPerform(iterations: readBack.count) { k in
            let i = readBack[k]
            for f in hl[i] {
                if self.isCancelled { return }
                let want = exp[i][f.path] ?? [:]
                let algos = Array(Set(algorithms).union(want.keys)).sorted()
                do {
                    let h = try FileHasher.hash(url: partials[i].appendingPathComponent(f.path), algorithms: algos, progress: { b in
                        let p = shared.with { s -> CopyProgress in s.destinationBytes[i] += UInt64(b); return s }
                        onEvent(.progress(p))
                    }, shouldContinue: { !self.isCancelled })
                    if let m = want.first(where: { h[$0.key] != nil && h[$0.key]!.lowercased() != $0.value.lowercased() }) {
                        readFailures.with { $0[i].append(FileFailure(path: f.path, kind: .mismatch, detail: "\(m.key.name) \(h[m.key]!) read back, \(m.value) expected")) }
                    }
                    found.with { $0[i][f.path] = h.filter { algorithms.contains($0.key) } }
                } catch {
                    readFailures.with { $0[i].append(FileFailure(path: f.path, kind: .io, detail: "read-back failed: \(error)")) }
                }
                shared.with { $0.filesDone += 1 }
            }
        }
        if isCancelled { cleanUp(partials, alive); throw CopyError.cancelled }
        let hashes = found.get
        for i in readBack { for f in readFailures.get[i] { fail(i, f) } }
        // Every destination holds what the first one holds (one encode: the same bytes everywhere).
        if let ref = readBack.first(where: { failures[$0].isEmpty }) {
            for i in readBack where i != ref && failures[i].isEmpty {
                for (p, h) in hashes[i] where hashes[ref][p] != h {
                    fail(i, FileFailure(path: p, kind: .mismatch, detail: "differs from \(spec.destinations[ref].lastPathComponent) on the first destination"))
                }
            }
        }

        // MARK: Seal, then give each destination its real name
        onEvent(.phase(.sealing))
        var results: [DestinationResult] = []
        for i in 0..<n {
            let d = spec.destinations[i]
            guard alive[i], failures[i].isEmpty else {
                if alive[i] { warn("\(d.lastPathComponent): the HDE written there is kept in \(partials[i].path) for inspection; it is removed at the next try.") }
                results.append(DestinationResult(url: d, state: .failed, filesVerified: hashes[i].count, failures: failures[i], healed: [], mhlURL: nil))
                continue
            }
            do {
                let gen = try MHLSeal.seal(destination: partials[i], sourceHistory: nil,
                                           files: held[i].map { SealFile(path: $0.path, size: $0.size, modified: $0.modified, created: $0.created) },
                                           directories: [:], hashes: hashes[i], options: opt)
                if fm.fileExists(atPath: d.path) { try fm.removeItem(at: d) }       // an empty folder: holdsFiles checked it
                try fm.moveItem(at: partials[i], to: d)
                let mhl = gen.map { d.appendingPathComponent(MHLHistory.folderName).appendingPathComponent($0.lastPathComponent) }
                results.append(DestinationResult(url: d, state: .sealed, filesVerified: hashes[i].count, failures: [], healed: [], mhlURL: mhl))
            } catch {
                let f = FileFailure(path: d.lastPathComponent, kind: .io, detail: "verified, but not sealed: \(error)")
                onEvent(.fileFailed(destination: i, f))
                results.append(DestinationResult(url: d, state: .failed, filesVerified: hashes[i].count, failures: failures[i] + [f], healed: [], mhlURL: nil))
            }
        }
        onEvent(.phase(.done))

        // The certificate lists what the destinations hold: the HDE clips and the card's other files.
        let ref = results.firstIndex { $0.state == .sealed } ?? readBack.first ?? 0
        let delivered = held[ref]
        var result = CopyResult(jobID: spec.id, source: src, fileCount: delivered.count, byteCount: delivered.reduce(0) { $0 + $1.size },
                                destinations: results, sourceHashes: hashes[ref], warnings: warnings, started: started, finished: Date())
        result.sources = [src]
        result.transcoded = transcoded
        let clipSizes = Dictionary(clips.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
        result.sourceSizes = transcoded.compactMapValues { clipSizes[$0] }
        result.transcoder = transcoder
        result.sourceByteCount = sourceBytes
        return result
    }

    // MARK: The transcoder

    struct Encode {
        struct Item { let output: String; let status: String }
        /// Input clip (absolute, standardized) → what the report says.
        var items: [String: Item] = [:]
        var version: String?
        /// Why the run failed, else nil.
        var problem: String?
    }

    /// One run of `arrirawhde`: `input` (a folder of the card) to every output at once.
    ///
    /// Progress is not read from the tool's output alone: on a pipe a C program's output comes in
    /// blocks, minutes apart on a card (Paul, 2026-12-17: spikes of 20 GB/s in the speed chart, then
    /// nothing). The tool therefore writes to a pseudo-terminal, which it flushes line by line, and its
    /// "NN% done" (no line end: it comes only when the clip is done) is not waited for: the size of the
    /// HDE being written on the first destination is read four times a second, converted to bytes of
    /// the card at the ratio the clips already done gave (HDE ≈ 60 % of the ARRIRAW).
    private func encode(input: URL, outputs: [URL], algorithm: HashAlgorithm, report: URL, sizes: [String: UInt64],
                        onProgress: @escaping (_ bytes: UInt64, _ clipsDone: Int, _ file: String?) -> Void) throws -> Encode {
        let p = Process()
        p.executableURL = tool
        p.arguments = ["-v", "-c", "m2-\(algorithm.rawValue)", "-r", report.path, "-i", input.path] + outputs.flatMap { ["-o", $0.path] }
        guard let (readFD, writeFD) = Self.outputChannel() else {
            return Encode(problem: "arrirawhde could not be started: no pipe for its output (\(String(cString: strerror(errno))))")
        }
        let writeHandle = FileHandle(fileDescriptor: writeFD, closeOnDealloc: false)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = writeHandle
        p.standardError = writeHandle
        struct Parse {
            var text = ""; var partial = ""
            var done: UInt64 = 0, clipsDone = 0
            var current: (path: String, size: UInt64)?
            /// Of the current clip, in bytes of the card.
            var share: UInt64 = 0
            /// HDE and ARRIRAW bytes of the clips done, for the ratio between them.
            var hdeDone: UInt64 = 0, rawDone: UInt64 = 0
            var version: String?
        }
        let state = Locked(Parse())
        let fileLine = try NSRegularExpression(pattern: #"Transcoding file \(\d+/\d+\) (.+?) to "#)
        let percent = try NSRegularExpression(pattern: #"(\d{1,3})% done"#)
        let versionLine = try NSRegularExpression(pattern: #"\bv\.(\d+(?:\.\d+)+)"#)
        let inputRoot = input.standardizedFileURL.path
        let firstOutput = outputs.first
        /// Where the HDE of a clip of the card is written on the first destination.
        func hdeFile(of clip: String) -> String? {
            guard let firstOutput, clip.hasPrefix(inputRoot + "/") else { return nil }
            let rel = String(clip.dropFirst(inputRoot.count + 1))
            return firstOutput.appendingPathComponent(Self.hdeName(rel)).path
        }
        func size(_ path: String?) -> UInt64? {
            guard let path else { return nil }
            var s = stat()
            return stat(path, &s) == 0 ? UInt64(max(0, s.st_size)) : nil
        }
        /// Each line once: "\r" ends a line too (the tool's "NN% done" are separated by it).
        func take(_ s: String) {
            state.with { st in
                st.text += s
                if st.text.count > 200_000 { st.text = String(st.text.suffix(100_000)) }
                st.partial += s
                guard let end = st.partial.lastIndex(where: \.isNewline) else { return }
                let complete = st.partial[...end]
                st.partial = String(st.partial[st.partial.index(after: end)...])
                for line in complete.split(whereSeparator: \.isNewline) {
                    let l = String(line), ns = l as NSString, all = NSRange(location: 0, length: ns.length)
                    if st.version == nil, let m = versionLine.firstMatch(in: l, range: all) {
                        st.version = ns.substring(with: m.range(at: 1))
                    }
                    if let m = fileLine.firstMatch(in: l, range: all) {
                        if let c = st.current {
                            st.done += c.size; st.clipsDone += 1
                            if let h = size(hdeFile(of: c.path)), h > 0 { st.hdeDone += h; st.rawDone += c.size }
                        }
                        let path = URL(fileURLWithPath: ns.substring(with: m.range(at: 1))).standardizedFileURL.path
                        st.current = (path, sizes[path] ?? 0)
                        st.share = 0
                    } else if let m = percent.firstMatch(in: l, range: all), let c = st.current,
                              let pct = UInt64(ns.substring(with: m.range(at: 1))) {
                        st.share = max(st.share, c.size * min(pct, 100) / 100)
                    }
                }
            }
        }
        // Read the output on its own thread: the tool must never wait for us to empty the channel.
        let readerDone = DispatchSemaphore(value: 0)
        let reader = Thread {
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let r = read(readFD, &buffer, buffer.count)
                if r > 0 { take(String(decoding: buffer[0..<r], as: UTF8.self)) }
                else if r < 0 && errno == EINTR { continue }
                else { break }                  // end of output (a terminal answers EIO once the tool has gone)
            }
            readerDone.signal()
        }
        reader.start()
        do { try p.run() } catch {
            close(writeFD)
            _ = readerDone.wait(timeout: .now() + 2)
            close(readFD)
            return Encode(problem: "arrirawhde could not be started: \(error.localizedDescription)")
        }
        close(writeFD)                          // the tool holds its own copy: its exit ends the reading
        running.with { $0 = p }
        if isCancelled { p.terminate() }
        var reported: (UInt64, Int, String?)?
        while p.isRunning {
            Thread.sleep(forTimeInterval: 0.25)
            let current = state.with { $0.current }
            let written = current.flatMap { size(hdeFile(of: $0.path)) } ?? 0
            let now = state.with { st -> (UInt64, Int, String?) in
                if let c = st.current, c.path == current?.path, written > 0 {
                    let ratio = st.rawDone > 0 ? min(1, max(0.3, Double(st.hdeDone) / Double(st.rawDone))) : 0.6
                    // Short of the clip's end until the tool says it is done.
                    st.share = max(st.share, min(c.size * 99 / 100, UInt64(Double(written) / ratio)))
                }
                return (st.done + st.share, st.clipsDone, st.current.map { ($0.path as NSString).lastPathComponent })
            }
            if reported.map({ $0 != now }) ?? true { reported = now; onProgress(now.0, now.1, now.2) }
        }
        p.waitUntilExit()
        running.with { $0 = nil }
        if readerDone.wait(timeout: .now() + 5) == .timedOut {
            // Something the tool started still holds the output open: stop reading it.
            close(readFD)
            _ = readerDone.wait(timeout: .now() + 2)
        } else {
            close(readFD)
        }
        let st = state.get
        var out = Encode()
        out.version = st.version
        if isCancelled { return out }
        let lines = st.text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lastLines = lines.suffix(4).joined(separator: " · ")
        if p.terminationReason == .uncaughtSignal && p.terminationStatus == 9 && st.text.isEmpty {
            out.problem = "macOS stopped arrirawhde before it started (\(tool.path)): a downloaded program it has not approved yet. If it came from ARRI, open System Settings › Privacy & Security and click Open Anyway next to arrirawhde."
            return out
        }
        if p.terminationReason != .exit || p.terminationStatus != 0 {
            out.problem = "arrirawhde stopped with status \(p.terminationStatus): \(lastLines)"
            return out
        }
        if let m = st.text.range(of: #"errors: \d+/\d+/(\d+)"#, options: .regularExpression),
           let errs = Int(st.text[m].split(separator: "/").last ?? ""), errs > 0 {
            out.problem = "arrirawhde reported \(errs) error\(errs == 1 ? "" : "s"): \(lastLines)"
            return out
        }
        guard let data = try? Data(contentsOf: report),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["items"] as? [[String: Any]] else {
            out.problem = "arrirawhde wrote no report: \(lastLines)"
            return out
        }
        for i in items {
            guard let input = i["input"] as? String, let output = i["output"] as? String else { continue }
            out.items[URL(fileURLWithPath: input).standardizedFileURL.path] = .init(output: output, status: (i["status"] as? String) ?? "")
        }
        return out
    }

    /// Where the tool writes its output: a pseudo-terminal, so that it flushes each line as it prints
    /// it (on a pipe its output waits in a buffer, minutes on a card); a pipe if none can be opened.
    /// (read end, write end), or nil.
    static func outputChannel() -> (Int32, Int32)? {
        var primary: Int32 = -1, replica: Int32 = -1
        if openpty(&primary, &replica, nil, nil, nil) == 0 {
            _ = fcntl(primary, F_SETFD, FD_CLOEXEC)
            _ = fcntl(replica, F_SETFD, FD_CLOEXEC)
            return (primary, replica)
        }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    /// The name the transcoder gives the HDE of a clip: the codec letter `a` becomes `h`
    /// (A_0001C001_240504_104800_a12NR.mxf → A_0001C001_240504_104800_h12NR.mxf).
    static func hdeName(_ path: String) -> String {
        path.replacingOccurrences(of: #"_[aA]([0-9A-Za-z]{4}\.[mM][xX][fF])$"#, with: "_h$1", options: .regularExpression)
    }

    /// The transcoder's version, from the usage it prints when run alone ("v.1.6.4.47 Oct  7 2025").
    static func version(of tool: URL) -> String? {
        let p = Process()
        p.executableURL = tool
        p.arguments = []
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        guard (try? p.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(10)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); return nil }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let r = text.range(of: #"\bv\.\d+(\.\d+)+"#, options: .regularExpression) else { return nil }
        return String(text[r].dropFirst(2))
    }

    // MARK: Files

    /// Copy one file of the card to every destination, hashing it as it is read.
    /// A destination that cannot be written is returned with why; a card that cannot be read stops the job.
    private func copyPlain(_ from: URL, to: [URL], modified: Date?, algorithms: [HashAlgorithm]) throws -> ([HashAlgorithm: String], [(Int, String)]) {
        let fm = FileManager.default
        guard let input = FileHandle(forReadingAtPath: from.path) else {
            throw CopyError.sourceRead(path: from.path, detail: "it cannot be opened")
        }
        defer { try? input.close() }
        var bad: [(Int, String)] = []
        var outs: [Int: FileHandle] = [:]
        for (j, u) in to.enumerated() {
            do {
                try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: u.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                outs[j] = try FileHandle(forWritingTo: u)
            } catch { bad.append((j, "could not create \(u.path): \(error.localizedDescription)")) }
        }
        let mh = MultiHasher(algorithms)
        while true {
            let chunk: Data
            do { chunk = try input.read(upToCount: 16 << 20) ?? Data() } catch {
                throw CopyError.sourceRead(path: from.path, detail: error.localizedDescription)
            }
            if chunk.isEmpty { break }
            chunk.withUnsafeBytes { mh.update($0) }
            for (j, h) in outs {
                do { try h.write(contentsOf: chunk) } catch {
                    bad.append((j, "write failed: \(error.localizedDescription)"))
                    try? h.close(); outs[j] = nil
                }
            }
        }
        for (j, h) in outs {
            do { try h.synchronize(); try h.close() } catch { bad.append((j, "could not be flushed: \(error.localizedDescription)")) }
            if let m = modified { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: to[j].path) }
        }
        return (mh.finalize(), bad)
    }

    /// The transcoder copies a folder whole, system files included (`._*`, `.fseventsd`…), which a copy never keeps.
    private func removeNoise(in root: URL) {
        let noise = MHLIgnore(MHLIgnore.volumeNoise)
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
        var doomed: [URL] = []
        for case let u as URL in e {
            let rel = String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if noise.isIgnored(relativePath: rel, isDirectory: isDir) {
                doomed.append(u)
                if isDir { e.skipDescendants() }
            }
        }
        for u in doomed { try? fm.removeItem(at: u) }
    }

    /// A stopped job: its partial folders are useless (a new encode gives new checksums).
    private func cleanUp(_ partials: [URL], _ alive: [Bool]) {
        for (u, a) in zip(partials, alive) where a { try? FileManager.default.removeItem(at: u) }
    }

    /// The checksums the transcoder wrote under `folder` of a destination: it writes an ASC MHL history
    /// in each folder it writes files into. Paths relative to the destination's root.
    static func transcoderChecksums(in root: URL, folder: String) throws -> [String: [HashAlgorithm: String]] {
        let top = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
        var dirs: [String] = []
        let fm = FileManager.default
        if let e = fm.enumerator(at: top, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) {
            for case let u as URL in e {
                let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard v?.isDirectory == true, v?.isSymbolicLink != true, u.lastPathComponent == MHLHistory.folderName else { continue }
                e.skipDescendants()
                let parent = u.deletingLastPathComponent().standardizedFileURL.path
                let base = root.standardizedFileURL.path
                dirs.append(parent == base ? "" : String(parent.dropFirst(base.count + 1)))
            }
        }
        var out: [String: [HashAlgorithm: String]] = [:]
        for d in dirs.sorted() {
            let entries = try MHLHistory.load(root: d.isEmpty ? root : root.appendingPathComponent(d, isDirectory: true)).latestEntries()
            for (p, e) in entries {
                var h: [HashAlgorithm: String] = [:]
                for x in e.hashes { h[x.algorithm] = x.value }
                out[d.isEmpty ? p : d + "/" + p] = h
            }
        }
        return out
    }

    /// A folder that holds a file (beyond what a copy ignores).
    static func holdsFiles(_ url: URL, ignore: MHLIgnore) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var any = false
        try? FileScan.walk(root: url, ignore: ignore) { _, isDir, _ in if !isDir { any = true } }
        return any
    }

    /// `path` is `folder` itself or inside it ("" is the card's root).
    static func isInside(_ path: String, _ folder: String) -> Bool {
        folder.isEmpty || path == folder || path.hasPrefix(folder + "/")
    }
}
