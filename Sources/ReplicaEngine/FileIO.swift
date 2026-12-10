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
        guard fd >= 0 else { let e = errno; throw IOError(errnoString(e), code: e) }
        _ = fcntl(fd, F_NOCACHE, 1)
        if ftruncate(fd, off_t(offset)) != 0 { let e = errno; close(fd); throw IOError(errnoString(e), code: e) }
        return fd
    }

    /// Opens a file that is there for writing, uncached, as long as it is: a write tried again after
    /// its handle failed (`DestinationRetry`). Never creates it: a partial that vanished is a failure.
    static func reopenWrite(_ path: String) throws -> Int32 {
        let fd = open(path, O_WRONLY)
        guard fd >= 0 else { let e = errno; throw IOError(errnoString(e), code: e) }
        _ = fcntl(fd, F_NOCACHE, 1)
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
            if n < 0 { let e = errno; if e == EINTR { continue }; throw IOError(errnoString(e), code: e) }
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
            if ![ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL, ENOSYS].contains(e) { throw IOError(errnoString(e), code: e) }
            if fsync(fd) != 0 { let e = errno; throw IOError(errnoString(e), code: e) }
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

    static func setTimes(_ url: URL, modified: Date?, created: Date?) { _ = setTimesFailure(url, modified: modified, created: created) }

    /// Sets the dates; nil when it worked, else the system's error number (0 when it gave none).
    static func setTimesFailure(_ url: URL, modified: Date?, created: Date?) -> Int32? {
        var attrs: [FileAttributeKey: Any] = [:]
        if let m = modified { attrs[.modificationDate] = m }
        if let c = created { attrs[.creationDate] = c }
        if attrs.isEmpty { return nil }
        do { try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path); return nil }
        catch {
            let e = error as NSError
            if e.domain == NSPOSIXErrorDomain { return Int32(e.code) }
            if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain { return Int32(u.code) }
            return 0
        }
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

/// What a destination step (create, write, flush, rename, read-back) does when it fails.
///
/// A share's server can drop the session in the middle of a copy and take it up again a second later
/// (met 2026-12-09: a Mac's SMB server closed the session 56 times in 26 hours of copies, and macOS
/// failed the write in flight each time with EAGAIN or EIO; seven files failed that way, and three
/// whole drives ended not sealed for them). Such an error says nothing about the file: the same
/// bytes written again at the same place go through. So a failed step is tried again after a pause
/// that grows, the file opened afresh by its name (the handle a reconnection left behind may be dead).
///
/// What waiting cannot mend fails at once: no space, no permission, a read-only volume, a folder that
/// is no longer there (a drive unplugged). And a destination that failed every attempt of one step is
/// tried only once per step from then on, until a step works there again: a server gone for good costs
/// one round of waiting, not one per file. Read-back still judges every byte that was written.
final class DestinationRetry: @unchecked Sendable {
    struct Note { let destination: Int; let text: String }

    private let attempts: Int
    private let pause: Double
    private let cancelled: () -> Bool
    private let down = Locked(Set<Int>())
    private let notes = Locked([Note]())
    /// At most this many notes are kept between two `takeNotes` (a share that drops every minute).
    private static let keep = 50

    /// `pause`: seconds before the second attempt; before attempt n+1 it is n times that.
    init(attempts: Int, pause: Double, cancelled: @escaping () -> Bool = { false }) {
        self.attempts = max(1, attempts); self.pause = pause; self.cancelled = cancelled
    }

    /// Errors a share gives while its session is away. A step the copy can do without (a file's dates)
    /// fails on these alone: a volume that cannot keep dates answers something else, and is no failure.
    static let passing: Set<Int32> = [EAGAIN, EIO, ETIMEDOUT, ENOTCONN, ECONNRESET, ECONNABORTED, EPIPE, ENETDOWN,
                                      ENETUNREACH, ENETRESET, EHOSTDOWN, EHOSTUNREACH, ESTALE, EBUSY]

    /// Errors that waiting cannot mend.
    static let hopeless: Set<Int32> = [ENOSPC, EDQUOT, EROFS, EACCES, EPERM, EFBIG, ENAMETOOLONG, EINVAL, EISDIR, ENOTDIR,
                                       ELOOP, EEXIST, ENOENT, ENXIO, ENODEV]

    static func code(of error: Error) -> Int32? {
        if let c = (error as? IOError)?.code { return c }
        if let p = error as? POSIXError { return p.code.rawValue }
        return nil
    }

    /// Only an error of the system is worth another attempt (never a refusal of the engine's own, such
    /// as a destination that was dropped), and not one of the `hopeless`.
    static func worthAnother(_ error: Error) -> Bool {
        guard let c = code(of: error) else { return false }
        return !hopeless.contains(c)
    }

    /// Runs `body` (given the attempt's number, from 1) until it works or the attempts are spent.
    /// `what` names the step for the note left when a later attempt worked ("writing A001.mov at byte 0").
    func run<T>(_ destination: Int, _ what: @autoclosure () -> String, _ body: (Int) throws -> T) throws -> T {
        let wasDown = down.get.contains(destination)
        let allowed = wasDown ? 1 : attempts
        var attempt = 1
        var first = ""
        while true {
            do {
                let v = try body(attempt)
                if wasDown || attempt > 1 { down.with { _ = $0.remove(destination) } }
                if attempt > 1 {
                    let text = "\(what()) worked at attempt \(attempt), after: \(first)"
                    notes.with { if $0.count < Self.keep { $0.append(Note(destination: destination, text: text)) } }
                }
                return v
            } catch {
                if attempt == 1 { first = "\(error)" }
                guard attempt < allowed, Self.worthAnother(error), !cancelled() else {
                    if attempt > 1 {
                        down.with { _ = $0.insert(destination) }
                        throw IOError("\(error) (\(attempt) attempts, the first: \(first))", code: Self.code(of: error))
                    }
                    throw error
                }
                // The pause ends as soon as the job is stopped.
                var left = pause * Double(attempt)
                while left > 0 && !cancelled() {
                    let slice = min(left, 0.2)
                    Thread.sleep(forTimeInterval: slice)
                    left -= slice
                }
                if cancelled() { throw error }
                attempt += 1
            }
        }
    }

    /// The steps that worked only when tried again, since the last call.
    func takeNotes() -> [Note] { notes.with { n in defer { n = [] }; return n } }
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
