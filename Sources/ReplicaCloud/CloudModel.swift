import Foundation
import ReplicaHash
import ReplicaEngine

/// Where a cloud copy goes: a remote of AlphaReplica's rclone config and a folder on it.
public struct CloudTarget: Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
    /// The remote's name in the rclone config ("wasabi", "drive-prod"). Empty: `path` is a folder on
    /// this Mac (tests, or a volume rclone should treat as a plain folder).
    public var remote: String
    /// The folder on the remote: "bucket/PROJECT" on S3, "Rushes/PROJECT" on Drive, "/srv/rushes" over SFTP.
    public var path: String

    public init(remote: String, path: String) {
        self.remote = remote
        self.path = path
    }

    /// What rclone is given: "wasabi:bucket/PROJECT", or "/abs/path" for a local folder.
    public var rcloneSpec: String { remote.isEmpty ? path : "\(remote):\(path)" }
    public var description: String { rcloneSpec }

    /// The folder `relative` below this one (a template result such as "PEX/DAY04/A012").
    public func appending(_ relative: String) -> CloudTarget {
        let r = relative.split(separator: "/").filter { !$0.isEmpty }.joined(separator: "/")
        guard !r.isEmpty else { return self }
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return CloudTarget(remote: remote, path: p.isEmpty ? r : (p == "/" ? "/" + r : p + "/" + r))
    }

    /// The last folder name ("A012"), which names the MHL generations written there.
    public var folderName: String {
        let parts = path.split(separator: "/")
        return parts.last.map(String.init) ?? (remote.isEmpty ? "root" : remote)
    }

    /// Why this target cannot be used, or nil. The remote name must be one rclone accepts and cannot
    /// be read as an option or an inline backend (":sftp,host=…:"); a local folder must be absolute;
    /// no part of the path may be "..", and no control character anywhere.
    public var problem: String? {
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return "the folder contains a control character" }
        if path.split(separator: "/").contains("..") { return "“..” is not allowed in the folder" }
        if remote.isEmpty {
            return path.hasPrefix("/") ? nil : "a local folder must be an absolute path"
        }
        return Self.isValidRemoteName(remote) ? nil : "“\(remote)” is not a valid remote name (\(Self.remoteNameRule))"
    }

    /// What a remote name may hold, for messages.
    public static let remoteNameRule = "letters, digits and _ . - + @, starting with a letter, a digit or _"

    /// A name rclone accepts that cannot be read as an option ("-x") or an inline backend (":sftp,…",
    /// "name,opt=…"): ASCII letters, digits and _ . - + @ (so an e-mail address works), first a letter,
    /// a digit or _. rclone also allows spaces and other letters; they are left out on purpose.
    public static func isValidRemoteName(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, s.count <= 64 else { return false }
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-+@")
        return CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).contains(first) && first.isASCII
            && s.unicodeScalars.allSatisfy { ok.contains($0) }
    }
}

public enum CloudVerification: String, Codable, Sendable, CaseIterable {
    /// Every file is downloaded again and hashed; only then is the cloud folder sealed with an MHL
    /// generation. The same meaning as a read-back on a drive.
    case readBack = "readback"
    /// The checksum the service keeps for each file (MD5 on Drive and S3, QuickXorHash on OneDrive,
    /// SHA-1 or MD5 computed by the server over SFTP…) is compared with the local copy. No download;
    /// the verdict is "verified by the provider", never "sealed". Files the provider has no checksum
    /// for are read back.
    case provider = "provider"
}

public struct CloudOptions: Codable, Sendable, Equatable {
    public var verification: CloudVerification = .readBack
    /// Files sent (and read back) at the same time.
    public var transfers = 4
    /// rclone's `--bwlimit`: "20M" (bytes per second), "08:00,5M 19:00,off"… Empty: no limit.
    public var bandwidthLimit = ""
    /// The job's checksums. All are recorded in the MHL; the read-back uses the first one rclone can
    /// compute (xxh128, xxh3, MD5, SHA-1), or AlphaReplica's own hasher on the downloaded bytes.
    public var algorithms: [HashAlgorithm] = [.xxh128]
    /// Files the cloud folder's MHL already sealed (same size and date) are neither sent nor read again.
    public var incremental = false
    /// How many times a file that fails read-back is sent again.
    public var healAttempts = 1
    public var mhlAuthors: [String] = []
    public var mhlLocation: String?
    public var mhlComment: String?
    public var extraIgnorePatterns: [String] = []

    public init() {}

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let b = CloudOptions()
        verification = (try? c.decodeIfPresent(CloudVerification.self, forKey: .verification)) ?? b.verification
        transfers = try c.decodeIfPresent(Int.self, forKey: .transfers) ?? b.transfers
        bandwidthLimit = try c.decodeIfPresent(String.self, forKey: .bandwidthLimit) ?? b.bandwidthLimit
        algorithms = try c.decodeIfPresent([HashAlgorithm].self, forKey: .algorithms) ?? b.algorithms
        incremental = try c.decodeIfPresent(Bool.self, forKey: .incremental) ?? b.incremental
        healAttempts = try c.decodeIfPresent(Int.self, forKey: .healAttempts) ?? b.healAttempts
        mhlAuthors = try c.decodeIfPresent([String].self, forKey: .mhlAuthors) ?? b.mhlAuthors
        mhlLocation = try c.decodeIfPresent(String.self, forKey: .mhlLocation)
        mhlComment = try c.decodeIfPresent(String.self, forKey: .mhlComment)
        extraIgnorePatterns = try c.decodeIfPresent([String].self, forKey: .extraIgnorePatterns) ?? b.extraIgnorePatterns
    }

    /// The same job's options for the copy engine (and its MHL seal).
    public init(copy o: CopyOptions) {
        self.init()
        algorithms = o.algorithms
        incremental = o.incremental
        healAttempts = o.healAttempts
        mhlAuthors = o.mhlAuthors
        mhlLocation = o.mhlLocation
        mhlComment = o.mhlComment
        extraIgnorePatterns = o.extraIgnorePatterns
    }

    var copyOptions: CopyOptions {
        var o = CopyOptions()
        o.algorithms = algorithms.isEmpty ? [.xxh128] : algorithms
        o.incremental = incremental
        o.healAttempts = healAttempts
        o.mhlAuthors = mhlAuthors
        o.mhlLocation = mhlLocation
        o.mhlComment = mhlComment
        o.extraIgnorePatterns = extraIgnorePatterns
        return o
    }

    var safeTransfers: Int { min(max(transfers, 1), 64) }
}

/// One upload: a local folder (the sealed copy on a RAID, or the source itself) to one cloud folder.
public struct CloudStageSpec: Codable, Sendable, Equatable {
    public var id: UUID
    public var source: URL
    public var target: CloudTarget
    public var options: CloudOptions

    public init(id: UUID = UUID(), source: URL, target: CloudTarget, options: CloudOptions = CloudOptions()) {
        self.id = id; self.source = source; self.target = target; self.options = options
    }

    static let journalKind = "cloud"
}

public enum CloudPhase: String, Sendable {
    case scanning, hashing, listing, uploading, verifying, healing, sealing, done
}

public struct CloudProgress: Sendable {
    public var phase: CloudPhase
    /// Bytes this phase handles (hashed, sent or read back) and how far it is.
    public var totalBytes: UInt64
    public var bytes: UInt64
    public var totalFiles: Int
    public var filesDone: Int
    /// rclone's average, bytes per second (0 when it has none yet).
    public var speed: Double
    /// Files in flight right now.
    public var current: [String]

    public init(phase: CloudPhase, totalBytes: UInt64 = 0, bytes: UInt64 = 0, totalFiles: Int = 0, filesDone: Int = 0,
                speed: Double = 0, current: [String] = []) {
        self.phase = phase; self.totalBytes = totalBytes; self.bytes = bytes; self.totalFiles = totalFiles
        self.filesDone = filesDone; self.speed = speed; self.current = current
    }
}

public enum CloudEvent: Sendable {
    case phase(CloudPhase)
    case progress(CloudProgress)
    case info(String)
    case warning(String)
    case fileFailed(FileFailure)
}

public struct CloudResult: Sendable {
    public enum State: String, Sendable, Codable {
        /// Every file read back from the cloud and matched; MHL generation written there.
        case sealed
        /// Every file matched the provider's own checksum (no download, no new MHL generation).
        case verified
        case failed
    }
    public var jobID: UUID
    public var source: URL
    public var target: CloudTarget
    public var state: State
    public var fileCount: Int
    public var byteCount: UInt64
    public var uploadedFiles: Int
    public var uploadedBytes: UInt64
    public var filesVerified: Int
    /// Incremental: already sealed in the cloud, not touched.
    public var unchanged: Int
    public var healed: [String]
    public var failures: [FileFailure]
    /// How the files were checked, in words for the log and the certificate.
    public var verification: String
    /// The checksum compared: "xxh128" for a read-back, the provider's ("md5", "quickxor") otherwise.
    public var verificationHash: String
    /// The MHL generation written in the cloud folder (sealed), and the SHA-256 of its bytes.
    public var mhlGeneration: String?
    public var mhlSHA256: String?
    /// path → algorithm → digest: what each file was checked against.
    public var hashes: [String: [HashAlgorithm: String]]
    public var sizes: [String: UInt64]
    public var warnings: [String]
    public var started: Date
    public var finished: Date
}

public enum CloudError: Error, CustomStringConvertible {
    case rcloneMissing
    case sourceMissing(URL)
    case invalidTarget(String)
    case remote(String)
    case config(String)
    /// An account or folder that could not be reached or listed, in plain words (RcloneErrorText).
    case unreachable(String)
    case cancelled

    public var description: String {
        switch self {
        case .rcloneMissing: return "rclone was not found. It ships inside AlphaReplica.app; for a build from source run scripts/fetch-rclone.sh (or brew install rclone)."
        case .sourceMissing(let u): return "The folder to upload, \(u.path), is not there (drive unplugged?). The upload is kept; resume it once it is back."
        case .invalidTarget(let s): return "The cloud destination cannot be used: \(s)."
        case .remote(let s): return "The cloud could not be reached or refused the request: \(s)"
        case .config(let s): return "Cloud accounts: \(s)"
        case .unreachable(let s): return s
        case .cancelled: return "Stopped. The upload is kept; resume it to continue where it left off."
        }
    }
}

/// Hooks for tests: simulate a file damaged in the cloud. Never set in the app.
public struct CloudTestHooks {
    /// Called after the upload, before the read-back.
    public var afterUpload: ((CloudTarget) -> Void)?
    public init() {}
}
