import Foundation
import ReplicaHash
import ReplicaMHL
import ReplicaEngine
import ReplicaKit
import ReplicaReports
import ReplicaTape
import ReplicaCockpit
import ReplicaMedia
import ReplicaCloud

// replica — AlphaReplica's engine on the command line. Same code as the app.

let usage = """
replica \(ReplicaVersion.string) — verified copies with ASC MHL

USAGE
  replica copy <source> <destination-parent>... [options]
      Copies <source> into each <destination-parent>/<label>, reads every
      copy back, and seals each destination with an ASC MHL generation.
        --label NAME        folder name at the destinations (default: source name)
        --hash LIST         checksums, first one used for read-back (default: xxh128)
                            available: \(HashAlgorithm.allCases.map(\.name).joined(separator: ", "))
        --size-only         skip read-back (fast; destinations are not sealed)
        --reread-source     hash the source a second time after the copy
        --incremental       shuttle / watch-folder mode: files already sealed on the
                            destination are not read again; only new files are added
        --author NAME       recorded in the MHL (repeatable)
        --journal PATH      job journal (default: ~/Library/Application Support/AlphaReplica/journal.sqlite)
        --certificate DIR   write the copy certificate (PDF, CSV, JSON) into DIR
        --project NAME      project name on the certificate
        --pictures          add a picture report (stills + clip details) to the certificate
        --cloud ACCOUNT:FOLDER
                            also send the first sealed copy to this cloud folder (repeatable), as
                            `replica upload` does, once the drives are sealed. Without any drive
                            destination the source itself is sent.
        --json              print the result as JSON

\(syncUsage)

  replica batch add <file.json> [--start] | check | start | status | stop | remove | list | schema | example
      Prepare several copies in the AlphaReplica app from a JSON file, for scripts and AI agents. The
      operator starts them there, or `replica batch start` does. See `replica batch help`.

  replica upload <folder> <account:folder>... [options]
      Sends <folder> into each <account:folder>/<label> with rclone, downloads every file
      back and compares it (read-back), and seals the cloud folder with an ASC MHL generation.
      A sealed copy (with its ascmhl/) is checked against its own MHL and its history is
      continued in the cloud; a folder without one is hashed first. Files already in the
      cloud are never replaced by different ones.
        --label NAME        folder name in the cloud (default: the folder's name)
        --hash LIST         checksums (default: xxh128), first one read back
        --provider-check    compare the provider's own checksum (MD5, SHA-1, QuickXorHash…)
                            instead of downloading: "verified", not sealed
        --transfers N       files sent and read back at the same time (default 4)
        --bwlimit RATE      rclone bandwidth limit: 20M, or a timetable "08:00,5M 19:00,off"
        --incremental       files the cloud folder's MHL sealed are neither sent nor read again
        --certificate DIR, --project NAME, --author NAME, --json, --journal PATH
        --rclone-config PATH   use this rclone config instead of AlphaReplica's accounts
      <account:folder> may also be an absolute local path (a folder rclone writes like a cloud).

  replica cloud accounts [--json]       AlphaReplica's cloud accounts
  replica cloud services                services that can be added by name
  replica cloud add <name> <service> [key=value]...
      Add an account, e.g. `replica cloud add wasabi-cobalt wasabi endpoint=s3.eu-central-2.wasabisys.com`.
      Settings left out are asked for (secrets without echo); a browser sign-in opens the browser.
  replica cloud remove <name>
  replica cloud check <account:folder>  reach the folder and list it
  replica cloud config                  rclone's own interactive setup on AlphaReplica's accounts
                                        (any of the 70 services rclone supports)
  replica cloud stages [--journal PATH] uploads in the journal
  replica cloud resume <stage-id>       continue an interrupted upload

  replica resume <job-id> [--journal PATH] [--json]
      Continue an interrupted job, or try a failed one again. Files already copied are not read
      again; files already read back and untouched since are not read back again.

  replica jobs [--journal PATH]
      List jobs in the journal.

  replica verify <folder>
      Re-hash <folder> against its ascmhl/ history. Read-only.

  replica hash <file>... [--hash LIST]
      Print checksums.

  replica tapes [--json] [--loaded]
      LTFS drives, who holds each one (another program's LTFS mount, or another AlphaReplica process),
      and the preflight checks (ltfs, mkltfs, macFUSE). --loaded also names the tape in each free
      drive: the drive is asked first without loading anything (TEST UNIT READY); only a loaded
      cartridge is mounted read-only (about 30 s per drive) to read its name, then unmounted. A
      cartridge ejected into the drive's mouth is shown as such (with the name AlphaReplica remembers)
      and never loaded. A held drive is never opened.

  replica tape probe [--drive N | --all] [--raw]
      Ask drive N (default 0), or every tape drive macOS lists, what it holds with one TEST UNIT READY,
      and print what came back: the probe's return code, the SCSI status, the sense key/ASC/ASCQ, the
      state it maps to (empty, in the drive's mouth, loaded, not ready) and how long it took. Never
      mounts, never loads, never sends anything to a drive an ltfs (anybody's) holds or is starting on,
      that a session of AlphaReplica holds, or while a tape tool such as ITDT runs: it says so instead.
      Exit 1 when a drive did not answer. --raw (step 0, to check the probe itself): sends it to a
      drive AlphaReplica itself has mounted read-only, under an exclusive claim — expected « cannot
      open », nothing reaching the drive. The drive must be idle (no session, no look, not mounted by
      the app): with nothing mounted, a loaded cartridge (asked first, never one in the drive's mouth)
      is mounted read-only for it, then unmounted. Never a mount open for writing, never another
      program's, never while a tape tool runs.

  replica tape write <folder> [--as NAME]... --tape NAME [--drive N] [--merge] [--hash LIST] [--catalog PATH] [--no-full-speed]
      Archive folders to the LTFS tape loaded in drive N (default 0), which must be NAME: all written
      in one go, read back from the tape in one pass, sealed. Prints the speed of both passes.
      Each folder lands on the tape under its own name; two folders of one name (case ignored) are
      refused, nothing done. --as NAME immediately after a folder: its name on the tape (the folder
      itself is not renamed); anywhere else it is a usage error. --merge: folders of one name are
      written as one item, one folder on the tape — a file at the same place in both is kept once if
      it is the same file (size and xxh128, read in full first; names and sizes looked at again before
      the drive; each copy hashed again while it is written: one that differs is not archived and the
      item is not sealed); any other is refused, with the list of paths. Only tape write takes --as
      and --merge.
      Never opens a drive another program holds. --no-full-speed leaves the Mac in its idle power
      state while writing (to compare: an Apple-silicon Mac feeds a Thunderbolt SAS adapter faster
      while its GPU works, so a tiny GPU task runs during the write).
      With --tape A --drive N --tape B --drive M --duplicate: the same folders on both tapes at once
      (read once, written to both, each read back and sealed on its own; a film counts as archived
      once sealed on both). Both tapes are identified and checked for room before a byte is written.
      --tape or --drive given twice without --duplicate is refused. Exits 1 when an item is not sealed,
      and also when a tape could not be unmounted, a stop left bytes on the Mac's disk, or sealed files
      could be kept in no catalogue (the warnings, printed per tape, say which).

  replica tape eject [--drive N] [--tape NAME]
      Take the tape out of drive N: only an unmounted tape in a drive nobody uses (and, with --tape,
      only that volume, read from the tape first). LTFS ejects through its own eject option, so a blank
      tape cannot be ejected. The drive is asked afterwards, without loading anything (TEST UNIT READY):
      "ejected" when it is empty or the cartridge sits in its mouth (exit 0); a tape still loaded exits 1.
      A cartridge already in the mouth is not taken for --tape NAME unless AlphaReplica ejected NAME there.
      A drive that does not answer the probe is refused (exit 1: "Drive N does not answer: Mount it, then
      Eject"): the ejecting mount could load a cartridge left in its mouth.
      The name of the tape ejected is remembered for that drive until the cartridge is taken out.

  replica tape index [--drive N] [--tape NAME] [--hash]
      Read the tape in drive N into the catalogue, so it can be restored though AlphaReplica never wrote it:
      one read-only mount, its file list from the LTFS index (minutes) and the hashes its own hash lists
      give (ascmhl/ folders, .mhl files). --hash reads every file instead for its xxh64 and xxh128 (hours:
      about 11 for a full LTO-8). With --tape, refused unless the drive holds NAME. LTFS may write an index
      at mount or unmount (docs/bridge.md § 10): only the write-protect tab guarantees nothing is written.

  replica tape load [--drive N] [--tape NAME] [--force]
      Load again a cartridge ejected into drive N's mouth (looks never load it), then read its name.
      The drive is asked first: empty or not ready, nothing is loaded.
      With --tape: refused unless NAME is the tape AlphaReplica ejected there (--force: load it all the
      same), and the volume loaded must be NAME (exit 1 otherwise; it stays loaded, unused).

  replica tape format --name NAME [--drive N] [--serial XXXXXX] [--no-compression] [--no-discovery] [--erase CURRENT] [--catalog PATH]
      Format the tape in drive N (default 0) as AlphaReplica's TAPE pane does: LTFS, Discovery layout
      (metadata.xml in the index partition) unless --no-discovery, compression on unless
      --no-compression, serial from the name (its last six letters and digits) unless given. A tape that already holds an LTFS volume
      is destroyed only with --erase and that volume's exact name, read again from the tape right before
      formatting (a cartridge swapped meanwhile is left alone). Never opens a drive another program holds.
      The catalogue records the tape and its format date (tapes.json's "formatted"); an erased tape's
      entries are removed (erased.json names it). Refused when the catalogue knows NAME as another tape.

  The tape commands take --simulated LIBRARY [--drives N] to work on a simulated library (a folder
  per tape, N drives, default 2; what each drive holds is kept in LIBRARY/.drives.json), to try
  them without a drive. Their catalogue is then LIBRARY/.catalogue/tapes.sqlite unless --catalog
  says otherwise: a simulated tape never enters the real catalogue. One AlphaReplica process uses a
  drive at a time, app and CLI alike.

  replica drive [--json]
      Tape drives (model, firmware, adapter — read from macOS's inventory, the drive is not opened),
      firmware status against AlphaReplica's catalogue, macFUSE / LTFS / ITDT versions and the latest releases.
  replica drive scan
      The drives as ITDT names them, with their serial numbers (not while LTFS or Canister holds a drive).
  replica drive update-firmware --file <firmware.fmrz> --device <ITDT name> --confirm <serial number>
      Flash drive firmware with IBM ITDT onto that one drive. Refuses while Canister or an LTFS mount
      uses a drive, when the device or its serial is ambiguous, or when the file differs from a published SHA-256.

  replica catalog import-canister <canister-data-folder> [--pad 3]
      Import Hedge Canister's Catalogs/ and Media Hash Lists/ into the tape catalogue.
  replica catalog import-cockpit --url <cockpit address> [--token-file <file>]
      Import Cockpit's catalogue of LTO tapes (docs/bridge.md § 1b), so a tape AlphaReplica never wrote
      can be restored. The bridge token comes from --token-file or $REPLICA_COCKPIT_TOKEN; it is never printed.
      Only tapes whose catalogue changed in Cockpit are read again.
  replica catalog search <text> [--json]
  replica catalog index                       (the search index the app keeps beside the catalogue)
  replica catalog list [--json]
  replica catalog export <folder>
      Write tapes.json and tapes/<TAPE>.jsonl (the format Cockpit and other tools read).

Exit status: 0 sealed / verified, 1 failures, 2 usage error.
"""

struct Args {
    var positional: [String] = []
    var options: [String: [String]] = [:]
    var flags: Set<String> = []
    /// `--as NAME` given right after a positional argument: that argument's index in `positional` → NAME.
    var renamed: [Int: String] = [:]
    static let valued: Set<String> = ["--label", "--hash", "--author", "--journal", "--certificate", "--project", "--pad", "--catalog",
                                      "--file", "--confirm", "--device", "--cloud", "--transfers", "--bwlimit", "--rclone-config",
                                      "--tape", "--drive", "--name", "--serial", "--erase", "--simulated", "--drives", "--as", "--timeout", "--library",
                                      "--only", "--names-from", "--ignore", "--report", "--parallel", "--plan",
                                      "--folders-from", "--mirror", "--two-versions", "--task", "--find", "--to", "--remove-limit", "--note"]

    init(_ argv: ArraySlice<String>) throws {
        var it = argv.makeIterator()
        /// The argument just before is a positional one (a folder): only there may `--as` follow.
        var afterPositional = false
        while let a = it.next() {
            if Self.valued.contains(a) {
                guard let v = it.next() else { throw UsageError("\(a) needs a value") }
                options[a, default: []].append(v)
                if a == "--as" {
                    guard afterPositional, !positional.isEmpty else { throw UsageError("--as NAME goes right after the folder it renames") }
                    renamed[positional.count - 1] = v
                }
                afterPositional = false
            } else if a.hasPrefix("--") { flags.insert(a); afterPositional = false }
            else { positional.append(a); afterPositional = true }
        }
    }
    /// Options only some commands take: elsewhere they are refused, not ignored.
    func refuse(_ only: [String: String], unless allowed: Bool) throws {
        guard !allowed else { return }
        for (o, home) in only.sorted(by: { $0.key < $1.key }) where options[o] != nil || flags.contains(o) {
            throw UsageError("unknown option \(o) (only \(home) takes it)")
        }
    }
    func value(_ k: String) -> String? { options[k]?.last }
}

struct UsageError: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

func stderr(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
/// Names from cards and drives, made safe to print (escape sequences shown, not obeyed).
func t(_ s: String) -> String { TextSafety.terminal(s) }

/// Bytes in the regular files under `url`.
/// `tape write`'s folders as items: named after the folder (a link's own name), or `--as NAME` given
/// right after it; with `--merge`, folders of one name (NFC, case ignored) become one merged item when
/// no file differs (`TapeMerge`). A clash left — two items of one name, or one tape place — is refused
/// here, before any drive is touched, saying how to solve it.
func tapeWriteUnits(_ a: Args) throws -> [TapeSession.Unit] {
    // positional: ["write", folder…]
    for i in a.renamed.keys where i == 0 { throw UsageError("--as NAME goes right after the folder it renames") }
    var units: [TapeSession.Unit] = []
    for (i, arg) in a.positional.enumerated().dropFirst() {
        let f = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath).standardizedFileURL
        let src = f.resolvingSymlinksInPath()
        var name = f.lastPathComponent
        if let n = a.renamed[i] {
            if let why = TapeSameName.renameProblem(n, folder: src, items: [], TapeSameName.Context()) { throw UsageError("--as \(n): \(why)") }
            name = n.trimmingCharacters(in: .whitespaces)
        }
        units.append(TapeSession.Unit(name: name, source: src, pathOnTape: name, bytes: 0))
    }
    if a.flags.contains("--merge") {
        let key = { (s: String) in s.precomposedStringWithCanonicalMapping.lowercased() }
        var merged: [TapeSession.Unit] = []
        for u in units {
            guard let i = merged.firstIndex(where: { key($0.name) == key(u.name) }) else { merged.append(u); continue }
            print("Comparing \(t(merged[i].sources.map(\.path).joined(separator: " + "))) with \(t(u.source.path))…")
            let r = TapeMerge.compare(merged[i].sources + [u.source])
            if let why = r.refusal(name: merged[i].name) { throw UsageError(why) }
            merged[i] = try TapeMerge.merged(merged[i], adding: u.source, report: r)
            print("  merged as tape:/\(t(merged[i].pathOnTape)): \(r.files) files, \(r.shared.count) in both folders kept once")
        }
        units = merged
    }
    if let why = TapeItems.conflicts(in: units).first {
        throw UsageError("\(why) Give a folder another name on the tape with --as NAME right after it\(a.flags.contains("--merge") ? "" : ", or write folders of one name as one item with --merge").")
    }
    for i in units.indices where !units[i].isMerged { units[i].bytes = folderBytes(units[i].source) }
    return units
}

func folderBytes(_ url: URL) -> UInt64 {
    var total: UInt64 = 0
    let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
    while let f = e?.nextObject() as? URL {
        if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true { total += UInt64(v.fileSize ?? 0) }
    }
    return total
}

func journal(_ a: Args) throws -> Journal {
    if let p = a.value("--journal") { return try Journal(url: URL(fileURLWithPath: (p as NSString).expandingTildeInPath)) }
    return try Journal()
}

final class Printer {
    let tty = isatty(STDERR_FILENO) == 1
    var lastPhase: CopyPhase?
    func event(_ e: CopyEvent) {
        switch e {
        case .phase(let p):
            if tty { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            if p != .done { stderr("· \(p.rawValue)") }
            lastPhase = p
        case .warning(let w): stderr("! \(t(w))")
        case .fileFailed(let d, let f): stderr("✗ [dest \(d + 1)] \(t(f.description))")
        case .progress(let p):
            guard tty, p.totalBytes > 0 else { return }
            let done = p.phase == .verifying ? (p.destinationBytes.min() ?? 0) : p.sourceBytesRead
            let pct = Double(done) / Double(max(p.totalBytes, 1)) * 100
            let line = String(format: "  %5.1f%%  %@ / %@  %d/%d files  %@", pct, ByteCount.format(done), ByteCount.format(p.totalBytes),
                              p.filesDone, p.totalFiles, t(String((p.currentFile ?? "").suffix(48))))
            FileHandle.standardError.write(Data("\r\u{1B}[K\(line)".utf8))
        }
    }
}

func report(_ r: CopyResult, json: Bool) -> Int32 {
    if json {
        var dests: [[String: Any]] = []
        for d in r.destinations {
            dests.append(["path": d.url.path, "state": d.state.rawValue, "filesVerified": d.filesVerified,
                          "healed": d.healed, "mhl": d.mhlURL?.path as Any,
                          "failures": d.failures.map { ["path": $0.path, "kind": $0.kind.rawValue, "detail": $0.detail] }])
        }
        let obj: [String: Any] = ["job": r.jobID.uuidString, "source": r.source.path, "files": r.fileCount, "bytes": r.byteCount,
                                  "sealed": r.isSealed, "seconds": r.finished.timeIntervalSince(r.started),
                                  "warnings": r.warnings, "destinations": dests,
                                  "sourceHealth": ["verdict": r.sourceHealth.verdict.rawValue, "findings": r.sourceHealth.findings,
                                                   "retriedReads": r.sourceHealth.retriedReads.count, "failedReads": r.sourceHealth.failedReads.count,
                                                   "slowReads": r.sourceHealth.slowReads, "spotChecks": r.sourceHealth.spotChecks,
                                                   "spotMismatches": r.sourceHealth.spotMismatches.count, "fullyReread": r.sourceHealth.fullyReread,
                                                   "filesReadDifferently": r.sourceHealth.filesReadDifferently]]
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    } else {
        let secs = max(r.finished.timeIntervalSince(r.started), 0.001)
        print("")
        print("\(t(r.source.lastPathComponent)): \(r.fileCount) files, \(ByteCount.format(r.byteCount)) in \(String(format: "%.1f", secs)) s (\(ByteCount.format(UInt64(Double(r.byteCount) / secs)))/s)")
        for d in r.destinations {
            let mark = d.state == .sealed ? "SEALED " : d.state == .copied ? "COPIED " : "FAILED "
            print("  \(mark) \(t(d.url.path))  \(d.filesVerified)/\(r.fileCount) verified" + (d.healed.isEmpty ? "" : ", \(d.healed.count) healed"))
            if let m = d.mhlURL { print("          \(t(m.path))") }
            for f in d.failures.prefix(20) { print("          ✗ \(t(f.description))") }
            if d.failures.count > 20 { print("          … \(d.failures.count - 20) more") }
        }
        let h = r.sourceHealth
        if h.verdict != .good {
            print(h.verdict == .unreliable ? "  SOURCE FAILING: do not format or reuse it." : "  SOURCE WORN: retire it.")
            for f in h.findings { print("          ! \(t(f))") }
        }
        print("  job \(r.jobID.uuidString)")
    }
    // 3: the copies are fine but the source is not to be trusted any more.
    return !r.destinations.allSatisfy { $0.state != .failed } ? 1 : r.sourceHealth.verdict == .unreliable ? 3 : 0
}

func runCopy(_ spec: CopyJobSpec, journal j: Journal, json: Bool, certificate: URL? = nil, project: String = "", label: String = "", pictures: Bool = false) throws -> Int32 {
    try runCopyResult(spec, journal: j, json: json, certificate: certificate, project: project, label: label, pictures: pictures).status
}

func runCopyResult(_ spec: CopyJobSpec, journal j: Journal, json: Bool, certificate: URL? = nil, project: String = "", label: String = "",
                   pictures: Bool = false) throws -> (status: Int32, result: CopyResult) {
    let engine = CopyEngine(journal: j)
    let printer = Printer()
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sig.setEventHandler { stderr("\nStopping after the current chunk… (resume with: replica resume \(spec.id.uuidString))"); engine.cancel() }
    sig.resume()
    if !json { stderr("job \(spec.id.uuidString)") }
    let r = try engine.run(spec) { printer.event($0) }
    if let dir = certificate {
        let info = CardDetector.detect(root: spec.source)
        let author = spec.options.mhlAuthors.first ?? ""
        var cert = Certificate(result: r, options: spec.options, project: ProjectInfo(name: project, shootDay: "", operatorName: author),
                               card: label.isEmpty ? spec.source.lastPathComponent : label, info: info,
                               reportNumber: String(spec.id.uuidString.prefix(8)))
        if pictures, let copy = r.destinations.first(where: { $0.state == .sealed })?.url {
            let clips = ClipAnalyzer.clipList(paths: Array(r.sourceHashes.keys))
            if !json { stderr("picture report: \(clips.count) clips") }
            cert.clips = clips.map { ClipAnalyzer.analyze($0, in: copy) }
        }
        let w = try cert.write(to: dir)
        if !json { stderr("certificate: \(t(w.pdf?.path ?? w.json.path))") }
    }
    return (report(r, json: json), r)
}

// MARK: Cloud

final class CloudPrinter {
    let tty = isatty(STDERR_FILENO) == 1
    func event(_ e: CloudEvent) {
        switch e {
        case .phase(let p):
            if tty { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            if p != .done { stderr("· \(p.rawValue)") }
        case .info(let i): stderr("  \(t(i))")
        case .warning(let w): stderr("! \(t(w))")
        case .fileFailed(let f): stderr("✗ \(t(f.description))")
        case .progress(let p):
            guard tty else { return }
            let pct = p.totalBytes > 0 ? Double(p.bytes) / Double(p.totalBytes) * 100 : Double(p.filesDone) / Double(max(p.totalFiles, 1)) * 100
            let rate = p.speed > 0 ? "  \(ByteCount.format(UInt64(p.speed)))/s" : ""
            let line = String(format: "  %5.1f%%  %@ / %@  %d/%d files%@  %@", pct, ByteCount.format(p.bytes), ByteCount.format(p.totalBytes),
                              p.filesDone, p.totalFiles, rate, t(String((p.current.first ?? "").suffix(40))))
            FileHandle.standardError.write(Data("\r\u{1B}[K\(line)".utf8))
        }
    }
}

func cloudOptions(_ a: Args, base: CopyOptions) throws -> CloudOptions {
    var o = CloudOptions(copy: base)
    if a.flags.contains("--provider-check") { o.verification = .provider }
    if let n = a.value("--transfers") {
        guard let v = Int(n), (1...64).contains(v) else { throw UsageError("--transfers takes a number from 1 to 64") }
        o.transfers = v
    }
    o.bandwidthLimit = a.value("--bwlimit") ?? ""
    return o
}

func cloudTargets(_ list: [String]) throws -> [CloudTarget] {
    try list.map { s in
        guard let t = CloudTarget.parse(s) else {
            throw UsageError("“\(s)” is not a cloud folder: write account:folder (see `replica cloud accounts`) or an absolute path")
        }
        return t
    }
}

func rclone(_ a: Args) throws -> Rclone {
    try Rclone.standard(configURL: a.value("--rclone-config").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) })
}

func runUpload(_ spec: CloudStageSpec, rclone r: Rclone, journal j: Journal, json: Bool, certificate: URL? = nil, project: String = "",
               label: String = "") throws -> Int32 {
    let copier = CloudCopier(rclone: r, journal: j)
    let printer = CloudPrinter()
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sig.setEventHandler { stderr("\nStopping… (resume with: replica cloud resume \(spec.id.uuidString))"); copier.cancel() }
    sig.resume()
    if !json { stderr("upload \(spec.id.uuidString): \(t(spec.source.path)) → \(t(spec.target.rcloneSpec))") }
    let res = try copier.run(spec) { printer.event($0) }
    if let dir = certificate {
        let author = spec.options.mhlAuthors.first ?? ""
        let cert = Certificate(cloud: res, options: spec.options, project: ProjectInfo(name: project, shootDay: "", operatorName: author),
                               card: label.isEmpty ? spec.source.lastPathComponent : label, info: CardDetector.detect(root: spec.source),
                               reportNumber: String(spec.id.uuidString.prefix(8)))
        let w = try cert.write(to: dir)
        if !json { stderr("certificate: \(t(w.pdf?.path ?? w.json.path))") }
    }
    if json {
        let obj: [String: Any] = ["stage": res.jobID.uuidString, "source": res.source.path, "target": res.target.rcloneSpec,
                                  "state": res.state.rawValue, "files": res.fileCount, "bytes": res.byteCount,
                                  "uploadedFiles": res.uploadedFiles, "uploadedBytes": res.uploadedBytes,
                                  "filesVerified": res.filesVerified, "unchanged": res.unchanged, "healed": res.healed,
                                  "verification": res.verification, "checkedWith": res.verificationHash,
                                  "mhl": res.mhlGeneration as Any, "mhlSHA256": res.mhlSHA256 as Any,
                                  "seconds": res.finished.timeIntervalSince(res.started), "warnings": res.warnings,
                                  "failures": res.failures.map { ["path": $0.path, "kind": $0.kind.rawValue, "detail": $0.detail] }]
        print(String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
    } else {
        let secs = max(res.finished.timeIntervalSince(res.started), 0.001)
        let mark = res.state == .sealed ? "SEALED  " : res.state == .verified ? "VERIFIED" : "FAILED  "
        print("")
        print("\(mark) \(t(res.target.rcloneSpec))  \(res.filesVerified)/\(res.fileCount) verified"
              + (res.unchanged > 0 ? " (\(res.unchanged) already sealed)" : "") + (res.healed.isEmpty ? "" : ", \(res.healed.count) sent again"))
        print("         sent \(res.uploadedFiles) files, \(ByteCount.format(res.uploadedBytes)) in \(String(format: "%.1f", secs)) s · \(res.verification)")
        if let g = res.mhlGeneration { print("         ascmhl/\(t(g))") }
        for f in res.failures.prefix(20) { print("         ✗ \(t(f.description))") }
        if res.failures.count > 20 { print("         … \(res.failures.count - 20) more") }
        print("  stage \(res.jobID.uuidString)")
    }
    return res.state == .failed ? 1 : 0
}

/// A line typed on the terminal; without echo for a secret.
func ask(_ prompt: String, secret: Bool) -> String? {
    if secret {
        var buf = [CChar](repeating: 0, count: 4096)
        guard let p = readpassphrase(prompt, &buf, buf.count, RPP_REQUIRE_TTY) else { return nil }
        let v = String(cString: p)
        for i in buf.indices { buf[i] = 0 }
        return v
    }
    FileHandle.standardError.write(Data(prompt.utf8))
    return readLine()
}

func runCloud(_ a: Args) throws -> Int32 {
    let sub = a.positional.first ?? "accounts"
    switch sub {
    case "accounts":
        let list = try CloudAccounts(rclone: rclone(a)).remotes()
        if a.flags.contains("--json") {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try e.encode(list), as: UTF8.self))
        } else {
            if list.isEmpty { print("No cloud account yet: `replica cloud add <name> <service>` (see `replica cloud services`).") }
            for r in list { print("\(t(r.name)):\t\(t(r.type))") }
        }
        return 0
    case "services":
        for s in CloudService.all {
            print("\(s.id.padding(toLength: 10, withPad: " ", startingAt: 0)) \(s.title)" + (s.browserSignIn ? " (browser sign-in)" : ""))
            if !s.fields.isEmpty { print("           settings: " + s.fields.map { $0.key + ($0.optional ? "?" : "") }.joined(separator: " ")) }
        }
        print("Any other rclone backend: `replica cloud config`.")
        return 0
    case "add":
        guard a.positional.count >= 3 else { throw UsageError("cloud add needs a name and a service (replica cloud services)") }
        let name = a.positional[1]
        guard let service = CloudService.named(a.positional[2]) else { throw UsageError("unknown service \(a.positional[2]); see `replica cloud services`") }
        var values: [String: String] = [:]
        for kv in a.positional.dropFirst(3) {
            guard let eq = kv.firstIndex(of: "=") else { throw UsageError("settings are key=value, not \(kv)") }
            values[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
        // `endpoint=…` given where the form picks a region: that is the picker's "Other…".
        for f in service.fields where values[f.key] == nil && !f.choices.isEmpty {
            if service.fields.contains(where: { $0.shownWhen?.key == f.key && $0.shownWhen?.values.contains(CloudService.otherChoice) == true && values[$0.key] != nil }) {
                values[f.key] = CloudService.otherChoice
            }
        }
        for _ in 0..<2 {                                                   // a choice may show more fields
            for f in service.visibleFields(values) where values[f.key] == nil && !f.optional {
                switch f.kind {
                case .toggle: continue
                case .choice(let choices):
                    guard service.value(f.key, in: values).isEmpty else { continue }     // its default stands
                    stderr("\(f.label):")
                    for c in choices where !c.value.isEmpty { stderr("  \(c.value == CloudService.otherChoice ? "(give \(service.fields.filter { $0.shownWhen?.key == f.key }.map(\.key).joined(separator: ", ")) instead)" : c.value) — \(c.label)") }
                    guard let v = ask("\(f.key): ", secret: false), !v.isEmpty else { throw UsageError("\(f.key) is needed") }
                    values[f.key] = v
                case .text, .secret:
                    guard let v = ask("\(f.label)\(f.placeholder.isEmpty ? "" : " (\(f.placeholder))"): ", secret: f.kind == .secret), !v.isEmpty else {
                        throw UsageError("\(f.key) is needed")
                    }
                    values[f.key] = v
                }
            }
        }
        if let missing = service.missing(values).first { throw UsageError("\(missing.key) is needed") }
        if let p = service.problem(values, flags: values.filter { $0.value == "true" }.mapValues { _ in true }) { throw UsageError(p) }
        if let advice = service.advice(values) { stderr("Note: \(advice)") }
        let accounts = try CloudAccounts(rclone: rclone(a))
        var q = try accounts.create(name: name, type: service.type, parameters: service.parameters(values))
        do {
            while let question = q {
                if !question.error.isEmpty { stderr("! \(t(question.error))") }
                if question.isBrowserSignIn {
                    stderr("Sign in in the browser that opens now; AlphaReplica waits for it.")
                    q = try accounts.answer(question, with: "true")
                    continue
                }
                let o = question.option
                stderr(t(o.help))
                for e in o.examples { stderr("  \(t(e.value))\(e.help.isEmpty ? "" : " — \(t(e.help))")") }
                let typed = ask("\(o.name)\(o.defaultValue.isEmpty ? "" : " [\(o.defaultValue)]"): ", secret: o.isPassword) ?? ""
                q = try accounts.answer(question, with: typed.isEmpty ? o.defaultValue : typed)
            }
        } catch {
            try? accounts.delete(name)
            throw error
        }
        // Tested once, as the app does (SFTP: the server's key is pinned on this first connection).
        let test = try accounts.checkAccount(name, type: service.type, bucket: service.bucket(values), pinHostKey: true)
        if let key = test.hostKey { print("Server identity: \(t(key)). Compare it with the fingerprint the server's administrator gives you.") }
        guard test.works else {
            stderr("! \(t(test.message))")
            if !test.detail.isEmpty { stderr("  rclone: \(t(test.detail))") }
            stderr("The account was kept; fix it with `replica cloud remove \(t(name))` and add it again.")
            return 1
        }
        print(t(test.message))
        print("\(t(name)): ready. Use it as \(t(name)):<folder>, e.g. `replica cloud check \(t(name)):\(service.pathHint)`.")
        if !service.note.isEmpty { print(t(service.note)) }
        return 0
    case "remove":
        guard a.positional.count >= 2 else { throw UsageError("cloud remove needs an account name") }
        try CloudAccounts(rclone: rclone(a)).delete(a.positional[1])
        return 0
    case "check":
        guard a.positional.count >= 2, let target = CloudTarget.parse(a.positional[1]) else { throw UsageError("cloud check needs account:folder") }
        let n = try CloudAccounts(rclone: rclone(a)).check(target)
        print("\(t(target.rcloneSpec)): reachable, \(n) item\(n == 1 ? "" : "s") at the top level")
        return 0
    case "config":
        return try rclone(a).runInteractive(["config"])
    case "stages":
        let j = try journal(a)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        for st in try j.stages(kind: "cloud") {
            guard let spec = try? JSONDecoder().decode(CloudStageSpec.self, from: st.spec) else { continue }
            print("\(st.id.uuidString)  \(st.state.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(f.string(from: st.updated))  \(t(spec.source.path)) → \(t(spec.target.rcloneSpec))")
        }
        return 0
    case "resume":
        guard a.positional.count >= 2, let id = UUID(uuidString: a.positional[1]) else { throw UsageError("cloud resume needs a stage id") }
        let j = try journal(a)
        guard let st = try j.stages(kind: "cloud").first(where: { $0.id == id }),
              let spec = try? JSONDecoder().decode(CloudStageSpec.self, from: st.spec) else { throw UsageError("no upload \(id) in \(j.url.path)") }
        return try runUpload(spec, rclone: rclone(a), journal: j, json: a.flags.contains("--json"))
    default:
        throw UsageError("cloud: accounts, services, add, remove, check, config, stages or resume")
    }
}

/// Run an async call from the synchronous CLI.
func blocking<T: Sendable>(_ f: @escaping @Sendable () async -> T) -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached { box.value = await f(); sem.signal() }
    sem.wait()
    return box.value!
}
final class ResultBox<T>: @unchecked Sendable { var value: T? }

func main() -> Int32 {
    let argv = CommandLine.arguments
    guard argv.count >= 2 else { print(usage); return 2 }
    do {
        let a = try Args(argv.dropFirst(2))
        // `--as` and `--merge` name and merge the folders of `tape write`: nowhere else.
        try a.refuse(["--as": "tape write", "--merge": "tape write"], unless: argv[1] == "tape" && a.positional.first == "write")
        switch argv[1] {
        case "copy":
            guard a.positional.count >= 1 else { throw UsageError("copy needs a source and at least one destination") }
            let src = URL(fileURLWithPath: (a.positional[0] as NSString).expandingTildeInPath).standardizedFileURL
            let label = a.value("--label") ?? src.lastPathComponent
            let dests = a.positional.dropFirst().map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.appendingPathComponent(label, isDirectory: true)
            }
            var opt = CopyOptions()
            if let h = a.value("--hash") { opt.algorithms = try HashAlgorithm.parseList(h) }
            if a.flags.contains("--size-only") { opt.verification = .sizeOnly }
            if a.flags.contains("--reread-source") { opt.rereadSource = true }
            if a.flags.contains("--incremental") { opt.incremental = true }
            opt.readAhead(from: src)
            opt.mhlAuthors = a.options["--author"] ?? []
            let cert = a.value("--certificate").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let clouds = try cloudTargets(a.options["--cloud"] ?? [])
            let json = a.flags.contains("--json")
            if dests.isEmpty && clouds.isEmpty { throw UsageError("copy needs a source and at least one destination") }
            var status: Int32 = 0
            var from = src
            if !dests.isEmpty {
                let r = try runCopyResult(CopyJobSpec(source: src, destinations: Array(dests), options: opt), journal: journal(a),
                                          json: json, certificate: cert, project: a.value("--project") ?? "", label: label,
                                          pictures: a.flags.contains("--pictures"))
                status = r.status
                guard !clouds.isEmpty else { return status }
                // The cloud copies come from a sealed copy, never from an unproven one (the card can go back meanwhile).
                guard let sealed = r.result.destinations.first(where: { $0.state == .sealed })?.url else {
                    stderr("✗ no destination is sealed: nothing is sent to the cloud")
                    return 1
                }
                from = sealed
            }
            let rc = try rclone(a)
            let j = try journal(a)
            for target in clouds {
                let spec = CloudStageSpec(source: from, target: target.appending(label), options: try cloudOptions(a, base: opt))
                status = max(status, try runUpload(spec, rclone: rc, journal: j, json: json, certificate: cert,
                                                   project: a.value("--project") ?? "", label: label))
            }
            return status

        case "upload":
            guard a.positional.count >= 2 else { throw UsageError("upload needs a folder and at least one account:folder") }
            let src = URL(fileURLWithPath: (a.positional[0] as NSString).expandingTildeInPath).standardizedFileURL
            let label = a.value("--label") ?? src.lastPathComponent
            var base = CopyOptions()
            if let h = a.value("--hash") { base.algorithms = try HashAlgorithm.parseList(h) }
            if a.flags.contains("--incremental") { base.incremental = true }
            base.mhlAuthors = a.options["--author"] ?? []
            let targets = try cloudTargets(Array(a.positional.dropFirst()))
            let rc = try rclone(a)
            let j = try journal(a)
            let cert = a.value("--certificate").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            var status: Int32 = 0
            for target in targets {
                let spec = CloudStageSpec(source: src, target: target.appending(label), options: try cloudOptions(a, base: base))
                status = max(status, try runUpload(spec, rclone: rc, journal: j, json: a.flags.contains("--json"), certificate: cert,
                                                   project: a.value("--project") ?? "", label: label))
            }
            return status

        case "cloud":
            return try runCloud(a)

        case "batch":
            return runBatch(a)

        case "resume":
            guard let s = a.positional.first, let id = UUID(uuidString: s) else { throw UsageError("resume needs a job id") }
            let j = try journal(a)
            guard let job = try j.job(id) else { throw UsageError("no job \(s) in \(j.url.path)") }
            return try runCopy(job.spec, journal: j, json: a.flags.contains("--json"))

        case "jobs":
            let j = try journal(a)
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
            for job in try j.jobs() {
                print("\(job.spec.id.uuidString)  \(job.state.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(f.string(from: job.updated))  \(t(job.spec.source.path)) → \(job.spec.destinations.count) dest")
            }
            return 0

        case "sync":
            return runSync(a)

        case "verify":
            guard let p = a.positional.first else { throw UsageError("verify needs a folder") }
            let root = URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
            let r = try MHLVerifier.verify(root: root)
            print("\(r.verified.count) verified, \(r.mismatched.count) mismatched, \(r.missing.count) missing, \(r.unrecorded.count) not in history")
            for m in r.mismatched { print("  ✗ \(t(m.path)): \(m.algorithm.name) expected \(t(m.expected)), found \(m.found)") }
            for m in r.missing { print("  ✗ missing: \(t(m))") }
            for u in r.unreadable { print("  ✗ unreadable: \(t(u.path)) (\(t(u.error)))") }
            for c in r.chainProblems { print("  ✗ chain: \(t(c))") }
            for u in r.unrecorded.prefix(20) { print("  ? not in history: \(t(u))") }
            return r.isClean ? 0 : 1

        case "hash":
            guard !a.positional.isEmpty else { throw UsageError("hash needs at least one file") }
            let algos = try a.value("--hash").map(HashAlgorithm.parseList) ?? [.xxh128]
            for p in a.positional {
                let h = try FileHasher.hash(url: URL(fileURLWithPath: p), algorithms: algos)
                for al in algos { print("\(al.name)  \(h[al]!)  \(t(p))") }
            }
            return 0

        case "tapes":
            let d = try tapeDriver(a)
            let checks = d.preflight()
            // Never query a drive another program has mounted (Canister on the archive Mac): the process
            // list (LTFS) or the library (simulated) says who holds it. LTFS lists the drives only when
            // no ltfs process holds one; a held drive is still reported, from the process list.
            let busy = d is LTFSDriver ? LTFSDriver.busyDrives() : [:]
            var drives = busy.isEmpty || !(d is LTFSDriver) ? ((try? d.drives()) ?? []) : []
            for id in busy.keys.sorted() where !drives.contains(where: { $0.id == id }) { drives.append(TapeDrive(id: id, model: "", serial: "")) }
            var holders: [String: DriveHolder] = [:]
            for dr in drives { if let h = d.holder(of: dr.id) { holders[dr.id] = h } }
            // A free drive is asked first without loading anything; only a loaded cartridge is mounted
            // read-only to read its name, never one somebody holds, never one in the drive's mouth.
            var loaded: [String: String] = [:]
            if a.flags.contains("--loaded") {
                for dr in drives where holders[dr.id] == nil {
                    switch TapeLook.seen(driver: d, drive: dr.id) {
                    case .success(.loaded(let info)): loaded[dr.id] = info?.name ?? "(blank or not LTFS)"
                    case .success(.empty): loaded[dr.id] = "empty"
                    case .success(.inMouth(let name)): loaded[dr.id] = "ejected (in the drive's mouth)\(name.map { ": \($0)" } ?? "")"
                    case .success(.notReady(let why)): loaded[dr.id] = "? \(why)"
                    case .failure(let e): loaded[dr.id] = "✗ \(e)"
                    }
                }
            }
            if a.flags.contains("--json") {
                var obj: [String: Any] = ["drives": drives.map { dr in
                    var o: [String: Any] = ["id": dr.id, "model": dr.model, "serial": dr.serial]
                    if let l = loaded[dr.id] { o["loaded"] = l }
                    if let h = holders[dr.id] {
                        o["heldBy"] = ["owner": h.owner, "pid": h.pid as Any, "tape": h.tape as Any, "mountPoint": h.mountPoint as Any,
                                       "alphaReplica": h.isAlphaReplica]
                    }
                    return o
                },
                                          "checks": checks.map { ["title": $0.title, "ok": $0.state == .ok, "detail": $0.detail] }]
                // Kept for readers of 0.2: the first drive another program holds.
                if let (id, b) = busy.sorted(by: { $0.key < $1.key }).first {
                    obj["busy"] = ["drive": id, "owner": b.owner, "tape": b.tape as Any, "mountPoint": b.mountPoint]
                }
                print(String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            } else {
                for c in checks { print("\(c.state == .ok ? "✓" : c.state == .warning ? "!" : "✗") \(t(c.title)): \(t(c.detail))") }
                for dr in drives {
                    let who = holders[dr.id].map { "held by \(t($0.description))" } ?? loaded[dr.id].map(t) ?? "free"
                    print("  drive \(t(dr.id))\(dr.serial.isEmpty ? "" : " (\(t(dr.serial)))"): \(who)")
                }
            }
            return checks.contains { $0.state == .failed } ? 1 : 0

        case "tape" where a.positional.first == "format":
            guard let name = a.value("--name") else { throw UsageError("tape format needs --name NAME") }
            let drive = a.value("--drive") ?? "0"
            let d = try tapeDriver(a)
            if let h = d.holder(of: drive) {
                print("✗ drive \(t(drive)) is in use by \(t(h.description))\(h.mountPoint.map { " (\(t($0)))" } ?? ""); nothing was done")
                return 1
            }
            let format = TapeFormat(name: name, serial: a.value("--serial") ?? TapeFormat.serial(forName: name),
                                    discovery: !a.flags.contains("--no-discovery"), netflix: a.flags.contains("--no-compression"))
            if let why = format.problems.first { throw UsageError(why) }
            // The volume to destroy is the one named after --erase, checked against the tape itself
            // under the drive's claim, right before mkltfs: nothing read earlier is trusted.
            let confirmed = a.value("--erase")
            let catalog = try openCatalog(a)
            print("Formatting drive \(t(drive)) as \(t(name)) (serial \(format.serial)\(confirmed.map { ", erasing the volume \(t($0))" } ?? ""))")
            let start = Date()
            // As the TAPE pane: the catalogue records the tape and its format date, and an erased
            // tape's entries go (its files are gone).
            let warnings: [String]
            do {
                warnings = try TapeFormatting.format(format, drive: drive, driver: d, catalog: catalog, generation: nil, confirmed: confirmed)
            } catch let e as TapeFormatting.NotTheTapeConfirmed {
                if let found = e.found, confirmed == nil { print("✗ drive \(t(drive)) holds the LTFS volume \(t(found)): to destroy it, add --erase \(t(found)); nothing was done") }
                else { print("✗ \(t(e.description))") }
                return 1
            } catch let e as TapeError {
                // Refused before anything was done (a cartridge in the drive's mouth, a drive not ready…).
                print("✗ \(t(e.description))")
                return 1
            }
            let now = try d.loadedTape(in: drive)
            guard now == name else { print("✗ after formatting, drive \(t(drive)) reads \(t(now ?? "a blank tape"))"); return 1 }
            print("✓ \(t(name)) formatted in \(Int(Date().timeIntervalSince(start))) s and mounted back")
            if let confirmed, confirmed != name { print("  \(t(confirmed)) removed from the catalogue (its files are gone)") }
            for w in warnings { print("! \(t(w))") }
            print("  recorded in the catalogue (\(t(catalog.url.path)))")
            return 0

        case "tape" where a.positional.first == "probe":
            // Read-only: TEST UNIT READY and nothing else, never to a drive somebody uses.
            let d = try tapeDriver(a)
            let ids: [String]
            if a.flags.contains("--all") {
                if let f = d as? FolderTapeDriver { ids = ((try? f.drives()) ?? []).map(\.id) }
                else { ids = (0..<TapePresence.driveCountIOKit()).map(String.init) }
                if ids.isEmpty { print("✗ macOS lists no tape drive"); return 1 }
            } else { ids = [a.value("--drive") ?? "0"] }
            var failed = false
            for id in ids {
                let raw = a.flags.contains("--raw") ? (d as? LTFSDriver)?.probeOwnMount(drive: id, mountFirst: true) : nil
                guard let answer = raw ?? d.probe(drive: id) else { print("✗ drive \(t(id)): this driver has no probe"); failed = true; continue }
                let remembered = d.ejectedTape(in: id)?.tape
                var line = answer.line
                if answer.presence == .inMouth, let remembered { line += " — AlphaReplica ejected \(remembered) there" }
                if case .notReady = answer.presence { failed = true }
                print("\(answer.wasSent && answer.outcome == .answered ? "✓" : answer.wasSent ? "✗" : "–") \(t(line))")
            }
            return failed ? 1 : 0

        case "tape" where a.positional.first == "index":
            let drive = a.value("--drive") ?? "0"
            let d = try tapeDriver(a)
            let cat = try openCatalog(a)
            if let h = d.holder(of: drive) { print("✗ drive \(t(drive)) is in use by \(t(h.description)); nothing was done"); return 1 }
            let name: String
            if let want = a.value("--tape") { name = want }
            else {
                guard let info = try TapeLook.info(driver: d, drive: drive, mayLoad: false) else {
                    print("✗ drive \(t(drive)) holds a blank tape or one that is not LTFS: nothing to read"); return 1
                }
                name = info.name
            }
            let hash = a.flags.contains("--hash")
            print("  drive \(t(drive)) · \(t(name)): reading its contents\(hash ? " and every file (hours)" : "")")
            var last = Date.distantPast
            let r = try TapeIndexer.readTape(drive: drive, tape: name, driver: d, catalog: cat, hash: hash) { p in
                guard Date().timeIntervalSince(last) >= 5 else { return }
                last = Date()
                switch p.phase {
                case .indexing: stderr("  \(p.filesDone) files listed\(p.currentFile.map { " · \(t($0))" } ?? "")")
                case .hashing: stderr("  \(p.filesDone) of \(p.filesTotal) files hashed · \(ByteCount.format(p.bytesDone)) of \(ByteCount.format(p.bytesTotal))")
                }
            }
            print("✓ \(t(name)): \(r.files) files, \(ByteCount.format(r.bytes)), \(r.withHash) with a hash\(hash ? " (\(r.hashed) read)" : r.fromLists > 0 ? " (\(r.fromLists) from the hash lists on the tape)" : "")")
            for u in r.unreadable.prefix(20) { print("  ! \(t(u.path)): \(t(u.why))") }
            print("  catalogued; replica catalog export <folder> writes it for other tools")
            return r.unreadable.isEmpty ? 0 : 1

        case "tape" where a.positional.first == "load":
            let drive = a.value("--drive") ?? "0"
            let d = try tapeDriver(a)
            if let h = d.holder(of: drive) {
                print("✗ drive \(t(drive)) is in use by \(t(h.description)); nothing was done")
                return 1
            }
            let remembered = d.ejectedTape(in: drive)?.tape
            let presence = d.presence(of: drive)
            switch presence {
            case .empty?: print("✗ no tape in drive \(t(drive))"); return 1
            case .notReady(let why)?: print("✗ drive \(t(drive)) did not say what it holds (\(t(why))); nothing was loaded"); return 1
            case .loaded?: print("  drive \(t(drive)) has its cartridge loaded already")
            case .inMouth?, nil: break
            }
            if let want = a.value("--tape"), presence != .loaded, remembered != want, !a.flags.contains("--force") {
                print("✗ drive \(t(drive)) holds \(remembered.map { "\(t($0)) (ejected by AlphaReplica)" } ?? "a cartridge AlphaReplica did not eject"), not \(t(want)): not loaded (--force loads it all the same)")
                return 1
            }
            // In the drive's mouth (the drive said so) is not the same as « no probe » (nobody asked).
            if presence == .inMouth { print("  drive \(t(drive)): a cartridge is in the drive's mouth (\(remembered.map { "\(t($0)), ejected by AlphaReplica" } ?? "AlphaReplica did not eject it: its name is not known")): loading it") }
            if presence == nil { print("  drive \(t(drive)) cannot be asked without loading (no probe)\(remembered.map { "; AlphaReplica ejected \(t($0)) there" } ?? ""): loading whatever it holds") }
            do {
                let info = try TapeLook.reload(driver: d, drive: drive, tape: a.value("--tape"))
                print("✓ drive \(t(drive)): \(t(info?.name ?? "a blank or non-LTFS tape")) loaded")
                return 0
            } catch {
                print("✗ \(t("\(error)"))")
                return 1
            }

        case "tape" where a.positional.first == "eject":
            // Only an unmounted tape in a drive nobody uses (LTFS: an `-o ro -o eject` mount, then unmount;
            // with --tape, a read-only mount reads its name first).
            let drive = a.value("--drive") ?? "0"
            let d = try tapeDriver(a)
            if let h = d.holder(of: drive) {
                print("✗ drive \(t(drive)) is in use by \(t(h.description))\(h.mountPoint.map { " (\(t($0)))" } ?? ""); nothing was done")
                return 1
            }
            // The drive is looked at after: « ejected » only when it answers empty.
            let outcome: TapeEject.Outcome
            do { outcome = try TapeEject.ejectAndLook(driver: d, drive: drive, tape: a.value("--tape")) }
            catch { print("✗ \(t("\(error)"))"); return 1 }
            print("\(outcome.isEjected ? "✓" : "✗") \(t(outcome.words(drive: drive, tape: a.value("--tape"))))")
            return outcome.isEjected ? 0 : 1

        case "tape" where a.positional.first == "write" && a.flags.contains("--duplicate"):
            // `--tape A --drive 0 --tape B --drive 1 --duplicate`: the same folders on both tapes at once.
            let folders = a.positional.dropFirst().map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
            let tapes = a.options["--tape"] ?? [], drives = a.options["--drive"] ?? []
            guard !folders.isEmpty, tapes.count == 2, drives.count == 2 else {
                throw UsageError("tape write --duplicate needs --tape A --drive N --tape B --drive M and at least one folder")
            }
            setlinebuf(stdout)
            let driver = try tapeDriver(a)
            for d in drives { if let h = driver.holder(of: d) { print("✗ drive \(t(d)) is in use by \(t(h.description)); nothing was done"); return 1 } }
            let catalog = try openCatalog(a)
            var opt = CopyOptions()
            if let h = a.value("--hash") { opt.algorithms = try HashAlgorithm.parseList(h) }
            opt.incremental = true
            let units = try tapeWriteUnits(a)
            let session = TapeSession(driver: driver, catalog: catalog)
            session.holdFullSpeed = !a.flags.contains("--no-full-speed")
            let stops = SignalStops { first in
                stderr("\n\(first): stopping — the item being written is not sealed; both tapes are unmounted cleanly. Press Ctrl-C again to quit at once.")
                session.cancel()
            }
            defer { stops.cancel() }
            let lock = NSLock()
            // Progress per tape, every 10 s, as the single write prints it.
            var progress = tapes.map { TapeSessionProgress(tape: $0, items: units.map { .init(name: $0.name, bytes: $0.bytes) }) }
            var lastLine = Date()
            let r = try session.writeDuplicate(units: units, targets: [.init(tape: tapes[0], drive: drives[0]), .init(tape: tapes[1], drive: drives[1])],
                                               generation: nil, options: opt) { e in
                lock.lock(); defer { lock.unlock() }
                switch e {
                case .status(let line): print(t(line))
                case .unit(let name, .progress(let p)):
                    for i in progress.indices {
                        var q = p
                        q.destinationBytes = [p.destinationBytes.count > i ? p.destinationBytes[i] : 0]
                        progress[i].update(item: name, q)
                    }
                    guard Date().timeIntervalSince(lastLine) >= 10 else { return }
                    lastLine = Date()
                    let parts = progress.map { pr in
                        String(format: "%@ %3.0f %% %.0f MB/s", t(pr.tape), pr.fraction * 100, (pr.rate ?? 0) / 1e6)
                    }
                    print("  \(progress[0].isReadingBack ? "read back" : "written  ")  " + parts.joined(separator: "  ·  "))
                case .unit(let name, .warning(let w)): print("! \(t(name)): \(t(w))")
                default: break
                }
            }
            for (i, pr) in progress.enumerated() {
                for pass in [false, true] {
                    guard let st = pr.stats(readingBack: pass) else { continue }
                    print(String(format: "%@ %@: %.0f MB/s on average, peak %.0f, standing still %.0f s", t(tapes[i]), pass ? "read back" : "written", st.average / 1e6, st.peak / 1e6, st.stalled))
                }
            }
            for (i, res) in r.results.enumerated() {
                for u in res.sealedUnits { print("✓ \(t(u)) sealed on \(t(tapes[i]))") }
                for w in res.warnings { print("! \(t(tapes[i])): \(t(w))") }
                for f in res.failedUnits { print("✗ \(t(f.unit)) not archived on \(t(tapes[i])): \(t(f.why))") }
                if let why = res.stopped { print("✗ \(t(tapes[i])): stopped: \(t(why))") }
            }
            print("\(r.sealedOnAll.count) of \(units.count) archived on both tapes")
            // Non-zero too when something is not as reported: a tape left mounted, bytes on the Mac's
            // disk, sealed files in no catalogue (`Result.unresolved`).
            return r.isClean ? 0 : 1

        case "tape":
            guard a.positional.first == "write" else { throw UsageError("tape needs a subcommand: write, format, eject, load or probe") }
            let folders = a.positional.dropFirst().map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
            guard !folders.isEmpty, let tape = a.value("--tape") else { throw UsageError("tape write needs --tape NAME and at least one folder") }
            // Two tapes or two drives without --duplicate would write only the last one named.
            if (a.options["--tape"]?.count ?? 0) > 1 || (a.options["--drive"]?.count ?? 0) > 1 {
                throw UsageError("tape write takes one --tape and one --drive; to write two tapes at once add --duplicate")
            }
            let drive = a.value("--drive") ?? "0"
            setlinebuf(stdout)   // a session lasts hours: each line shows as it is printed, in a file or a pipe too
            // A drive another program has mounted (Canister on the archive Mac), or another AlphaReplica
            // process uses, is never opened.
            let driver = try tapeDriver(a)
            if let h = driver.holder(of: drive) {
                print("✗ drive \(t(drive)) is in use by \(t(h.description))\(h.mountPoint.map { " (\(t($0)))" } ?? ""); nothing was done")
                return 1
            }
            let catalog = try openCatalog(a)
            var opt = CopyOptions()
            if let h = a.value("--hash") { opt.algorithms = try HashAlgorithm.parseList(h) }
            opt.incremental = true
            // A link to a folder (a share's folder linked from elsewhere) is archived under the link's name.
            let units = try tapeWriteUnits(a)
            var progress = TapeSessionProgress(tape: tape, items: units.map { .init(name: $0.name, bytes: $0.bytes) })
            let lock = NSLock()
            var lastLine = Date()
            let session = TapeSession(driver: driver, catalog: catalog)
            session.holdFullSpeed = !a.flags.contains("--no-full-speed")
            // Ctrl-C, a TERM (a logout, launchd, kill) or a HUP (the SSH session dropped) stops the session as Stop does in the app:
            // nothing more is written, and the tape is unmounted cleanly, LTFS writing its last index.
            // A second one quits at once: the tape then stays mounted (the next look at the drive
            // unmounts it).
            let stops = SignalStops { first in
                stderr("\n\(first): stopping — the item being written is not sealed; \(t(tape)) is unmounted cleanly once the drive is free (LTFS writes its index). Press Ctrl-C again to quit at once, leaving the tape mounted.")
                session.cancel()
            }
            defer { stops.cancel() }
            let r = try session
                .write(units: units, to: tape, drive: drive, generation: nil, formatIfBlank: false, options: opt) { e in
                    lock.lock(); defer { lock.unlock() }
                    switch e {
                    case .status(let line): print(t(line))
                    case .unit(let name, .progress(let p)):
                        progress.update(item: name, p)
                        guard Date().timeIntervalSince(lastLine) >= 10, let rate = progress.rate else { return }
                        lastLine = Date()
                        print(String(format: "  %@ %3.0f %%  %.0f MB/s", progress.isReadingBack ? "read back" : "written  ", progress.fraction * 100, rate / 1e6))
                    case .unit(let name, .warning(let w)): print("! \(t(name)): \(t(w))")
                    case .unit: break
                    }
                }
            for pass in [false, true] {
                guard let st = progress.stats(readingBack: pass) else { continue }
                print(String(format: "%@: %.0f MB/s on average, peak %.0f, standing still %.0f s", pass ? "read back" : "written", st.average / 1e6, st.peak / 1e6, st.stalled))
            }
            for u in r.sealedUnits { print("✓ \(t(u)) sealed on \(t(tape))") }
            for w in r.warnings { print("! \(t(w))") }
            if let why = r.stopped { print("✗ stopped: \(t(why))") }
            for f in r.failedUnits { print("✗ \(t(f.unit)): \(t(f.why))") }
            return r.isClean ? 0 : 1

        case "drive":
            let hw = TapeHardware.inventory()
            let catalogue = FirmwareCatalog.current()
            if a.positional.first == "scan" || a.positional.first == "update-firmware" {
                guard let tool = ITDTTool.locate() else { stderr("✗ \(ITDTTool.Refusal.noITDT)"); return 1 }
                // ITDT opens every drive to list it: never while LTFS or Canister holds one.
                let busy = ITDTTool.busy()
                if !busy.isEmpty { busy.forEach { stderr("✗ \($0)") }; return 1 }
                // Every drive's lock is taken while ITDT runs: the app's looks and probes, and any
                // other `replica`, keep off (they also see ITDT in the process list).
                let locks = LTFSDriver()
                var held: [String] = []
                defer { for id in held { locks.release(drive: id) } }
                for id in (0..<max(TapePresence.driveCountIOKit(), 1)).map(String.init) {
                    do { try locks.claim(drive: id); held.append(id) } catch { stderr("✗ \(t("\(error)"))"); return 1 }
                }
                let scanned = ITDTTool.scan(tool: tool)
                if a.positional.first == "scan" {
                    if scanned.isEmpty { print("ITDT lists no drive.") }
                    for d in scanned { print("\(t(d.name))  \(t(d.model))  \(t(d.firmware))  S/N \(t(d.serial))") }
                    return 0
                }
                guard let f = a.value("--file") else { throw UsageError("update-firmware needs --file <firmware.fmrz>") }
                guard let device = a.value("--device") else { throw UsageError("update-firmware needs --device <ITDT name>; `replica drive scan` lists them") }
                let file = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
                let target = scanned.first { $0.name == device }
                let norm = { (s: String) in s.uppercased().filter { $0.isLetter || $0.isNumber } }
                let drive = target.flatMap { tg in hw.first { norm($0.model) == norm(tg.model) } }
                    ?? TapeHardware(vendor: "", model: target?.model ?? "?", firmware: target?.firmware ?? "?")
                let sha = try? MacFUSEInstaller.sha256(of: file)
                if let sha { stderr("\(t(file.lastPathComponent)) SHA-256 \(sha) — compare with the vendor's download page") }
                let refusals = ITDTTool.preflight(drive: drive, file: file, confirmation: a.value("--confirm") ?? "", tool: tool,
                                                  target: target, scanned: scanned, fileSHA256: sha, catalog: catalogue)
                if !refusals.isEmpty { refusals.forEach { stderr("✗ \($0)") }; return 1 }
                guard let target else { return 1 }
                stderr("Flashing \(t(file.lastPathComponent)) onto \(t(target.name)): \(t(target.model)) S/N \(t(target.serial)) (\(t(target.firmware))). Do not interrupt or power off.")
                let r = ITDTTool.updateFirmware(tool: tool, device: target.name, file: file) { print(t($0)) }
                print(r.passed ? "PASSED — power-cycle the drive, then run `replica drive` to read the new firmware." : "FAILED — see the output above; do not power off until the drive is idle.")
                return r.passed ? 0 : 1
            }
            let comps = Components.detect()
            let latest = blocking { await Components.latest() }
            if a.flags.contains("--json") {
                var drives: [[String: Any]] = []
                for d in hw {
                    var o: [String: Any] = ["vendor": d.vendor, "model": d.model, "firmware": d.firmware, "adapter": d.adapter as Any, "sasAddress": d.sasAddress as Any]
                    o["firmwareStatus"] = "\(catalogue.status(of: d))"
                    drives.append(o)
                }
                let obj: [String: Any] = ["drives": drives,
                    "macFUSE": ["installed": comps.macFUSE.installed as Any, "loaded": comps.macFUSE.loaded, "staged": comps.macFUSE.staged, "latest": latest.macFUSE as Any],
                    "ltfs": comps.ltfs.map { ["path": $0.path, "version": $0.version as Any, "origin": $0.origin] },
                    "ltfsLatestOpenSource": latest.ltfsOpenSource as Any,
                    "itdt": comps.itdt.map { ["path": $0.path, "version": $0.version as Any] } as Any,
                    "firmwareCatalogue": catalogue.updated]
                print(String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
                return 0
            }
            if hw.isEmpty { print("No tape drive in macOS's SAS inventory.") }
            for d in hw {
                let st: String
                switch catalogue.status(of: d) {
                case .upToDate(let v): st = "✓ \(v) — latest"
                case .updateAvailable(let c, let l): st = "↑ \(c) → \(l) available"
                case .newerThanCatalogue(let c, let l): st = "✓ \(c) (newer than the catalogue's \(l))"
                case .vendorLocked(let n): st = "– \(d.firmware): \(n)"
                case .unknown(let n): st = "? \(d.firmware): \(n)"
                }
                print("\(d.vendor) \(d.model)  firmware \(st)  via \(d.adapter ?? "?")")
            }
            let mf = comps.macFUSE
            print("macFUSE \(mf.installed ?? "not installed")\(mf.loaded ? ", loaded" : mf.staged ? ", waiting for approval in System Settings" : mf.installed != nil ? ", not loaded" : "")"
                  + (latest.macFUSE.map { $0 == mf.installed ? " (latest)" : " — latest \($0)" } ?? ""))
            for l in comps.ltfs { print("LTFS \(l.version ?? "?") — \(l.path) (\(l.origin))") }
            if comps.ltfs.isEmpty { print("LTFS not installed") }
            if let o = latest.ltfsOpenSource { print("LTFS latest open-source release: \(o)") }
            print(comps.itdt.map { "ITDT \($0.version ?? "?") — \($0.path)" } ?? "ITDT not installed (needed only to update drive firmware)")
            return 0

        case "catalog":
            let cat = try openCatalog(a)
            let sub = a.positional.first ?? "list"
            switch sub {
            case "import-canister":
                guard a.positional.count >= 2 else { throw UsageError("import-canister needs Canister's data folder") }
                let s = try CanisterImport.run(canisterFolder: URL(fileURLWithPath: (a.positional[1] as NSString).expandingTildeInPath),
                                               into: cat, padDigits: a.value("--pad").flatMap(Int.init),
                                               progress: { stderr("  \($0)") })
                print("\(s.tapes.count) tapes, \(s.files) files (\(s.filesWithoutSize) without size), \(s.hashLists) hash lists")
            case "import-cockpit":
                guard let raw = a.value("--url") else { throw UsageError("import-cockpit needs --url <cockpit address>") }
                guard let base = SecureURL.acceptable(raw) else { throw UsageError("--url: \(SecureURL.problem(raw) ?? "not usable")") }
                var token = ProcessInfo.processInfo.environment["REPLICA_COCKPIT_TOKEN"]
                if let f = a.value("--token-file") {
                    token = try String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let planner = CockpitCatalogue.HTTP(baseURL: base, token: token)
                let r = blocking { () async -> Result<CockpitCatalogueImport.Summary, Error> in
                    do { return .success(try await CockpitCatalogueImport.run(from: planner, into: cat, progress: { stderr("  \($0)") })) }
                    catch { return .failure(error) }
                }
                let s = try r.get()
                print("\(s.imported.count) tapes imported (\(s.files) files), \(s.unchanged) unchanged, \(s.skipped.count) skipped, \(s.failed.count) failed, \(s.removed.count) removed")
                for f in s.failed { print("  \(t(f.tape)): \(f.why)") }
                if !s.failed.isEmpty { exit(1) }
            case "search":
                // Through the search index when there is one (the app keeps it; `catalog index` builds it).
                let text = a.positional.dropFirst().joined(separator: " ")
                let indexURL = TapeSearchIndex.url(beside: cat.url)
                let rows: [TapeCatalog.FileRow]
                if FileManager.default.fileExists(atPath: indexURL.path) {
                    let r = CatalogueSearch.run(text, tapes: try cat.tapes().map(\.name), revisions: try cat.revisions(), catalog: cat,
                                                index: try? TapeSearchIndex(url: indexURL), limit: 500)
                    rows = r.rows
                    if !r.cut.isEmpty { stderr("replica: more than 500 files match on \(r.cut.count) tape(s); only their first 500 are listed.") }
                } else {
                    rows = try cat.search(text)
                }
                if a.flags.contains("--json") {
                    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
                    print(String(decoding: try e.encode(rows), as: UTF8.self))
                } else { for r in rows { print("\(t(r.tape))\t\(ByteCount.format(r.size))\t\(t(r.path))") } }
            case "index":
                // The search index beside the catalogue: each tape new or changed since is read again.
                let index = try TapeSearchIndex(url: TapeSearchIndex.url(beside: cat.url))
                let work = try index.work(against: try cat.revisions())
                for tp in work.drop { try index.drop(tp) }
                for (i, tp) in work.build.enumerated() {
                    let start = Date()
                    try index.build(tp, from: cat)
                    stderr("  \(i + 1)/\(work.build.count) \(t(tp)) (\(String(format: "%.1f", Date().timeIntervalSince(start))) s)")
                }
                print("\(work.build.count) tapes indexed, \(work.drop.count) dropped: \(t(index.url.path))")
            case "list":
                let tapes = try cat.tapes()
                if a.flags.contains("--json") {
                    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
                    print(String(decoding: try e.encode(tapes), as: UTF8.self))
                } else { for tp in tapes { print("\(t(tp.name))\t\(t(tp.origin))\t\(tp.fileCount) files\t\(ByteCount.format(tp.used))") } }
            case "export":
                guard a.positional.count >= 2 else { throw UsageError("export needs a folder") }
                let n = try CatalogExport.exportAll(catalog: cat, to: URL(fileURLWithPath: (a.positional[1] as NSString).expandingTildeInPath))
                print("\(n) tapes exported")
            default: throw UsageError("catalog: import-canister, import-cockpit, search, index, list or export")
            }
            return 0

        case "-h", "--help", "help":
            print(usage); return 0
        default:
            throw UsageError("unknown command \(argv[1])")
        }
    } catch let e as UsageError {
        stderr("replica: \(e.description)\n\nrun `replica help` for usage"); return 2
    } catch {
        stderr("replica: \(t("\(error)"))"); return 1
    }
}

/// SIGINT, SIGTERM and SIGHUP (the SSH session or terminal that started it went away), caught while
/// a tape session runs: the first calls `stop` (on a background queue), the next quits at once
/// (status 130, or 143 for a TERM). A HUP never quits at once: a dropped session often sends two
/// (the terminal's, then the shell's to its jobs), and a later one is ignored. SIGPIPE is ignored
/// meanwhile: a line printed to a terminal or pipe that is gone fails instead of killing the session
/// in the middle of a write.
final class SignalStops {
    private let sources: [DispatchSourceSignal]
    private let lock = NSLock()
    private var count = 0
    private let pipe: sig_t?
    private let quitting: String
    init(quitting: String = "Quitting now; the tape stays mounted.", stop: @escaping (String) -> Void) {
        self.quitting = quitting
        var list: [DispatchSourceSignal] = []
        let box = Box()
        pipe = signal(SIGPIPE, SIG_IGN)
        for (sig, name) in [(SIGINT, "Interrupted"), (SIGTERM, "Terminated"), (SIGHUP, "Hung up")] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { box.owner?.received(sig, name, stop) }
            src.resume()
            list.append(src)
        }
        sources = list
        box.owner = self
    }
    private final class Box { weak var owner: SignalStops? }
    private func received(_ sig: Int32, _ name: String, _ stop: (String) -> Void) {
        lock.lock()
        if sig == SIGHUP && count > 0 { lock.unlock(); return }
        count += 1; let n = count; lock.unlock()
        if n == 1 { stop(name); return }
        stderr("\n" + quitting)
        exit(128 + sig)
    }
    func cancel() {
        for s in sources { s.cancel() }
        signal(SIGINT, SIG_DFL); signal(SIGTERM, SIG_DFL); signal(SIGHUP, SIG_DFL); signal(SIGPIPE, pipe)
    }
}

/// The catalogue. Paths an earlier version stored decomposed (a catalogue of 0.2, or rows 0.2.8
/// added since) are merged into NFC first, after a verified copy of the file; a merge that cannot
/// run is said, and the catalogue is used as it is.
func openCatalog(_ a: Args) throws -> TapeCatalog {
    let c = try TapeCatalog(url: catalogURL(a))
    if (try? c.hasPathsToMerge()) == true {
        do {
            let m = try c.mergeDecomposedPaths { n in
                // A large old catalogue takes a while, and an older AlphaReplica writing meanwhile may be refused.
                if n >= 10_000 { stderr("replica: merging \(n) catalogue paths an earlier version stored decomposed into Unicode NFC, after a copy of the file; this takes a while (a minute or more for a million rows), and AlphaReplica 0.2.8 writing to the catalogue meanwhile may be refused.") }
            }
            if m.rows > 0 {
                stderr("replica: \(m.rows) catalogue paths were stored decomposed and are now in Unicode NFC (one row per file); the file as it was is kept at \(t(m.copy?.path ?? "")). Write the export again (replica catalog export) so readers see the same paths.")
            }
        } catch {
            stderr("replica: the catalogue's decomposed paths could not be merged now (\(t("\(error)"))); it is used as it is, and they are merged at a later opening.")
        }
    }
    return c
}

/// `--catalog FILE`; else, with `--simulated LIBRARY`, the library's own catalogue
/// (`LIBRARY/.catalogue/tapes.sqlite`: a simulated tape never enters the real one); else the real one.
func catalogURL(_ a: Args) -> URL {
    if let c = a.value("--catalog") { return URL(fileURLWithPath: (c as NSString).expandingTildeInPath) }
    if let lib = a.value("--simulated") {
        return FolderTapeDriver.catalogueURL(library: URL(fileURLWithPath: (lib as NSString).expandingTildeInPath, isDirectory: true))
    }
    return TapeCatalog.defaultURL
}

/// LTFS, or with `--simulated LIBRARY` a simulated library (`--drives N`, default 2) shared with
/// the app's simulated mode: to try the tape commands without a drive.
func tapeDriver(_ a: Args) throws -> TapeDriver {
    guard let lib = a.value("--simulated") else { return LTFSDriver() }
    let n = a.value("--drives").map { Int($0) } ?? 2
    guard let n, (1...8).contains(n) else { throw UsageError("--drives takes 1 to 8") }
    return FolderTapeDriver(library: URL(fileURLWithPath: (lib as NSString).expandingTildeInPath, isDirectory: true), driveCount: n)
}

exit(main())
