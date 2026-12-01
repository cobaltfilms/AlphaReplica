import Foundation

/// A tape drive as AlphaReplica uses it: what is loaded, format it, mount it as
/// a folder (LTFS), unmount. Writing and verifying go through the normal copy
/// engine on the mount point.
public protocol TapeDriver: AnyObject {
    var name: String { get }
    func drives() throws -> [TapeDrive]
    /// Name of the LTFS volume in `drive`, nil when the tape is blank or not LTFS.
    func loadedTape(in drive: String) throws -> String?
    func format(drive: String, name: String, serial: String) throws
    func mount(drive: String) throws -> URL
    func unmount(drive: String) throws
    func preflight() -> [PreflightCheck]
}

public struct TapeDrive: Equatable, Sendable, Codable {
    public var id: String
    public var model: String
    public var serial: String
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

    public init(library: URL) {
        self.library = library
        try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        formatted = Set((try? FileManager.default.contentsOfDirectory(atPath: library.path))?.filter { !$0.hasPrefix(".") } ?? [])
    }

    /// Put a tape in the drive (`nil` = blank tape).
    public func load(_ tape: String?) { loaded = tape }

    public func drives() throws -> [TapeDrive] { [TapeDrive(id: "0", model: "Simulated LTO", serial: "SIM0001")] }
    public func loadedTape(in drive: String) throws -> String? { loaded.flatMap { formatted.contains($0) ? $0 : nil } }

    public func format(drive: String, name: String, serial: String) throws {
        guard TapeName.isSafe(name) else { throw TapeError("“\(TapeName.safeFileName(name))” is not a usable tape name.") }
        let u = library.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: u)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        formatted.insert(name)
        loaded = name
    }

    public func mount(drive: String) throws -> URL {
        guard let t = loaded, formatted.contains(t) else { throw TapeError("No LTFS tape in the drive.") }
        return library.appendingPathComponent(t, isDirectory: true)
    }

    public func unmount(drive: String) throws {}

    public func preflight() -> [PreflightCheck] {
        [PreflightCheck(title: "Simulated library", state: .ok, detail: library.path)]
    }
}

// MARK: - LTFS (IBM / HPE / Quantum drives through the LTFS reference implementation)

/// Drives real LTO through the installed LTFS command-line tools (`ltfs`, `mkltfs`) and macFUSE.
///
/// On the archive Mac (checked 2026-12-01): Hedge Canister installs its own LTFS 2.4.8.2 in
/// `/usr/local/canister/bin` and mounts a tape with
/// `ltfs <~/Library/Application Support/Canister/.MountIndexData/<id>> -o devname=0 -o volname=<TAPE>
///  -o sync_type=time@5 -o daemon_timeout=600 -f`; an older LTFS 2.4.6 sits in /Library/Frameworks/LTFS.framework.
/// AlphaReplica prefers Canister's LTFS, mounts under its own Application Support folder (never
/// /Volumes, which only root may write) and never touches a drive another program has mounted.
/// **Writing has not yet been run against a physical drive.**
public final class LTFSDriver: TapeDriver {
    public let name = "LTFS"
    public let ltfs: URL?
    public let mkltfs: URL?
    private var mounts: [String: URL] = [:]

    static let searchPaths = ["/usr/local/canister/bin",
                              "/Library/Frameworks/LTFS.framework/Versions/Current/usr/bin",
                              "/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin", "/usr/bin"]

    public static var mountRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/Mounts", isDirectory: true)
    }

    public init() {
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
    }

    public static var macFUSEVersion: String? {
        for p in ["/Library/Filesystems/macfuse.fs", "/Library/Filesystems/osxfuse.fs"] {
            if let b = Bundle(path: p) { return (b.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "installed" }
        }
        return nil
    }
    public static var macFUSEInstalled: Bool { macFUSEVersion != nil }

    /// "2.4.8.2" from `ltfs -V`.
    public var version: String? {
        guard let ltfs, let out = try? run(ltfs, ["-V"], timeout: 15) else { return nil }
        return out.range(of: #"LTFS version ([0-9.]+[0-9])"#, options: .regularExpression)
            .map { String(out[$0]).replacingOccurrences(of: "LTFS version ", with: "") }
    }

    /// Another LTFS process holding a drive (Canister, another AlphaReplica…): read from the process list only.
    public struct Busy: Equatable, Sendable { public var pid: Int32; public var owner: String; public var tape: String?; public var mountPoint: String }

    public static func busy(drive: String, processList: String? = nil) -> Busy? {
        let text: String
        if let processList { text = processList } else {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axww", "-o", "pid=,command="]
            let out = Pipe(); p.standardOutput = out
            guard (try? p.run()) != nil else { return nil }
            text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
        }
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " "), let pid = Int32(line[..<sp]) else { continue }
            let cmd = String(line[line.index(after: sp)...])
            guard cmd.contains("/ltfs "), cmd.contains("devname=\(drive) ") || cmd.hasSuffix("devname=\(drive)") else { continue }
            let owner = cmd.contains("/canister/") ? "Canister" : cmd.contains("AlphaReplica") ? "AlphaReplica" : "another program"
            let tape = cmd.range(of: #"volname=[^ ]+"#, options: .regularExpression).map { String(cmd[$0].dropFirst(8)) }
            let afterTool = cmd.components(separatedBy: "/ltfs ").dropFirst().first ?? ""
            let mp = afterTool.components(separatedBy: " -o ").first ?? ""
            return Busy(pid: pid, owner: owner, tape: tape, mountPoint: mp)
        }
        return nil
    }

    public func preflight() -> [PreflightCheck] {
        var c: [PreflightCheck] = []
        if let ltfs {
            let v = version
            let isCanister = ltfs.path.hasPrefix("/usr/local/canister/")
            c.append(PreflightCheck(title: "LTFS \(v ?? "")", state: .ok,
                                    detail: ltfs.path + (isCanister ? " (installed by Canister)" : "")))
        } else {
            c.append(PreflightCheck(title: "LTFS", state: .failed,
                                    detail: "Not installed. Canister's installer provides it (LTFS 2.4.8.2), or the LTFS from your drive's vendor."))
        }
        c.append(PreflightCheck(title: "mkltfs", state: mkltfs == nil ? .warning : .ok, detail: mkltfs?.path ?? "Needed only to format new tapes."))
        c.append(PreflightCheck(title: "macFUSE \(Self.macFUSEVersion ?? "")", state: Self.macFUSEInstalled ? .ok : .failed,
                                detail: Self.macFUSEInstalled ? "installed" : "LTFS mounts through macFUSE; it is not installed (macfuse.github.io)."))
        if let b = Self.busy(drive: "0") {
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
    func run(_ tool: URL?, _ args: [String], timeout: TimeInterval = 600) throws -> String {
        guard let tool else { throw TapeError("LTFS tools are not installed.") }
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate(); throw TapeError("\(tool.lastPathComponent) did not answer within \(Int(timeout)) s") }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw TapeError("\(tool.lastPathComponent) \(args.joined(separator: " ")) failed (\(p.terminationStatus)): \(text.suffix(400))")
        }
        return text
    }

    /// `ltfs -o device_list` prints one line per drive: "Device Name = 0, Vender ID = IBM, Product ID = ULTRIUM-HH8, Serial Number = …".
    public func drives() throws -> [TapeDrive] {
        Self.parseDeviceList(try run(ltfs, ["-o", "device_list"], timeout: 60))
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
        Self.mountRoot.appendingPathComponent("LTFS_\(drive.filter { $0.isLetter || $0.isNumber })", isDirectory: true)
    }

    func refuseIfBusy(_ drive: String) throws {
        guard ltfs != nil else { throw TapeError("LTFS is not installed on this Mac.") }
        if let b = Self.busy(drive: drive), b.mountPoint != mountPoint(drive).path {
            throw TapeError("Drive \(drive) is in use by \(b.owner)\(b.tape.map { " (\($0) mounted)" } ?? ""). Unmount it there first.")
        }
    }

    public func loadedTape(in drive: String) throws -> String? {
        try refuseIfBusy(drive)
        let mp = try mount(drive: drive)
        // LTFS exposes the volume name as an extended attribute on the mount root.
        for key in ["user.ltfs.volumeName", "ltfs.volumeName"] {
            let n = getxattr(mp.path, key, nil, 0, 0, 0)
            if n > 0 {
                var buf = [UInt8](repeating: 0, count: n)
                getxattr(mp.path, key, &buf, n, 0, 0)
                return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
            }
        }
        return nil
    }

    /// Formats the loaded tape. Never forced: mkltfs refuses a tape that already holds LTFS data.
    public func format(drive: String, name: String, serial: String) throws {
        try refuseIfBusy(drive)
        try? unmount(drive: drive)
        try run(mkltfs, ["-d", drive, "-n", name, "-s", String(serial.prefix(6)).uppercased()], timeout: 1800)
    }

    public func mount(drive: String) throws -> URL {
        try refuseIfBusy(drive)
        if let m = mounts[drive], FileManager.default.fileExists(atPath: m.path) { return m }
        let mp = mountPoint(drive)
        try FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true)
        // Same options Canister uses; without -f, ltfs returns once the volume is mounted.
        try run(ltfs, [mp.path, "-o", "devname=\(drive)", "-o", "sync_type=time@5", "-o", "daemon_timeout=600"], timeout: 600)
        mounts[drive] = mp
        return mp
    }

    public func unmount(drive: String) throws {
        let mp = mounts[drive] ?? mountPoint(drive)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = [mp.path]
        try p.run(); p.waitUntilExit()
        mounts[drive] = nil
    }
}
