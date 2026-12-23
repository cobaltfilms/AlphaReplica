import Foundation
import ReplicaHash

/// One file copied to a place where nothing is, read back from the medium, and only then given its
/// name. For copies that are not a job with a seal (`ReplicaSync`): nothing is ever overwritten, and
/// a file there by its name is whole and verified.
public enum VerifiedFileCopy {
    /// - Parameters:
    ///   - size, modified: what the scan saw; a source that changed since is refused.
    ///   - ready: asked before anything is written, at every attempt; throws when the destination must
    ///     not be touched (its volume is gone).
    /// - Returns: the file's xxh128.
    @discardableResult
    public static func copy(from source: URL, to final: URL, size: UInt64, modified: Date?,
                            attempts: Int = 6, pause: Double = 2, bufferSize: Int = 8 << 20,
                            ready: () throws -> Void = {}, progress: @escaping (Int) -> Void = { _ in },
                            cancelled: @escaping () -> Bool = { false }) throws -> String {
        let retry = DestinationRetry(attempts: attempts, pause: pause, cancelled: cancelled)
        return try retry.run(0, "copying \(final.lastPathComponent)") { _ in
            var counted = 0
            do {
                return try once(from: source, to: final, size: size, modified: modified, bufferSize: bufferSize, ready: ready,
                                progress: { counted += $0; progress($0) }, cancelled: cancelled)
            } catch { progress(-counted); throw error }
        }
    }

    private static func unchanged(_ source: URL, _ size: UInt64, _ modified: Date?) -> Bool {
        guard FileIO.fileSize(source) == size else { return false }
        guard let modified else { return true }
        let now = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date
        return now.map { abs($0.timeIntervalSince(modified)) < 0.01 } ?? false
    }

    private static func once(from source: URL, to final: URL, size: UInt64, modified: Date?, bufferSize: Int,
                             ready: () throws -> Void, progress: (Int) -> Void, cancelled: @escaping () -> Bool) throws -> String {
        try ready()
        guard !exists(final) else { throw IOError("something is already there by that name", code: EEXIST) }
        guard unchanged(source, size, modified) else { throw IOError("the file changed since the comparison") }
        let folder = final.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A short name of its own (a long name plus a suffix may not fit), the same at the next run,
        // which starts it again; every scan ignores `*.replica-partial`.
        let id = HashAlgorithm.xxh64.digest(of: Data(final.path.precomposedStringWithCanonicalMapping.utf8))
        let partial = folder.appendingPathComponent(".sync-\(id).replica-partial")
        let input = try FileIO.openRead(source.path)
        defer { close(input) }
        let output = try FileIO.openWrite(partial.path, truncateTo: 0)
        var open = true
        var finished = false
        defer {
            if open { close(output) }
            if !finished { unlink(partial.path) }
        }
        let hasher = MultiHasher([.xxh128])
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16384)
        defer { buffer.deallocate() }
        var offset: UInt64 = 0
        while true {
            if cancelled() { throw CopyError.cancelled }
            let n = try FileIO.readFully(input, buffer, bufferSize, offset)
            if n == 0 { break }
            hasher.update(UnsafeRawBufferPointer(start: buffer, count: n))
            try FileIO.writeFully(output, buffer, n, offset)
            offset += UInt64(n)
            progress(n)
        }
        try FileIO.fullSync(output)
        close(output); open = false
        guard offset == size, unchanged(source, size, modified) else { throw IOError("the file changed while it was copied") }
        let hash = hasher.finalize()[.xxh128]!
        let back = try FileHasher.hash(url: partial, algorithms: [.xxh128], bufferSize: bufferSize, shouldContinue: { !cancelled() })[.xxh128]
        guard back == hash else { throw IOError("the copy read back differently from what was written", code: EIO) }
        let created = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.creationDate] as? Date
        FileIO.setTimes(partial, modified: modified, created: created)
        try renameExclusive(partial, final)
        finished = true
        return hash
    }

    static func exists(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 }

    /// Renames without ever replacing what is at `to`.
    public static func renameExclusive(_ from: URL, _ to: URL) throws {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        let e = errno
        // Some shares do not know the exclusive rename: look first, then rename.
        guard [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS].contains(e) else { throw IOError(FileIO.errnoString(e), code: e) }
        guard !exists(to) else { throw IOError("something is already there by that name", code: EEXIST) }
        if rename(from.path, to.path) != 0 { let e = errno; throw IOError(FileIO.errnoString(e), code: e) }
    }
}
