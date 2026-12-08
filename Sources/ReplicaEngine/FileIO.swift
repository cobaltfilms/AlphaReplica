import Foundation

/// Thin POSIX helpers. Everything is uncached (`F_NOCACHE`): a copy tool that
/// reads back from the page cache verifies RAM, not the drive.
enum FileIO {
    static func errnoString(_ e: Int32 = errno) -> String { String(cString: strerror(e)) + " (errno \(e))" }

    static func openRead(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw IOError(errnoString()) }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)
        return fd
    }

    static func openWrite(_ path: String, truncateTo offset: UInt64) throws -> Int32 {
        let fd = open(path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else { throw IOError(errnoString()) }
        _ = fcntl(fd, F_NOCACHE, 1)
        if ftruncate(fd, off_t(offset)) != 0 { let e = errnoString(); close(fd); throw IOError(e) }
        return fd
    }

    /// Read up to `count` bytes at `offset`, looping over short reads. Returns bytes read (0 at EOF).
    static func readFully(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws -> Int {
        var done = 0
        while done < count {
            let n = pread(fd, buf + done, count - done, off_t(offset) + off_t(done))
            if n < 0 { let e = errno; if e == EINTR { continue }; throw IOError(errnoString(e), code: e) }
            if n == 0 { break }
            done += n
        }
        return done
    }

    static func writeFully(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int, _ offset: UInt64) throws {
        var done = 0
        while done < count {
            let n = pwrite(fd, buf + done, count - done, off_t(offset) + off_t(done))
            if n < 0 { if errno == EINTR { continue }; throw IOError(errnoString()) }
            done += n
        }
    }

    /// Flush to the medium, not just to the drive's cache.
    static func fullSync(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) != 0 {
            // Some filesystems (SMB, exFAT on some drivers) refuse F_FULLFSYNC; fall back. Any other error
            // (EIO: the drive failed) is the answer: an fsync after it may find nothing left to write and
            // succeed, which would call files on the medium that are not.
            let e = errno
            if ![ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL, ENOSYS].contains(e) { throw IOError(errnoString(e)) }
            if fsync(fd) != 0 { throw IOError(errnoString()) }
        }
    }

    /// Lets the process hold as many open files as the system allows, up to 4096 (macOS starts a
    /// process at 256; files being finished hold their descriptors, `FileFinisher`).
    static func raiseOpenFileLimit() {
        var r = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &r) == 0 else { return }
        let want = min(r.rlim_max, rlim_t(4096))
        if r.rlim_cur < want { r.rlim_cur = want; _ = setrlimit(RLIMIT_NOFILE, &r) }
    }

    static func setTimes(_ url: URL, modified: Date?, created: Date?) {
        var attrs: [FileAttributeKey: Any] = [:]
        if let m = modified { attrs[.modificationDate] = m }
        if let c = created { attrs[.creationDate] = c }
        if !attrs.isEmpty { try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path) }
    }

    static func fileSize(_ url: URL) -> UInt64? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return UInt64(st.st_size)
    }

    static func availableBytes(at url: URL) -> UInt64? { VolumeSpace.query(url)?.free }
}

struct IOError: Error, CustomStringConvertible {
    let description: String
    /// errno, when the error came from a system call.
    var code: Int32?
    init(_ d: String, code: Int32? = nil) { description = d; self.code = code }
}

/// A tiny lock-protected box, for state written from concurrent blocks.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func with<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
    var get: T { with { $0 } }
}

/// The source went away while it was read: says nothing about its health.
struct SourceDisconnected: Error, CustomStringConvertible {
    let detail: String
    var description: String { "the source was disconnected (\(detail))" }
}

/// Every read of a source goes through here: timed, tried again when it fails (a failing card often
/// succeeds the next time), and recorded in the job's `SourceHealth`.
final class SourceReads: @unchecked Sendable {
    let options: CopyOptions
    let hooks: CopyTestHooks
    let health = Locked(SourceHealth())
    /// The lists in `SourceHealth` keep this many entries; the counts stay exact in the log.
    static let keep = 200

    /// True when the source is no longer there (card pulled out, drive unplugged): its read errors
    /// say nothing about the card's health.
    let sourceGone: () -> Bool

    init(options: CopyOptions, hooks: CopyTestHooks, sourceGone: @escaping () -> Bool = { false }) {
        self.options = options; self.hooks = hooks; self.sourceGone = sourceGone
    }

    /// The error a disconnected device gives, or the source's folder gone.
    func disconnected(_ error: Error) -> Bool {
        if error is SourceDisconnected { return true }
        if let c = (error as? IOError)?.code, [ENXIO, ENODEV].contains(c) { return true }
        return sourceGone()
    }

    func read(_ fd: Int32, path: String, _ buf: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws -> Int {
        let attempts = max(1, options.readAttempts)
        var lastError = ""
        for attempt in 1...attempts {
            let started = Date()
            do {
                try hooks.sourceReadAttempt?(path, offset, attempt)
                let n = try FileIO.readFully(fd, buf, count, offset)
                let seconds = Date().timeIntervalSince(started)
                if let limit = options.slowReadSeconds, seconds > limit {
                    health.with { $0.slowReads += 1; $0.slowestRead = max($0.slowestRead, seconds) }
                }
                hooks.sourceReadData?(path, offset, UnsafeMutableRawBufferPointer(start: buf, count: n))
                if attempt > 1 {
                    health.with { h in
                        if h.retriedReads.count < Self.keep {
                            h.retriedReads.append(.init(path: path, offset: offset, detail: "worked at attempt \(attempt) after: \(lastError)"))
                        }
                    }
                }
                return n
            } catch {
                if disconnected(error) { throw SourceDisconnected(detail: "\(error)") }
                lastError = "\(error)"
                if attempt < attempts && hooks.retryPause > 0 { Thread.sleep(forTimeInterval: hooks.retryPause * Double(attempt)) }
            }
        }
        health.with { h in
            if h.failedReads.count < Self.keep {
                h.failedReads.append(.init(path: path, offset: offset, detail: "\(attempts) attempts, last: \(lastError)"))
            }
        }
        throw IOError("\(lastError) (\(attempts) attempts)")
    }
}
