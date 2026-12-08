import Foundation
import ReplicaHash

/// ASC MHL v2 in memory — the subset AlphaReplica writes and everything it
/// needs to read back. Element and attribute names follow the ASC's reference
/// implementation (ascmhl 1.2), against which `Tests/ReplicaMHLTests` checks.

public enum MHLAction: String, Codable, Sendable {
    /// First time this file is hashed in this history.
    case original
    /// Hashed again and matched an earlier generation.
    case verified
    /// Hashed again and did not match.
    case failed
}

public struct MHLHash: Equatable, Sendable {
    public var algorithm: HashAlgorithm
    public var value: String
    public var action: MHLAction?
    public var hashDate: Date

    public init(algorithm: HashAlgorithm, value: String, action: MHLAction? = nil, hashDate: Date) {
        self.algorithm = algorithm; self.value = value; self.action = action; self.hashDate = hashDate
    }
}

public struct MHLFileEntry: Equatable, Sendable {
    /// Relative to the history root, "/"-separated.
    public var path: String
    public var size: UInt64
    public var creationDate: Date?
    public var lastModificationDate: Date?
    public var hashes: [MHLHash]

    public init(path: String, size: UInt64, creationDate: Date? = nil, lastModificationDate: Date?, hashes: [MHLHash]) {
        self.path = path; self.size = size; self.creationDate = creationDate
        self.lastModificationDate = lastModificationDate; self.hashes = hashes
    }

    public func hash(_ a: HashAlgorithm) -> String? { hashes.first { $0.algorithm == a }?.value }
}

public struct MHLDirectoryEntry: Equatable, Sendable {
    public var path: String
    public var lastModificationDate: Date?
    public var content: [MHLHash]
    public var structure: [MHLHash]

    public init(path: String, lastModificationDate: Date?, content: [MHLHash], structure: [MHLHash]) {
        self.path = path; self.lastModificationDate = lastModificationDate
        self.content = content; self.structure = structure
    }
}

public struct MHLAuthor: Equatable, Sendable {
    public var name: String
    public var email: String?
    public var phone: String?
    public var role: String?
    public init(name: String, email: String? = nil, phone: String? = nil, role: String? = nil) {
        self.name = name; self.email = email; self.phone = phone; self.role = role
    }
}

public struct MHLCreatorInfo: Equatable, Sendable {
    public var creationDate: Date
    public var hostName: String
    public var toolName: String
    public var toolVersion: String
    public var authors: [MHLAuthor]
    public var location: String?
    public var comment: String?

    public init(creationDate: Date = Date(), hostName: String = ProcessInfo.processInfo.hostName,
                toolName: String = "AlphaReplica", toolVersion: String = ReplicaVersion.string,
                authors: [MHLAuthor] = [], location: String? = nil, comment: String? = nil) {
        self.creationDate = creationDate; self.hostName = hostName; self.toolName = toolName
        self.toolVersion = toolVersion; self.authors = authors; self.location = location; self.comment = comment
    }
}

public enum MHLProcess: String, Sendable {
    case inPlace = "in-place"
    case transfer
    case flatten
}

public struct MHLHashList: Equatable, Sendable {
    public var creator: MHLCreatorInfo
    public var process: MHLProcess
    public var rootContent: [MHLHash]
    public var rootStructure: [MHLHash]
    public var ignorePatterns: [String]
    public var files: [MHLFileEntry]
    public var directories: [MHLDirectoryEntry]

    public init(creator: MHLCreatorInfo, process: MHLProcess, rootContent: [MHLHash] = [], rootStructure: [MHLHash] = [],
                ignorePatterns: [String] = MHLIgnore.defaultPatterns, files: [MHLFileEntry] = [], directories: [MHLDirectoryEntry] = []) {
        self.creator = creator; self.process = process; self.rootContent = rootContent
        self.rootStructure = rootStructure; self.ignorePatterns = ignorePatterns
        self.files = files; self.directories = directories
    }
}

public enum ReplicaVersion {
    public static let string = "0.3.0b2"
}
