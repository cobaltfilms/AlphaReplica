import Foundation

/// rclone talks to every cloud and server AlphaReplica copies to: S3 and compatibles, Google Drive,
/// OneDrive, Dropbox, Box, Nextcloud/WebDAV, iCloud Drive, SFTP, FTP… It is MIT-licensed and runs as
/// a separate process (never linked), shipped inside AlphaReplica.app at a pinned version
/// (`scripts/fetch-rclone.sh` checks its SHA-256).
public struct Rclone: Sendable {
    /// The version `scripts/fetch-rclone.sh` ships and the tests run against.
    public static let pinnedVersion = "1.76.0"

    public let executable: URL
    public let config: RcloneConfig

    public init(executable: URL, config: RcloneConfig) {
        self.executable = executable; self.config = config
    }

    /// Where rclone is, in this order: `$ALPHAREPLICA_RCLONE`; next to the running executable (inside
    /// AlphaReplica.app, the copy that ships with the app); the repository's `build/rclone/` (fetched by
    /// `scripts/fetch-rclone.sh`, for `swift run`); Homebrew; `$PATH`.
    public static func locate(environment env: [String: String] = ProcessInfo.processInfo.environment,
                              executableURL: URL? = Bundle.main.executableURL) -> URL? {
        let fm = FileManager.default
        func ok(_ u: URL) -> Bool { fm.isExecutableFile(atPath: u.path) && !isDirectory(u) }
        if let p = env["ALPHAREPLICA_RCLONE"], !p.isEmpty {
            let u = URL(fileURLWithPath: p)
            return ok(u) ? u : nil                                    // asked for this one: never another
        }
        var candidates: [URL] = []
        if let exe = executableURL?.resolvingSymlinksInPath() {
            let dir = exe.deletingLastPathComponent()
            candidates.append(dir.appendingPathComponent("rclone"))
            // .build/<config>/AlphaReplica → <repo>/build/rclone/rclone
            var up = dir
            for _ in 0..<4 {
                up = up.deletingLastPathComponent()
                candidates.append(up.appendingPathComponent("build/rclone/rclone"))
            }
        }
        candidates += ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].map { URL(fileURLWithPath: $0) }
        for dir in (env["PATH"] ?? "").split(separator: ":") where !dir.isEmpty {
            candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("rclone"))
        }
        return candidates.first(where: ok)
    }

    private static func isDirectory(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }

    /// "1.76.0", or nil when the program does not answer like rclone.
    public func version() -> String? {
        guard let out = try? run(["version"], json: false, timeout: 20), out.exitCode == 0 else { return nil }
        let first = String(decoding: out.stdout, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
        guard first.hasPrefix("rclone v") else { return nil }
        return String(first.dropFirst("rclone v".count)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Running

    public struct Output: Sendable {
        public var exitCode: Int32
        public var stdout: Data
        /// Every log line rclone wrote (JSON-decoded when `json`), in order.
        public var log: [RcloneLogLine]
        /// Stopped because it ran past the `timeout` it was given (the time is kept for messages).
        public var timedOut = false
        public var timeout: TimeInterval?
        public var errors: [RcloneLogLine] { log.filter { $0.level == .error || $0.level == .critical } }
        /// The most useful thing to tell the operator when the command failed.
        public var failureSummary: String {
            let lines = errors.isEmpty ? log.filter { $0.level != .debug && $0.level != .info } : errors
            let text = lines.suffix(3).map(\.message).joined(separator: " · ")
            return text.isEmpty ? "rclone exited with status \(exitCode)" : text
        }
    }

    /// Run rclone with AlphaReplica's config. The config password (when the config is encrypted) goes
    /// through rclone's stdin to `--password-command /bin/cat`: never on the command line or in the
    /// environment, where other programs could read it. `onLog` sees each log line as it comes;
    /// `onStdoutLine` each line of output (hashsum, lsf); `onStdoutData` takes the raw output instead of
    /// keeping it (`rclone cat`). Cancelling interrupts rclone (SIGINT), then
    /// terminates it after a grace period.
    public func run(_ args: [String], json: Bool = true, cancel: CancelToken? = nil, timeout: TimeInterval? = nil,
                    onLog: ((RcloneLogLine) -> Void)? = nil, onStdoutLine: ((String) -> Void)? = nil,
                    onStdoutData: ((Data) -> Void)? = nil, environment extra: [String: String] = [:]) throws -> Output {
        let p = Process()
        p.executableURL = executable
        var full = config.arguments
        if json { full.append("--use-json-log") }
        p.arguments = full + args
        p.environment = Self.environment(extra: extra)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        Self.ignoreSIGPIPE
        // Launched first: if it cannot start, no reader is left waiting on a pipe.
        try p.run()
        let out = LockedBox(Data())
        let log = LockedBox([RcloneLogLine]())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = Data()
            while true {
                let chunk = outPipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                // Streamed (rclone cat): handed over as it comes, never kept whole in memory.
                if let stream = onStdoutData { stream(chunk); continue }
                out.with { $0.append(chunk) }
                if let cb = onStdoutLine {
                    pending.append(chunk)
                    while let nl = pending.firstIndex(of: 0x0A) {
                        cb(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                        pending.removeSubrange(pending.startIndex...nl)
                    }
                }
            }
            if let cb = onStdoutLine, !pending.isEmpty { cb(String(decoding: pending, as: UTF8.self)) }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = Data()
            func emit(_ d: Data) {
                let s = String(decoding: d, as: UTF8.self)
                if s.trimmingCharacters(in: .whitespaces).isEmpty { return }
                let line = RcloneLogLine.parse(s)
                log.with { $0.append(line) }
                onLog?(line)
            }
            while true {
                let chunk = errPipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    emit(pending[pending.startIndex..<nl])
                    pending.removeSubrange(pending.startIndex...nl)
                }
            }
            if !pending.isEmpty { emit(pending) }
            group.leave()
        }

        if let pw = config.password {
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(pw.utf8))
        }
        try? inPipe.fileHandleForWriting.close()

        let stop = { [weak p] in
            guard let p, p.isRunning else { return }
            p.interrupt()
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { if p.isRunning { p.terminate() } }
        }
        let token = cancel?.onCancel(stop)
        var timer: DispatchWorkItem?
        let expired = LockedBox(false)
        if let t = timeout {
            let w = DispatchWorkItem { expired.with { $0 = true }; stop() }
            DispatchQueue.global().asyncAfter(deadline: .now() + t, execute: w)
            timer = w
        }
        p.waitUntilExit()
        group.wait()
        timer?.cancel()
        if let token { cancel?.remove(token) }
        if cancel?.isCancelled == true { throw CancellationError() }
        return Output(exitCode: p.terminationStatus, stdout: out.get, log: log.get, timedOut: expired.get, timeout: timeout)
    }

    /// Run rclone on this terminal (`replica cloud config`: rclone's own questions). The terminal is
    /// rclone's stdin here, so the config password goes in its environment for the length of the
    /// session (readable by this user's other programs meanwhile; the file stays encrypted).
    public func runInteractive(_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = executable
        var a: [String] = []
        if let u = config.url { a += ["--config", u.path] }
        p.arguments = a + args
        var extra: [String: String] = [:]
        if let pw = config.password { extra["RCLONE_CONFIG_PASS"] = pw }
        p.environment = Self.environment(extra: extra)
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// The environment rclone runs with: this process's, without any RCLONE_* setting (AlphaReplica
    /// passes everything it wants explicitly, so a variable in the operator's shell cannot change
    /// where a copy goes or which config is read).
    static func environment(extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RCLONE_") && $0.key != "ALPHAREPLICA_RCLONE" }
        for (k, v) in extra { env[k] = v }
        return env
    }

    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()
}

/// Which rclone config to use and how to open it.
public struct RcloneConfig: Sendable, Equatable {
    /// The config file; nil reads rclone's own default (`~/.config/rclone/rclone.conf`).
    public var url: URL?
    /// The password of an encrypted config; nil for a plain one.
    public var password: String?

    public init(url: URL?, password: String?) { self.url = url; self.password = password }

    /// AlphaReplica's own config: `~/Library/Application Support/AlphaReplica/rclone.conf`, encrypted with
    /// a password kept in the login keychain.
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/rclone.conf")
    }

    var arguments: [String] {
        var a: [String] = []
        if let u = url { a += ["--config", u.path] }
        // Never wait for someone to type a password on a terminal that is not there.
        a.append("--ask-password=false")
        if password != nil { a += ["--password-command", "/bin/cat"] }
        return a
    }
}

/// Stops a running rclone (and the stage that runs it) from another thread.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [Int: () -> Void] = [:]
    private var next = 0

    public init() {}

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    public func cancel() {
        lock.lock()
        cancelled = true
        let hs = Array(handlers.values)
        lock.unlock()
        hs.forEach { $0() }
    }

    func onCancel(_ h: @escaping () -> Void) -> Int {
        lock.lock()
        if cancelled { lock.unlock(); h(); return -1 }
        next += 1
        handlers[next] = h
        let id = next
        lock.unlock()
        return id
    }

    func remove(_ id: Int) { lock.lock(); handlers[id] = nil; lock.unlock() }
}

final class LockedBox<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    var get: T { l.lock(); defer { l.unlock() }; return v }
    func with<R>(_ f: (inout T) -> R) -> R { l.lock(); defer { l.unlock() }; return f(&v) }
}
