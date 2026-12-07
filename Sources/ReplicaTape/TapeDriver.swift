import Foundation

/// A tape drive as AlphaReplica uses it: what is loaded, format it, mount it as
/// a folder (LTFS), unmount. Writing and verifying go through the normal copy
/// engine on the mount point.
public protocol TapeDriver: AnyObject {
    var name: String { get }
    func drives() throws -> [TapeDrive]
    /// Name of the LTFS volume in `drive`, nil when the tape is blank or not LTFS.
    func loadedTape(in drive: String) throws -> String?
    func format(drive: String, _ format: TapeFormat) throws
    func mount(drive: String) throws -> URL
    func unmount(drive: String) throws
    /// Writes the tape's index now (the tape is mounted for writing). A driver that cannot does nothing.
    func syncIndex(drive: String) throws
    func preflight() -> [PreflightCheck]
    /// Unmounts a tape left mounted by this process or by an AlphaReplica that is gone (quit or
    /// crashed during a session, a failed unmount); never one another running session holds.
    /// True when one was unmounted. A driver without real mounts does nothing.
    @discardableResult func releaseLeftover(drive: String) throws -> Bool
    /// What identifies the volume mounted at `root` (its device number): a session checks it has not
    /// changed before each step, so a tape unmounted behind its back is noticed. nil: nothing there.
    func mountIdentity(_ root: URL) -> UInt64?
}

public extension TapeDriver {
    func syncIndex(drive: String) throws {}
    @discardableResult func releaseLeftover(drive: String) throws -> Bool { false }
    func mountIdentity(_ root: URL) -> UInt64? { TapeMount.device(root) }
    /// The defaults Canister uses (Discovery Channel layout, compression on), on a tape that holds no LTFS volume.
    func format(drive: String, name: String, serial: String) throws {
        try format(drive: drive, TapeFormat(name: name, serial: serial))
    }
}

extension TapeDriver {
    /// What a format may destroy: an erase only the volume the operator confirmed, a plain format
    /// only a blank tape. `actual` is the name read from the drive just now (nil: blank).
    static func checkLoaded(_ actual: String?, for format: TapeFormat, drive: String) throws {
        if format.erase {
            guard let actual, actual == format.current else {
                throw TapeError("Drive \(drive) holds \(actual.map { "“\($0)”" } ?? "a blank tape"), not “\(format.current ?? "")”. Check the drive again: nothing was erased.")
            }
        } else if let actual {
            throw TapeError("Drive \(drive) holds the LTFS volume “\(actual)”: erase it to format it. Nothing was done.")
        }
    }
}

public enum TapeMount {
    /// `stat(path).st_dev`: an LTFS mount has its own device; the folder under it has the disk's.
    public static func device(_ url: URL) -> UInt64? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return UInt64(bitPattern: Int64(st.st_dev))
    }
}

/// How a tape is formatted: what Canister's "Erase LTO Tape" sheet offers.
public struct TapeFormat: Equatable, Sendable {
    /// LTFS volume name (what Finder, Canister and the catalogue show).
    public var name: String
    /// LTFS tape serial: 6 characters, A–Z and 0–9 (Canister proposes the date, yyMMdd).
    public var serial: String
    /// Discovery Channel's delivery spec: a `metadata.xml` at the root must sit in the index partition.
    /// Canister formats every tape this way; it changes nothing for other workflows.
    public var discovery = true
    /// Netflix (and most studio deliveries): LTO hardware compression off.
    public var netflix = false
    /// The tape holds an LTFS volume that this format destroys (mkltfs --force).
    public var erase = false
    /// With `erase`: the name of the volume the operator agreed to destroy. The driver reads the tape
    /// again just before formatting and erases nothing unless the drive holds exactly that volume
    /// (the name shown on screen may be older than the tape in the drive).
    public var current: String?

    public init(name: String, serial: String, discovery: Bool = true, netflix: Bool = false, erase: Bool = false, current: String? = nil) {
        self.name = name; self.serial = serial; self.discovery = discovery; self.netflix = netflix; self.erase = erase
        self.current = current
    }

    /// Canister's default serial: today's date, yyMMdd.
    public static func defaultSerial(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyMMdd"
        return f.string(from: date)
    }

    public static func isValidSerial(_ s: String) -> Bool {
        s.count == 6 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// Why this format cannot run, empty when it can.
    public var problems: [String] {
        var p: [String] = []
        if name.isEmpty { p.append("Give the tape a name.") }
        else if !TapeName.isSafe(name) { p.append("“\(TapeName.safeFileName(name))” is not a usable tape name (no /, :, leading dot or control character).") }
        if !Self.isValidSerial(serial) { p.append("The serial must be 6 characters, A–Z and 0–9.") }
        if erase && (current ?? "").isEmpty { p.append("Erasing needs the name of the volume it destroys.") }
        return p
    }

    /// The arguments Canister passes to mkltfs, in the same long form.
    public func mkltfsArguments(drive: String) -> [String] {
        ["--device=\(drive)", "--volume-name=\(name)", "--tape-serial=\(serial)"]
            + (discovery ? ["--rules=size=1M/name=metadata.xml"] : [])
            + (netflix ? ["--no-compression"] : [])
            + (erase ? ["--force"] : [])
    }
}

public struct TapeDrive: Equatable, Sendable, Codable {
    public var id: String
    public var model: String
    public var serial: String
    public init(id: String, model: String, serial: String) { self.id = id; self.model = model; self.serial = serial }
}

public struct PreflightCheck: Equatable, Sendable {
    public enum State: Sendable { case ok, warning, failed }
    public var title: String
    public var state: State
    public var detail: String
    public init(title: String, state: State, detail: String) { self.title = title; self.state = state; self.detail = detail }
}

public struct TapeError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

// MARK: - Simulated tapes (tests, demos, dry runs)

/// A "library" folder where each sub-folder is a tape and one drive slot holds one of them.
/// Lets the whole write → verify → catalogue → restore path run without hardware.
public final class FolderTapeDriver: TapeDriver {
    public let name = "Simulated tape library"
    public let library: URL
    public private(set) var loaded: String?
    private var formatted: Set<String> = []
    /// Tests: the tape's mount has gone away (as when ltfs is killed or the tape unmounted by hand)
    /// until the next `mount`.
    public var mountLost = false

    public init(library: URL) {
        self.library = library
        try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        formatted = Set((try? FileManager.default.contentsOfDirectory(atPath: library.path))?.filter { !$0.hasPrefix(".") } ?? [])
    }

    /// Put a tape in the drive (`nil` = blank tape).
    public func load(_ tape: String?) { loaded = tape }

    public func drives() throws -> [TapeDrive] { [TapeDrive(id: "0", model: "Simulated LTO", serial: "SIM0001")] }
    public func loadedTape(in drive: String) throws -> String? { loaded.flatMap { formatted.contains($0) ? $0 : nil } }

    public func format(drive: String, _ format: TapeFormat) throws {
        let name = format.name
        guard TapeName.isSafe(name) else { throw TapeError("“\(TapeName.safeFileName(name))” is not a usable tape name.") }
        if let why = format.problems.first { throw TapeError(why) }
        let actual = try loadedTape(in: drive)
        try Self.checkLoaded(actual, for: format, drive: drive)
        let u = library.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: u)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        formatted.insert(name)
        loaded = name
    }

    public func mount(drive: String) throws -> URL {
        guard let t = loaded, formatted.contains(t) else { throw TapeError("No LTFS tape in the drive.") }
        mountLost = false
        return library.appendingPathComponent(t, isDirectory: true)
    }

    public func unmount(drive: String) throws {}

    public func mountIdentity(_ root: URL) -> UInt64? { mountLost ? nil : TapeMount.device(root) }

    public func preflight() -> [PreflightCheck] {
        [PreflightCheck(title: "Simulated library", state: .ok, detail: library.path)]
    }
}

// MARK: - LTFS (IBM / HPE / Quantum drives through the LTFS reference implementation)

/// Drives real LTO through the LTFS command-line tools (`ltfs`, `mkltfs`) and macFUSE.
///
/// AlphaReplica ships its own LTFS (`scripts/build-ltfs.sh`: the open-source reference
/// implementation, the same code Canister ships, built with its ICU) in
/// `AlphaReplica.app/Contents/Helpers/LTFS`, and uses it first. It writes that LTFS's configuration
/// itself (`ltfs.conf` in Application Support/AlphaReplica/LTFS, with the plugins' real path) and
/// passes it to every call. Only macFUSE must be installed. Without its own LTFS (a build without
/// it, an Intel Mac for now) it falls back to an installed one: Canister's 2.4.8.2 in
/// `/usr/local/canister/bin`, a vendor's in /Library/Frameworks/LTFS.framework, Homebrew's.
///
/// Canister mounts a tape with
/// `ltfs <~/Library/Application Support/Canister/.MountIndexData/<id>> -o devname=0 -o volname=<TAPE>
///  -o sync_type=time@5 -o daemon_timeout=600 -f` (AlphaReplica writes the index less often, see `indexMinutes`).
/// AlphaReplica mounts under its own Application Support folder (never
/// /Volumes, which only root may write) and never touches a drive another program has mounted.
/// Like Canister it runs `ltfs -f` and keeps it running for as long as the tape is mounted; ltfs's
/// messages go to ~/Library/Logs/AlphaReplica/ltfs-drive<n>.log (a pipe nobody reads fills up at
/// 16 KB and blocks ltfs mid-mount, as happened on the archive Mac on 2026-12-04; a pipe closed by a
/// quitting app would kill ltfs with SIGPIPE in the middle of a write).
/// Mounting, formatting, writing and reading back were checked on the archive Mac's two LTO-8
/// drives from 2026-12-04 with Canister's LTFS.
public final class LTFSDriver: TapeDriver {
    public let name = "LTFS"
    public let ltfs: URL?
    public let mkltfs: URL?
    /// The configuration file passed to every call: set for AlphaReplica's own LTFS, which has no
    /// usable built-in path; nil for an installed LTFS, which finds its own.
    public let config: URL?

    /// The LTFS release `scripts/build-ltfs.sh` builds (its `ltfs -V` says "2.4.9.0 (Prelim)": upstream's VERSION file).
    public static let ownVersion = "2.4.9.1"

    static let searchPaths = ["/usr/local/canister/bin",
                              "/Library/Frameworks/LTFS.framework/Versions/Current/usr/bin",
                              "/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin", "/usr/bin"]

    public static var mountRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/Mounts", isDirectory: true)
    }

    /// Where each mount's ltfs messages go.
    public static var logFolder: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/AlphaReplica", isDirectory: true)
    }

    /// Where this driver mounts tapes and keeps ltfs's messages (the static folders, except in tests).
    let mounts: URL
    let logs: URL
    /// Tests: the process list (`ps -o pid=,ppid=,command=`), what is mounted, the umount tool.
    var processList: (() -> String)?
    var mountStateOverride: ((URL) -> Bool?)?
    var umountTool = URL(fileURLWithPath: "/sbin/umount")

    /// For tests: explicit tools and folders.
    init(ltfs: URL?, mkltfs: URL?, config: URL? = nil, mounts: URL, logs: URL) {
        self.ltfs = ltfs; self.mkltfs = mkltfs; self.config = config; self.mounts = mounts; self.logs = logs
    }

    public init() {
        mounts = Self.mountRoot
        logs = Self.logFolder
        if let own = Self.ownLTFS(), let conf = try? Self.writeConfig(plugins: own.appendingPathComponent("lib/ltfs"), folder: Self.configFolder) {
            ltfs = own.appendingPathComponent("bin/ltfs")
            mkltfs = own.appendingPathComponent("bin/mkltfs")
            config = conf
            return
        }
        // Fixed folders only, never $PATH: the tool that formats and mounts tapes must not depend on the environment.
        func find(_ tool: String) -> URL? {
            for dir in Self.searchPaths {
                let u = URL(fileURLWithPath: dir).appendingPathComponent(tool)
                if FileManager.default.isExecutableFile(atPath: u.path) { return u }
            }
            return nil
        }
        ltfs = find("ltfs")
        mkltfs = find("mkltfs")
        config = nil
    }

    // MARK: AlphaReplica's own LTFS

    /// The folder holding AlphaReplica's own LTFS (`bin/`, `lib/`), in this order:
    /// `$ALPHAREPLICA_LTFS`; inside the app (`Contents/Helpers/LTFS`, next to `Contents/MacOS`);
    /// the repository's `build/ltfs` (`scripts/build-ltfs.sh`, for `swift run`).
    public static func ownLTFS(environment env: [String: String] = ProcessInfo.processInfo.environment,
                               executableURL: URL? = Bundle.main.executableURL) -> URL? {
        func ok(_ root: URL) -> Bool {
            FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("bin/ltfs").path)
                && FileManager.default.fileExists(atPath: root.appendingPathComponent("lib/ltfs/libtape-iokit.so").path)
        }
        if let p = env["ALPHAREPLICA_LTFS"], !p.isEmpty {
            let u = URL(fileURLWithPath: p, isDirectory: true)
            return ok(u) ? u : nil                                    // asked for this one: never another
        }
        guard let exe = executableURL?.resolvingSymlinksInPath() else { return nil }
        let dir = exe.deletingLastPathComponent()
        var candidates = [dir.deletingLastPathComponent().appendingPathComponent("Helpers/LTFS", isDirectory: true)]
        // .build/<config>/AlphaReplica → <repo>/build/ltfs
        var up = dir
        for _ in 0..<4 {
            up = up.deletingLastPathComponent()
            candidates.append(up.appendingPathComponent("build/ltfs", isDirectory: true))
        }
        return candidates.first(where: ok)
    }

    /// Where AlphaReplica keeps its LTFS's configuration.
    public static var configFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/LTFS", isDirectory: true)
    }

    /// LTFS's own `ltfs.conf`, pointing at `plugins` (the reference file with its paths filled in, a
    /// test keeps the two in step). LTFS reads a plugin's path to the end of its line, so spaces are
    /// fine there; it stops an `include` at the first space, and "Application Support" has one, so the
    /// reference file's `include ltfs.conf.local` is left out (it only adds options of your own).
    static func configText(plugins: String) -> String {
        """
        # Written by AlphaReplica for the LTFS it ships; rewritten when the app moves.
        plugin tape iokit \(plugins)/libtape-iokit.so
        plugin tape file \(plugins)/libtape-file.so
        plugin tape itdtimg \(plugins)/libtape-itdtimg.so
        plugin iosched unified \(plugins)/libiosched-unified.so
        plugin iosched fcfs \(plugins)/libiosched-fcfs.so
        plugin kmi flatfile \(plugins)/libkmi-flatfile.so
        plugin kmi simple \(plugins)/libkmi-simple.so
        default tape iokit
        default iosched unified
        default kmi none

        """
    }

    /// Writes `folder/ltfs.conf` when it differs.
    static func writeConfig(plugins: URL, folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let conf = folder.appendingPathComponent("ltfs.conf")
        let text = configText(plugins: plugins.path)
        if (try? String(contentsOf: conf, encoding: .utf8)) != text {
            try Data(text.utf8).write(to: conf, options: .atomic)
        }
        return conf
    }

    /// `ltfs` arguments with the configuration, when there is one.
    func ltfsArguments(_ args: [String]) -> [String] {
        args + (config.map { ["-o", "config_file=\($0.path)"] } ?? [])
    }

    /// `mkltfs` arguments with the configuration first, when there is one.
    func mkltfsArguments(_ args: [String]) -> [String] {
        (config.map { ["--config=\($0.path)"] } ?? []) + args
    }

    public static var macFUSEVersion: String? {
        for p in ["/Library/Filesystems/macfuse.fs", "/Library/Filesystems/osxfuse.fs"] {
            if let b = Bundle(path: p) { return (b.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "installed" }
        }
        return nil
    }
    public static var macFUSEInstalled: Bool { macFUSEVersion != nil }

    /// "2.4.8.2" from `ltfs -V`; for AlphaReplica's own, the release it was built from.
    public var version: String? {
        if config != nil { return Self.ownVersion }
        guard let ltfs, let out = try? run(ltfs, ["-V"], timeout: 15) else { return nil }
        return out.range(of: #"LTFS version ([0-9.]+[0-9])"#, options: .regularExpression)
            .map { String(out[$0]).replacingOccurrences(of: "LTFS version ", with: "") }
    }

    /// Another LTFS process holding a drive (Canister, another AlphaReplica…): read from the process list only.
    public struct Busy: Equatable, Sendable {
        public var pid: Int32; public var owner: String; public var tape: String?; public var mountPoint: String
        /// The process that started this ltfs (`ltfs -f` stays its child); nil when the list did not say.
        /// 1 (launchd) when that process is gone: the AlphaReplica that mounted the tape quit or crashed.
        public var ppid: Int32? = nil

        /// An AlphaReplica mount that no running session holds: started by `me` (this process, outside
        /// any session) or left by an AlphaReplica that is gone. It may be unmounted.
        public func isLeftover(of me: Int32 = getpid()) -> Bool {
            owner == "AlphaReplica" && (ppid == me || ppid == 1)
        }
        /// The AlphaReplica session (app or `replica`) holding the drive, for messages.
        public var sessionPID: Int32 { ppid ?? pid }
    }

    public static func busy(drive: String, processList: String? = nil) -> Busy? {
        let text: String
        if let processList { text = processList } else {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axww", "-o", "pid=,ppid=,command="]
            let out = Pipe(); p.standardOutput = out
            guard (try? p.run()) != nil else { return nil }
            text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
        }
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " "), let pid = Int32(line[..<sp]) else { continue }
            var cmd = String(line[line.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
            // `pid ppid command`; older lists (and tests) give `pid command`: a command never starts with a number.
            var ppid: Int32?
            if let sp2 = cmd.firstIndex(of: " "), let pp = Int32(cmd[..<sp2]) {
                ppid = pp
                cmd = String(cmd[cmd.index(after: sp2)...]).trimmingCharacters(in: .whitespaces)
            }
            guard cmd.contains("/ltfs "), cmd.contains("devname=\(drive) ") || cmd.hasSuffix("devname=\(drive)") else { continue }
            // AlphaReplica may run Canister's ltfs binary: tell them apart by the mount point.
            let owner = cmd.contains("AlphaReplica/Mounts/") ? "AlphaReplica" : cmd.contains("/canister/") ? "Canister" : "another program"
            let tape = cmd.range(of: #"volname=[^ ]+"#, options: .regularExpression).map { String(cmd[$0].dropFirst(8)) }
            let afterTool = cmd.components(separatedBy: "/ltfs ").dropFirst().first ?? ""
            let mp = afterTool.components(separatedBy: " -o ").first ?? ""
            return Busy(pid: pid, owner: owner, tape: tape, mountPoint: mp, ppid: ppid)
        }
        return nil
    }

    /// `busy(drive:)` from the real process list, or the tests' one.
    func busyNow(_ drive: String) -> Busy? { Self.busy(drive: drive, processList: processList?()) }

    /// `mountState`, or the tests' one.
    func state(_ mp: URL) -> Bool? {
        if let f = mountStateOverride { return f(mp) }
        return Self.mountState(mp)
    }

    /// Who holds a drive, from this process's point of view.
    enum Holder: Equatable {
        case free
        /// Another program (Canister…) or another user's AlphaReplica: its own mount point.
        case otherProgram(Busy)
        /// An ltfs on our mount point that has not mounted yet (or is writing its index on the way out).
        case mounting(Busy)
        /// Mounted by another AlphaReplica that is still running (the app, or `replica` in Terminal).
        case otherSession(Busy)
        /// Mounted by this process outside any session, or by an AlphaReplica that is gone.
        case leftover(Busy)
    }

    func holder(_ drive: String) -> Holder {
        guard let b = busyNow(drive) else { return .free }
        let mp = mountPoint(drive)
        if b.mountPoint != mp.path { return .otherProgram(b) }
        if state(mp) == nil { return .mounting(b) }
        return b.isLeftover() ? .leftover(b) : .otherSession(b)
    }

    /// Refuses a drive someone else holds: another program, an ltfs still mounting, another
    /// AlphaReplica session. A leftover (see `Busy.isLeftover`) is allowed.
    func refuseIfHeld(_ drive: String) throws {
        guard ltfs != nil else { throw TapeError("LTFS is not installed on this Mac.") }
        switch holder(drive) {
        case .free, .leftover: return
        case .otherProgram(let b):
            throw TapeError("Drive \(drive) is in use by \(b.owner)\(b.tape.map { " (\($0) mounted)" } ?? ""). Unmount it there first.")
        case .mounting(let b):
            throw TapeError("Drive \(drive) is being mounted by another AlphaReplica (pid \(b.sessionPID)): try again in a minute.")
        case .otherSession(let b):
            throw TapeError("Drive \(drive) is in use by another AlphaReplica session (pid \(b.sessionPID)). AlphaReplica leaves it alone until that session ends.")
        }
    }

    @discardableResult
    public func releaseLeftover(drive: String) throws -> Bool {
        guard case .leftover = holder(drive) else { return false }
        try unmount(drive: drive)
        return true
    }

    public func preflight() -> [PreflightCheck] {
        var c: [PreflightCheck] = []
        if let ltfs {
            let v = version
            let origin = config != nil ? " (AlphaReplica's own)" : ltfs.path.hasPrefix("/usr/local/canister/") ? " (installed by Canister)" : ""
            c.append(PreflightCheck(title: "LTFS \(v ?? "")", state: .ok, detail: ltfs.path + origin))
        } else {
            c.append(PreflightCheck(title: "LTFS", state: .failed,
                                    detail: "Not found. AlphaReplica ships its own LTFS for Apple-silicon Macs; on this Mac, install the LTFS from your drive's vendor (or Canister's)."))
        }
        c.append(PreflightCheck(title: "mkltfs", state: mkltfs == nil ? .warning : .ok, detail: mkltfs?.path ?? "Needed only to format new tapes."))
        c.append(PreflightCheck(title: "macFUSE \(Self.macFUSEVersion ?? "")", state: Self.macFUSEInstalled ? .ok : .failed,
                                detail: Self.macFUSEInstalled ? "installed" : "LTFS mounts through macFUSE; it is not installed (macfuse.github.io)."))
        if let b = busyNow("0") {
            c.append(PreflightCheck(title: "Drive 0", state: .warning,
                                    detail: "In use by \(b.owner)\(b.tape.map { ": \($0) is mounted" } ?? ""). AlphaReplica leaves it alone until it is unmounted."))
        } else if ltfs != nil {
            let d = (try? drives()) ?? []
            c.append(PreflightCheck(title: "Drives", state: d.isEmpty ? .warning : .ok,
                                    detail: d.isEmpty ? "No tape drive answered. Check the SAS/Thunderbolt adapter and power."
                                                      : d.map { "\($0.model) (\($0.id))" }.joined(separator: ", ")))
        }
        c.append(PreflightCheck(title: "Firmware", state: .ok,
                                detail: "Drive firmware updates: use Canister's LTO maintenance or the vendor tool (HPE L&TT, IBM ITDT) for now."))
        return c
    }

    @discardableResult
    func run(_ tool: URL?, _ args: [String], timeout: TimeInterval = 600, anyStatus: Bool = false) throws -> String {
        guard let tool else { throw TapeError("LTFS tools are not installed.") }
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        // Read while the tool runs: ltfs and mkltfs print far more than a pipe holds, and a full
        // pipe blocks them forever.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let reader = out.fileHandleForReading
        DispatchQueue.global().async { box.data = reader.readDataToEndOfFile(); done.signal() }
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate(); throw TapeError("\(tool.lastPathComponent) did not answer within \(Int(timeout)) s") }
        // A child the tool left behind may keep the pipe open: do not wait for it.
        let text = done.wait(timeout: .now() + 5) == .success ? String(decoding: box.data, as: UTF8.self) : ""
        guard p.terminationStatus == 0 || anyStatus else {
            throw TapeError("\(tool.lastPathComponent) \(args.joined(separator: " ")) failed (\(p.terminationStatus)): \(Self.errorSummary(text))")
        }
        return text
    }

    /// ltfs's error lines ("LTFS17168E …"), else the end of its output.
    static func errorSummary(_ text: String) -> String {
        let errors = text.split(separator: "\n").filter { $0.range(of: #"LTFS[0-9]+E "#, options: .regularExpression) != nil }
        if !errors.isEmpty { return errors.suffix(3).joined(separator: " · ") }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
    }

    /// `ltfs -o device_list` prints one line per drive: "Device Name = 0, Vender ID = IBM, Product ID = ULTRIUM-HH8, Serial Number = …".
    /// LTFS 2.4.8 exits with 1 even when it lists drives (archive Mac, 2026-12-04): the lines decide.
    public func drives() throws -> [TapeDrive] {
        Self.parseDeviceList(try run(ltfs, ltfsArguments(["-o", "device_list"]), timeout: 60, anyStatus: true))
    }

    static func parseDeviceList(_ text: String) -> [TapeDrive] {
        text.split(separator: "\n").compactMap { line in
            guard line.contains("Device Name") else { return nil }
            var f: [String: String] = [:]
            for part in line.split(separator: ",") {
                let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { f[kv[0].components(separatedBy: " ").suffix(2).joined(separator: " ")] = kv[1] }
            }
            guard let id = f["Device Name"] ?? f.first(where: { $0.key.hasSuffix("Name") })?.value else { return nil }
            return TapeDrive(id: id, model: [f["Vender ID"] ?? f["Vendor ID"], f["Product ID"]].compactMap { $0 }.joined(separator: " "),
                             serial: f["Serial Number"] ?? "")
        }
    }

    func mountPoint(_ drive: String) -> URL {
        mounts.appendingPathComponent("LTFS_\(drive.filter { $0.isLetter || $0.isNumber })", isDirectory: true)
    }

    /// Mounts the tape read-only to read its name (unless it is already mounted here), then leaves it as it found it.
    /// nil: a blank tape (never partitioned, or wiped). An empty drive throws "No tape in drive …".
    /// A drive another AlphaReplica session holds, or one still mounting, throws (`refuseIfHeld`).
    public func loadedTape(in drive: String) throws -> String? {
        try refuseIfHeld(drive)
        let wasMounted = state(mountPoint(drive)) != nil
        let mp: URL
        do { mp = try mount(drive: drive, readOnly: true) } catch let e as TapeError {
            if e.description.contains(Self.notPartitioned) { return nil }
            if e.description.contains(Self.noMedium) { throw TapeError("No tape in drive \(drive).") }
            throw e
        }
        defer { if !wasMounted { try? unmount(drive: drive) } }
        return Self.volumeName(mp)
    }

    /// LTFS 2.4 messages: "Cannot read volume: medium is not partitioned" (a blank tape), "No medium present".
    static let notPartitioned = "LTFS17168E", noMedium = "LTFS12016E"

    /// LTFS exposes the volume name as an extended attribute on the mount root ("ltfs.volumeName" with LTFS 2.4.8).
    static func volumeName(_ mp: URL) -> String? {
        for key in ["ltfs.volumeName", "user.ltfs.volumeName"] {
            let n = getxattr(mp.path, key, nil, 0, 0, 0)
            if n > 0 {
                var buf = [UInt8](repeating: 0, count: n)
                getxattr(mp.path, key, &buf, n, 0, 0)
                return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
            }
        }
        return nil
    }

    /// nil when `mp` is not an LTFS mount; otherwise whether it is mounted read-only.
    static func mountState(_ mp: URL) -> Bool? {
        var s = statfs()
        guard statfs(mp.path, &s) == 0 else { return nil }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        guard text(s.f_mntonname) == mp.resolvingSymlinksInPath().path, text(s.f_mntfromname).hasPrefix("ltfs") else { return nil }
        return s.f_flags & UInt32(MNT_RDONLY) != 0
    }

    func logFile(_ drive: String) -> URL {
        logs.appendingPathComponent("ltfs-drive\(drive.filter { $0.isLetter || $0.isNumber }).log")
    }

    /// Formats the loaded tape like Canister does. Without `erase`, mkltfs refuses a tape that already
    /// holds an LTFS volume; with it (the operator typed that volume's name) the volume is destroyed.
    public func format(drive: String, _ format: TapeFormat) throws {
        if let why = format.problems.first { throw TapeError(why) }
        guard ltfs != nil else { throw TapeError("LTFS is not installed on this Mac.") }
        guard mkltfs != nil else { throw TapeError("mkltfs is not installed on this Mac.") }
        let mp = mountPoint(drive)
        let lastResort = "Only if no AlphaReplica is using it any more, unmount it in Terminal as a last resort: umount \"\(mp.path)\""
        // A tape mounted here may be one another AlphaReplica (the app, or `replica` in Terminal) is
        // writing: never pull it from under it. Only a leftover mount is unmounted, as 0.2.7 did.
        switch holder(drive) {
        case .free:
            if state(mp) != nil {   // mounted, but no ltfs in the process list: who holds it is unknown
                throw TapeError("Drive \(drive) is mounted at \(mp.path) and AlphaReplica cannot tell by whom. Nothing was formatted. \(lastResort)")
            }
        case .otherProgram(let b):
            throw TapeError("Drive \(drive) is in use by \(b.owner)\(b.tape.map { " (\($0) mounted)" } ?? ""). Unmount it there first. Nothing was formatted.")
        case .mounting(let b):
            throw TapeError("Drive \(drive) is being mounted by another AlphaReplica (pid \(b.sessionPID)): try again in a minute. Nothing was formatted.")
        case .otherSession(let b):
            throw TapeError("Drive \(drive) is mounted at \(mp.path) by another AlphaReplica session (pid \(b.sessionPID)). Nothing was formatted: wait for that session to end. \(lastResort)")
        case .leftover:
            try unmount(drive: drive)
        }
        // Read the tape again now: what the screen showed may be an earlier tape.
        if format.erase {
            try Self.checkLoaded(try loadedTape(in: drive), for: format, drive: drive)
        } else if let actual = try? loadedTape(in: drive) {
            try Self.checkLoaded(actual, for: format, drive: drive)
        }
        // Nothing was mounted before the re-read, so nothing may be now: mkltfs needs the drive to itself.
        try unmount(drive: drive)
        try run(mkltfs, mkltfsArguments(format.mkltfsArguments(drive: drive)), timeout: 3600)
    }

    public func mount(drive: String) throws -> URL { try mount(drive: drive, readOnly: false) }

    /// Starts `ltfs -f` (it stays running while the tape is mounted) and waits until the mount
    /// point is an LTFS volume, ltfs gives up, or `timeout` passes. A writable mount already in
    /// place is reused; a read-only one is unmounted first when writing is asked for.
    func mount(drive: String, readOnly: Bool, timeout: TimeInterval = 600) throws -> URL {
        try refuseIfHeld(drive)
        let mp = mountPoint(drive)
        if let ro = state(mp) {
            if readOnly || !ro { return mp }
            try unmount(drive: drive)
        }
        guard let ltfs else { throw TapeError("LTFS is not installed on this Mac.") }
        let fm = FileManager.default
        try fm.createDirectory(at: mp, withIntermediateDirectories: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logFile(drive)
        fm.createFile(atPath: log.path, contents: nil)
        let fh = try FileHandle(forWritingTo: log)
        defer { try? fh.close() }   // ltfs keeps its own copy

        let p = Process()
        p.executableURL = ltfs
        p.arguments = ltfsArguments(Self.mountArguments(mountPoint: mp.path, drive: drive, readOnly: readOnly))
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if state(mp) != nil { return mp }
            if !p.isRunning {
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                throw TapeError("LTFS could not mount drive \(drive): \(Self.errorSummary(text))")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        p.terminate()
        throw TapeError("LTFS did not mount drive \(drive) within \(Int(timeout)) s (log: \(log.path)).")
    }

    /// Minutes between the indexes LTFS writes by itself while a tape is written.
    /// Each one stops the drive: measured on LTO-8, about half a minute with nothing written. Canister
    /// and LTFS's default write one every 5 minutes — a tenth of the session lost. A session writes
    /// its own index when everything is written (`syncIndex`), so this one only bounds what a power
    /// cut can cost: at most this much writing is redone when the session resumes.
    public static let indexMinutes = 30

    /// Canister's options, with the index written less often; read-only when only the name is needed.
    static func mountArguments(mountPoint: String, drive: String, readOnly: Bool) -> [String] {
        [mountPoint, "-o", "devname=\(drive)", "-o", "sync_type=time@\(indexMinutes)", "-o", "daemon_timeout=600"]
            + (readOnly ? ["-o", "ro"] : []) + ["-f"]
    }

    /// Asks LTFS to write its index now (its `ltfs.sync` attribute on the volume's root).
    public func syncIndex(drive: String) throws {
        let mp = mountPoint(drive)
        guard state(mp) == false else { throw TapeError("Drive \(drive) is not mounted for writing.") }
        let one = Array("1".utf8)
        guard setxattr(mp.path, "ltfs.sync", one, one.count, 0, 0) == 0 else {
            throw TapeError("LTFS did not write its index: \(String(cString: strerror(errno)))")
        }
    }

    /// Unmounts and waits for ltfs to write its index and exit.
    public func unmount(drive: String) throws {
        let mp = mountPoint(drive)
        guard state(mp) != nil else { return }
        let p = Process()
        p.executableURL = umountTool
        p.arguments = [mp.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw TapeError("Drive \(drive) could not be unmounted (a file on the tape may still be open).")
        }
        let deadline = Date().addingTimeInterval(600)
        while let b = busyNow(drive), b.mountPoint == mp.path, Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
    }
}
