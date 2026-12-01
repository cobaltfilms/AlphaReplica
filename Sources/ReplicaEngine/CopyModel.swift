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
    public var bufferSize = 16 << 20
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
        bufferSize = try c.decodeIfPresent(Int.self, forKey: .bufferSize) ?? b.bufferSize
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

    public init(id: UUID = UUID(), source: URL, destinations: [URL], options: CopyOptions = CopyOptions(), include: [String]? = nil) {
        self.id = id; self.source = source; self.destinations = destinations; self.options = options; self.include = include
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

    public var isSealed: Bool { !destinations.isEmpty && destinations.allSatisfy { $0.state == .sealed } }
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

/// Hooks for tests: simulate a cable pull or a corrupted write. Never set in the app.
public struct CopyTestHooks {
    /// Called before each chunk is written; throwing simulates the source failing at `offset`.
    public var beforeChunk: ((_ path: String, _ offset: UInt64) throws -> Void)?
    /// Called after a destination file is finalised (copy and heal), e.g. to corrupt it.
    public var afterFileWritten: ((_ path: String, _ destination: Int, _ url: URL) -> Void)?
    /// Called once the source is scanned, e.g. to add names this test volume cannot hold (A.MOV beside a.mov).
    var afterScan: ((inout CopyEngine.Scan) -> Void)?
    public init() {}
}
