import Foundation
import ReplicaHash
import ReplicaMHL

public enum VerificationMode: String, Codable, Sendable, CaseIterable {
    /// Destinations checked by size only. Fast; never sealed, no MHL.
    case sizeOnly = "size"
    /// Every destination file read back from the medium and hashed. Required for a seal.
    case readBack = "readback"
}

public struct CopyOptions: Codable, Sendable, Equatable {
    /// The first algorithm is the one used for read-back; all are recorded in the MHL.
    public var algorithms: [HashAlgorithm] = [.xxh128]
    public var verification: VerificationMode = .readBack
    /// Hash the source a second time after the copy (catches flaky card readers).
    public var rereadSource = false
    /// Read pieces of every file a second time after the copy and compare (see `SourceHealth`).
    /// A card that returns wrong data without an error is caught only this way: read-back checks
    /// the copies against what was read, not against what is on the card.
    public var spotCheckSource = true
    /// A source read that fails is tried this many times in all before the job stops.
    public var readAttempts = 5
    /// A destination step (create, write, flush, rename, read-back) that fails is tried this many times
    /// in all before the file fails there: a share whose server drops the session for a second
    /// (`DestinationRetry`). 1: never tried again.
    public var writeAttempts = 6
    /// A source read slower than this (seconds) counts against the card. nil: not judged
    /// (network shares and busy drives are slow for other reasons).
    public var slowReadSeconds: Double?
    public var bufferSize = 16 << 20
    /// How much of the source may be read ahead of the slowest destination (0: one chunk, double
    /// buffering). A tape drive stops and backs up whenever its feed pauses; a deep read-ahead
    /// keeps it streaming through a slow moment of the source.
    public var readAheadBytes = 0
    /// Flush each file to the medium as soon as it is written, before it takes its final name. The flush
    /// runs behind, on its own thread per destination, while the next file is written (`FileFinisher`).
    /// Off for tape: there a flush drains the drive while nothing is read, at every file; instead the
    /// files are flushed together once the copy is done, before read-back (so read-back reads the
    /// medium, not a cache).
    public var flushEachFile = true
    /// How many files are read at once ahead of the one being copied (0: none, one after the other).
    /// A network share answers each file after a round trip: a folder of mid-size files then comes
    /// far slower than the share can give (see `FilePrefetcher`). On for tape; for OFFLOAD and COPY,
    /// see `readAhead(from:)`.
    public var prefetchFiles = 0
    /// Memory for the files read ahead, and the largest file read that way (bigger ones stream).
    public var prefetchBytes = 1 << 30
    public var prefetchMaxFile = 256 << 20
    public var extraIgnorePatterns: [String] = []
    /// Watch-folder / shuttle mode: a file already sealed on a destination (same size and
    /// date in that destination's MHL) keeps its recorded hash; it is neither re-read nor
    /// re-verified, and the new MHL generation lists only what was hashed this time.
    public var incremental = false
    /// How many times a destination file that fails read-back is copied again.
    public var healAttempts = 1
    public var mhlAuthors: [String] = []
    public var mhlLocation: String?
    public var mhlComment: String?

    public init() {}

    /// A job saved in the journal by an earlier version lacks the fields added since (`incremental`…).
    /// Each one decodes with its default; with the synthesized decoder such a job could no longer be
    /// listed or resumed (`replica jobs`, `replica resume`).
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let b = CopyOptions()
        algorithms = try c.decodeIfPresent([HashAlgorithm].self, forKey: .algorithms) ?? b.algorithms
        verification = try c.decodeIfPresent(VerificationMode.self, forKey: .verification) ?? b.verification
        rereadSource = try c.decodeIfPresent(Bool.self, forKey: .rereadSource) ?? b.rereadSource
        spotCheckSource = try c.decodeIfPresent(Bool.self, forKey: .spotCheckSource) ?? b.spotCheckSource
        readAttempts = try c.decodeIfPresent(Int.self, forKey: .readAttempts) ?? b.readAttempts
        writeAttempts = try c.decodeIfPresent(Int.self, forKey: .writeAttempts) ?? b.writeAttempts
        slowReadSeconds = try c.decodeIfPresent(Double.self, forKey: .slowReadSeconds)
        bufferSize = try c.decodeIfPresent(Int.self, forKey: .bufferSize) ?? b.bufferSize
        readAheadBytes = try c.decodeIfPresent(Int.self, forKey: .readAheadBytes) ?? b.readAheadBytes
        flushEachFile = try c.decodeIfPresent(Bool.self, forKey: .flushEachFile) ?? b.flushEachFile
        prefetchFiles = try c.decodeIfPresent(Int.self, forKey: .prefetchFiles) ?? b.prefetchFiles
        prefetchBytes = try c.decodeIfPresent(Int.self, forKey: .prefetchBytes) ?? b.prefetchBytes
        prefetchMaxFile = try c.decodeIfPresent(Int.self, forKey: .prefetchMaxFile) ?? b.prefetchMaxFile
        extraIgnorePatterns = try c.decodeIfPresent([String].self, forKey: .extraIgnorePatterns) ?? b.extraIgnorePatterns
        incremental = try c.decodeIfPresent(Bool.self, forKey: .incremental) ?? b.incremental
        healAttempts = try c.decodeIfPresent(Int.self, forKey: .healAttempts) ?? b.healAttempts
        mhlAuthors = try c.decodeIfPresent([String].self, forKey: .mhlAuthors) ?? b.mhlAuthors
        mhlLocation = try c.decodeIfPresent(String.self, forKey: .mhlLocation)
        mhlComment = try c.decodeIfPresent(String.self, forKey: .mhlComment)
    }

    public var primaryAlgorithm: HashAlgorithm { algorithms.first ?? .xxh128 }
}

/// One copy: a source folder to one or more destination folders. Each
/// destination URL is the folder the source *becomes* (template already applied).
public struct CopyJobSpec: Codable, Sendable, Equatable {
    public var id: UUID
    public var source: URL
    public var destinations: [URL]
    public var options: CopyOptions
    /// Only these relative paths (files or folders) are copied — used to restore a
    /// selection from tape. Nil copies everything.
    public var include: [String]?
    /// More folders laid over `source` into one tree (a merged tape item): a file found under the
    /// same relative path in several is read from the first that has it. The caller has checked they
    /// hold the same file there (`TapeMerge`); the engine copies the first and hashes the same path in
    /// each other folder while it copies it: a copy that differs fails that file (not sealed). Each
    /// file is read and hashed from its own folder. Empty for every other job.
    public var mergedSources: [URL] = []

    /// Every folder read, `source` first.
    public var allSources: [URL] { [source] + mergedSources }

    public init(id: UUID = UUID(), source: URL, destinations: [URL], options: CopyOptions = CopyOptions(), include: [String]? = nil,
                mergedSources: [URL] = []) {
        self.id = id; self.source = source; self.destinations = destinations; self.options = options; self.include = include
        self.mergedSources = mergedSources
    }

    enum CodingKeys: String, CodingKey { case id, source, destinations, options, include, mergedSources }

    /// A job saved by an earlier version has no `mergedSources`: it decodes as none.
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        source = try c.decode(URL.self, forKey: .source)
        destinations = try c.decode([URL].self, forKey: .destinations)
        options = try c.decode(CopyOptions.self, forKey: .options)
        include = try c.decodeIfPresent([String].self, forKey: .include)
        mergedSources = try c.decodeIfPresent([URL].self, forKey: .mergedSources) ?? []
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(source, forKey: .source)
        try c.encode(destinations, forKey: .destinations)
        try c.encode(options, forKey: .options)
        try c.encodeIfPresent(include, forKey: .include)
        if !mergedSources.isEmpty { try c.encode(mergedSources, forKey: .mergedSources) }
    }
}

public enum CopyPhase: String, Sendable {
    case scanning, copying, verifying, rereadingSource, healing, sealing, done
}

public struct CopyProgress: Sendable {
    public var phase: CopyPhase
    public var currentFile: String?
    public var totalBytes: UInt64
    public var totalFiles: Int
    public var sourceBytesRead: UInt64
    /// Bytes written (copy phase) or read back (verify phase), per destination.
    public var destinationBytes: [UInt64]
    public var filesDone: Int

    public init(phase: CopyPhase, currentFile: String? = nil, totalBytes: UInt64, totalFiles: Int, sourceBytesRead: UInt64,
                destinationBytes: [UInt64], filesDone: Int) {
        self.phase = phase; self.currentFile = currentFile; self.totalBytes = totalBytes; self.totalFiles = totalFiles
        self.sourceBytesRead = sourceBytesRead; self.destinationBytes = destinationBytes; self.filesDone = filesDone
    }
}

public enum CopyEvent: Sendable {
    case phase(CopyPhase)
    case progress(CopyProgress)
    case warning(String)
    case fileFailed(destination: Int, FileFailure)
}

public struct FileFailure: Sendable, Equatable, CustomStringConvertible {
    public enum Kind: String, Sendable { case io, mismatch, conflict, missing, sourceChanged, noSpace }
    public var path: String
    public var kind: Kind
    public var detail: String
    public init(path: String, kind: Kind, detail: String) { self.path = path; self.kind = kind; self.detail = detail }
    public var description: String { "\(path): \(kind.rawValue) — \(detail)" }
}

public struct DestinationResult: Sendable {
    public enum State: String, Sendable {
        /// Every file read back and matched; MHL generation written.
        case sealed
        /// Copied and size-checked only (verification mode `size`).
        case copied
        case failed
    }
    public var url: URL
    public var state: State
    public var filesVerified: Int
    public var failures: [FileFailure]
    /// Files that failed read-back once and matched after being copied again.
    public var healed: [String]
    public var mhlURL: URL?
    /// Incremental mode: files already sealed earlier, not touched this time.
    public var unchanged: Int = 0
    /// Files an earlier run of this job read back and found right, untouched since: not read again
    /// this time (a job tried again after a failure, or resumed). Counted in `filesVerified`.
    public var verifiedEarlier: Int = 0
}

public struct CopyResult: Sendable {
    public var jobID: UUID
    public var source: URL
    public var fileCount: Int
    public var byteCount: UInt64
    public var destinations: [DestinationResult]
    /// path → algorithm → digest, as hashed from the source stream.
    public var sourceHashes: [String: [HashAlgorithm: String]]
    public var warnings: [String]
    public var started: Date
    public var finished: Date
    /// How the source behaved while it was read.
    public var sourceHealth = SourceHealth()
    /// Every folder read, `source` first: more than one for a merged tape item (`CopyJobSpec.mergedSources`).
    public var sources: [URL] = []
    /// HDE offload (`HDEOffloadEngine`): each HDE clip the destinations hold → the card's ARRIRAW clip
    /// it was encoded from. Empty for every other job.
    public var transcoded: [String: String] = [:]
    /// The transcoder and its version ("arrirawhde 1.6.4.47"), for an HDE offload.
    public var transcoder: String?
    /// What the card held, for an HDE offload (`byteCount` is what the destinations hold).
    public var sourceByteCount: UInt64?
    /// HDE offload: each HDE clip → the size of the ARRIRAW clip it was encoded from (the size before
    /// compression, which the reports show).
    public var sourceSizes: [String: UInt64] = [:]
    /// The folders read, for a report: `source`'s path for every job but a merged one.
    public var sourceDescription: String { sources.count > 1 ? sources.map(\.path).joined(separator: " + ") : source.path }

    public var isSealed: Bool { !destinations.isEmpty && destinations.allSatisfy { $0.state == .sealed } }
}

/// How the source behaved while it was read: what tells a failing card from a good one.
///
/// A failing card does not always report errors. The SD card behind this (a sound recorder's
/// card, December 2026) returned different data for 28 % of its first 2 GB when read twice, almost
/// always quickly and without an error. Every copy then matches what was read and passes read-back.
/// Only reading the card again shows it: pieces of every file are read twice (spot check) and, at the
/// first doubt, every file is read again in full.
public struct SourceHealth: Codable, Sendable, Equatable {
    public struct Issue: Codable, Sendable, Equatable, CustomStringConvertible {
        public var path: String
        public var offset: UInt64
        public var detail: String
        public init(path: String, offset: UInt64, detail: String) { self.path = path; self.offset = offset; self.detail = detail }
        public var description: String { "\(path) at byte \(offset): \(detail)" }
    }
    public enum Verdict: String, Codable, Sendable {
        /// Nothing unusual.
        case good
        /// Reads needed retries or were very slow, but every file read the same twice.
        case suspect
        /// The card returned different data for the same bytes, or a read never worked.
        case unreliable
    }

    /// Reads that failed, then worked when tried again.
    public var retriedReads: [Issue] = []
    /// Reads that never worked.
    public var failedReads: [Issue] = []
    public var slowReads = 0
    public var slowestRead: Double = 0
    /// Pieces read twice and compared, and those that differed.
    public var spotChecks = 0
    public var spotMismatches: [Issue] = []
    /// Every file was read a second time in full.
    public var fullyReread = false
    /// Files whose second full read differed from the first.
    public var filesReadDifferently: [String] = []

    public init() {}

    public var verdict: Verdict {
        if !spotMismatches.isEmpty || !filesReadDifferently.isEmpty || !failedReads.isEmpty { return .unreliable }
        if !retriedReads.isEmpty || slowReads > 0 { return .suspect }
        return .good
    }

    /// One line per finding, for the job log and the certificate.
    public var findings: [String] {
        var out: [String] = []
        if !spotMismatches.isEmpty {
            out.append("The source returned different data when read again (\(spotMismatches.count) of \(spotChecks) pieces checked).")
        }
        if !filesReadDifferently.isEmpty {
            out.append("\(filesReadDifferently.count) file\(filesReadDifferently.count == 1 ? "" : "s") read differently the second time: \(filesReadDifferently.prefix(5).joined(separator: ", "))\(filesReadDifferently.count > 5 ? ", …" : "").")
        }
        if !failedReads.isEmpty { out.append("\(failedReads.count) read\(failedReads.count == 1 ? "" : "s") failed every attempt: \(failedReads[0]).") }
        if !retriedReads.isEmpty { out.append("\(retriedReads.count) read\(retriedReads.count == 1 ? "" : "s") worked only when tried again: \(retriedReads[0]).") }
        if slowReads > 0 { out.append("\(slowReads) very slow read\(slowReads == 1 ? "" : "s") (slowest \(String(format: "%.1f", slowestRead)) s).") }
        return out
    }
}

public enum CopyError: Error, CustomStringConvertible {
    case sourceMissing(URL)
    case sourceRead(path: String, detail: String)
    case noDestinations
    case destinationInsideSource(URL)
    case cancelled
    case journal(String)

    public var description: String {
        switch self {
        case .sourceMissing(let u): return "The source \(u.path) is not mounted or does not exist."
        case .sourceRead(let p, let d): return "Reading \(p) from the source failed (\(d)). The job is kept; resume it once the card is back."
        case .noDestinations: return "Choose at least one destination."
        case .destinationInsideSource(let u): return "The destination \(u.path) is inside the source."
        case .cancelled: return "Stopped. The job is kept; resume it to continue where it left off."
        case .journal(let s): return "Job journal error: \(s)"
        }
    }
}

/// The steps a copy takes on a destination, for `CopyTestHooks.destinationAttempt`.
enum DestinationStep: String, Sendable { case create, write, flush, finish, readBack }

/// Hooks for tests: simulate a cable pull or a corrupted write. Never set in the app.
public struct CopyTestHooks {
    /// Called before each chunk is written; throwing simulates the source failing at `offset`.
    public var beforeChunk: ((_ path: String, _ offset: UInt64) throws -> Void)?
    /// Called after a destination file is finalised (copy and heal), e.g. to corrupt it.
    public var afterFileWritten: ((_ path: String, _ destination: Int, _ url: URL) -> Void)?
    /// Called once the source is scanned, e.g. to add names this test volume cannot hold (A.MOV beside a.mov).
    var afterScan: ((inout CopyEngine.Scan) -> Void)?
    /// Called for every attempt at a source read (copy, spot check, second read); throwing makes that
    /// attempt fail, so a test can play a failing card.
    public var sourceReadAttempt: ((_ path: String, _ offset: UInt64, _ attempt: Int) throws -> Void)?
    /// Called with the bytes of every source read, which it may change: a card returning wrong data.
    public var sourceReadData: ((_ path: String, _ offset: UInt64, _ bytes: UnsafeMutableRawBufferPointer) -> Void)?
    /// Pause between attempts at a failed source read, in seconds (0 in tests).
    public var retryPause: Double = 0.5
    /// Called for every attempt at a destination step; throwing makes that attempt fail, so a test can
    /// play a share whose server drops the session. `offset`: the byte a write starts at, else 0.
    var destinationAttempt: ((_ step: DestinationStep, _ path: String, _ destination: Int, _ offset: UInt64, _ attempt: Int) throws -> Void)?
    /// Pause before the second attempt at a failed destination step, in seconds; n times that before
    /// attempt n+1 (0 in tests). Six attempts: 2 + 4 + 6 + 8 + 10 = 30 s for a server to come back.
    public var destinationRetryPause: Double = 2
    /// A file that takes this long (seconds) to finish on a destination (flushed, renamed, dated), on
    /// average over `slowFinishFiles` files in a row, is reported once per destination.
    public var slowFinishSeconds: Double = 0.75
    public var slowFinishFiles = 12
    /// A destination that must not be touched any more (a tape that left its drive while another is
    /// written in step): the reason, else nil. Asked before each file is opened there, before each
    /// chunk is written there, before it is read back, healed or sealed. Once it answers a reason the
    /// destination is dropped for the rest of the job (failed with that reason) and the others go on.
    public var destinationGate: ((_ destination: Int) -> String?)?
    /// Asked once per destination right before its seal (the MHL) is written, after everything was
    /// read back: a reason fails that destination, which is then not sealed. The last check that the
    /// destination is still where it was written (a tape that left during the read-back's last second).
    public var beforeSeal: ((_ destination: Int) -> String?)?
    public init() {}
}

extension CopyOptions {
    /// Where a copy reads from, as far as reading ahead is concerned.
    public enum SourceKind: Equatable, Sendable {
        /// SMB, NFS, AFP, WebDAV: a round trip per file.
        case share
        /// A tape (LTFS through FUSE): one reader, in the order the tape holds the files.
        case tape
        /// A card or a drive.
        case local
    }

    /// The kind of volume `url` is on, by its file system's name (a FUSE volume such as a tape is not
    /// "local" for macOS either, so `volumeIsLocal` alone would take a tape for a share).
    public static func sourceKind(_ url: URL) -> SourceKind {
        var st = statfs()
        guard statfs(url.path, &st) == 0 else { return .local }
        let name = withUnsafeBytes(of: st.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.lowercased()
        if ["smbfs", "nfs", "afpfs", "webdav", "cifs"].contains(name) { return .share }
        if name.contains("fuse") || name.contains("ltfs") { return .tape }
        return .local
    }

    /// Reads the next files ahead while one is written, as suits where `source` is (Paul, 2026-12-08:
    /// image sequences). A frame smaller than a buffer is read whole before it is written: without
    /// this, the source waits while each frame is written, and the drives wait while the next is read.
    /// - a share: four files at once (a round trip per file; 277 MB/s one by one, 715 four at once);
    /// - a card or a drive: one file after the other, only ahead of the copy, and never while the copy
    ///   streams a bigger file itself; at most 256 MB of files up to 64 MB;
    /// - a tape: nothing ahead (its files are read in order by one reader, as before).
    public mutating func readAhead(from source: URL) {
        switch Self.sourceKind(source) {
        case .share:
            prefetchFiles = max(prefetchFiles, 4)
        case .local:
            prefetchFiles = max(prefetchFiles, 1)
            prefetchBytes = min(prefetchBytes, 256 << 20)
            prefetchMaxFile = min(prefetchMaxFile, 64 << 20)
        case .tape:
            break
        }
    }
}
