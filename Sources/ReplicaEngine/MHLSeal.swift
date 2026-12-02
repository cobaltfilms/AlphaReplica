import Foundation
import ReplicaHash
import ReplicaMHL

/// A file as a seal records it: its path in the copied folder, size and dates.
public struct SealFile: Sendable, Equatable {
    public let path: String
    public let size: UInt64
    public let modified: Date?
    public let created: Date?
    public init(path: String, size: UInt64, modified: Date?, created: Date?) {
        self.path = path; self.size = size; self.modified = modified; self.created = created
    }
}

/// Files whose hashes contradict the destination's MHL history: the destination is not sealed.
public struct MHLSealConflict: Error, Sendable { public var failures: [FileFailure] }

/// Appending an ASC MHL generation to a copy that was verified: shared by the copy engine (drives,
/// shares, tape) and the cloud stage, which seals a local stand-in of the cloud folder's `ascmhl/`.
public enum MHLSeal {
    /// The algorithm, recorded digest and new digest where `hashes` contradict the record of the same name.
    public static func contradiction(_ hashes: [HashAlgorithm: String], record: MHLFileEntry?) -> (HashAlgorithm, String, String)? {
        guard let rec = record else { return nil }
        for (a, v) in hashes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if let r = rec.hash(a), r.lowercased() != v.lowercased() { return (a, r, v) }
        }
        return nil
    }

    /// Append a generation for `files` to `destination/ascmhl/`, carrying `sourceHistory` over first
    /// (so the new generation continues the card's chain). Throws `MHLSealConflict` without writing
    /// anything when a file contradicts what the destination's own history recorded under its name.
    /// `skip`: files sealed earlier and not hashed this time (incremental); with any, the generation
    /// lists only the others and carries no directory hashes. Returns the generation written (or,
    /// when there is nothing new, the latest one).
    @discardableResult
    public static func seal(destination: URL, sourceHistory: MHLHistory?, files: [SealFile], directories: [String: Date?],
                            hashes: [String: [HashAlgorithm: String]], options opt: CopyOptions, skip: Set<String> = []) throws -> URL? {
        let fm = FileManager.default
        // A generation that contradicts the destination's own history ("failed") is never written:
        // checked before anything is added to its ascmhl/ folder.
        let ownHistory = try MHLHistory.load(root: destination)
        let own = ownHistory.latestEntries()
        var conflicts: [FileFailure] = []
        for f in files where !skip.contains(f.path) {
            guard let (a, then, now) = contradiction(hashes[f.path] ?? [:], record: own[f.path]) else { continue }
            let g = ownHistory.generations.last { $0.list.files.contains { $0.path == f.path } }
            let when = g.map { "generation \($0.sequence) (\($0.fileName))" } ?? "an earlier generation"
            conflicts.append(FileFailure(path: f.path, kind: .conflict, detail:
                "this file is not the one the destination's MHL recorded under the same name in \(when): \(a.name) \(then) then, \(now) now. "
                + "It was copied and verified, but the destination is not sealed: its history would have to say the file failed. "
                + "To keep both, copy to a new destination folder; to start a new history here, move its ascmhl folder aside, then press Start again."))
        }
        if !conflicts.isEmpty { throw MHLSealConflict(failures: conflicts) }
        // Carry the card's own history over first, so the new generation continues its chain.
        if let sh = sourceHistory, !sh.isEmpty {
            let destFolder = destination.appendingPathComponent(MHLHistory.folderName)
            try fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
            for g in sh.generations {
                let to = destFolder.appendingPathComponent(g.fileName)
                if !fm.fileExists(atPath: to.path) { try fm.copyItem(at: sh.folder.appendingPathComponent(g.fileName), to: to) }
            }
            let chainTo = destFolder.appendingPathComponent(MHLHistory.chainFileName)
            if !fm.fileExists(atPath: chainTo.path) {
                try fm.copyItem(at: sh.folder.appendingPathComponent(MHLHistory.chainFileName), to: chainTo)
            }
        }
        let history = try MHLHistory.load(root: destination)
        let prior = history.latestEntries()
        let now = Date()
        let order = opt.algorithms
        var entries: [MHLFileEntry] = []
        for f in files where !skip.contains(f.path) {
            let h = hashes[f.path] ?? [:]
            let list = order.compactMap { a -> MHLHash? in
                guard let v = h[a] else { return nil }
                var action = MHLAction.original
                if let p = prior[f.path]?.hash(a) { action = p.lowercased() == v.lowercased() ? .verified : .failed }
                return MHLHash(algorithm: a, value: v, action: action, hashDate: now)
            }
            entries.append(MHLFileEntry(path: f.path, size: f.size, creationDate: f.created, lastModificationDate: f.modified, hashes: list))
        }
        let contradicted = entries.filter { $0.hashes.contains { $0.action == .failed } }
        if !contradicted.isEmpty {
            throw MHLSealConflict(failures: contradicted.map { FileFailure(path: $0.path, kind: .conflict,
                                                                           detail: "differs from what this folder's MHL history records; not sealed") })
        }
        // Nothing new: the existing history already seals everything.
        if entries.isEmpty && !skip.isEmpty { return history.generations.last.map { history.folder.appendingPathComponent($0.fileName) } }
        // A partial generation cannot carry directory hashes: they would describe only part of a folder.
        let dirs = skip.isEmpty ? MHLDirectoryHasher.compute(files: entries, directories: directories, hashDate: now)
                                : (directories: [], rootContent: [], rootStructure: [])
        let creator = MHLCreatorInfo(creationDate: now, hostName: Host.name,
                                     authors: opt.mhlAuthors.map { MHLAuthor(name: $0) },
                                     location: opt.mhlLocation, comment: opt.mhlComment)
        let list = MHLHashList(creator: creator, process: .transfer, rootContent: dirs.rootContent, rootStructure: dirs.rootStructure,
                               ignorePatterns: MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + opt.extraIgnorePatterns,
                               files: entries, directories: dirs.directories)
        return try history.append(list)
    }
}
