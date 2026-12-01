import Foundation
import CoreServices

// MARK: - Hardware inventory (never opens the drive)

/// A tape drive as macOS's own inventory sees it. Read from `system_profiler SPSASDataType`,
/// which does not open the drive — safe while Canister or an LTFS mount is using it.
public struct TapeHardware: Hashable, Sendable, Codable, Identifiable {
    public var id: String { sasAddress ?? "\(vendor) \(model)" }
    public var vendor: String
    public var model: String
    public var firmware: String
    public var sasAddress: String?
    public var adapter: String?

    public init(vendor: String, model: String, firmware: String, sasAddress: String? = nil, adapter: String? = nil) {
        self.vendor = vendor; self.model = model; self.firmware = firmware; self.sasAddress = sasAddress; self.adapter = adapter
    }

    /// LTO generation from the model ("ULTRIUM-HH8" → 8, "Ultrium 9-SCSI" → 9).
    public var generation: Int? {
        model.range(of: #"(?i)(?:ultrium|lto)[^0-9]*(\d{1,2})"#, options: .regularExpression)
            .flatMap { Int(model[$0].filter(\.isNumber)) }
    }
    public var isHalfHeight: Bool { model.uppercased().contains("HH") }

    public static func inventory() -> [TapeHardware] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPSASDataType", "-xml"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parse(systemProfilerXML: d)
    }

    /// SCSI peripheral device type 1 = sequential-access (tape).
    public static func parse(systemProfilerXML data: Data) -> [TapeHardware] {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return [] }
        var out: [TapeHardware] = []
        func walk(_ any: Any, adapter: String?) {
            if let arr = any as? [Any] { arr.forEach { walk($0, adapter: adapter) }; return }
            guard let d = any as? [String: Any] else { return }
            let here = (d["spsas_product"] as? String).map { [d["spsas_vendor"] as? String, $0].compactMap { $0 }.joined(separator: " ") } ?? adapter
            if (d["spsas_device_type"] as? Int) == 1, let model = d["device_model"] as? String {
                out.append(TapeHardware(vendor: (d["device_manufacturer"] as? String ?? "").trimmingCharacters(in: .whitespaces),
                                        model: model.trimmingCharacters(in: .whitespaces),
                                        firmware: (d["device_revision"] as? String ?? "").trimmingCharacters(in: .whitespaces),
                                        sasAddress: d["spsas_sasaddress"] as? String, adapter: here))
            }
            for (_, v) in d where v is [Any] || v is [String: Any] { walk(v, adapter: here) }
        }
        walk(root, adapter: nil)
        return out
    }
}

// MARK: - Firmware catalogue (AlphaReplica's own; no third-party service)

public struct FirmwareCatalog: Codable, Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public var vendor: String
        /// Matches the drive's model string (case-insensitive, e.g. "ULTRIUM-HH8").
        public var model: String
        public var latest: String?
        /// Where the operator gets the file (some sites need an account or accept terms).
        public var downloadPage: String
        public var file: String?
        public var notes: String?
        public var checked: String
        /// SHA-256 of `file` as the vendor published it. When known, a firmware file must match it
        /// (a local firmware.json can add it); otherwise the operator compares the hash shown.
        public var sha256: String?
    }
    public var updated: String
    public var entries: [Entry]

    /// Verified against Quantum's "LTO Standalone Tape Drives" page on 2026-12-01.
    public static let builtIn = FirmwareCatalog(updated: "2026-12-01", entries: [
        Entry(vendor: "QUANTUM", model: "ULTRIUM-HH9", latest: "T3Q1",
              downloadPage: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/",
              file: "LTO9_T3Q1.sas_hh.fmrz", notes: "SAS half-height", checked: "2026-12-01"),
        Entry(vendor: "QUANTUM", model: "ULTRIUM-HH8", latest: "S2T5",
              downloadPage: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/",
              file: "LTO8_S2T5.sas_hh.fmrz", notes: "SAS half-height", checked: "2026-12-01"),
        Entry(vendor: "QUANTUM", model: "ULTRIUM-HH7", latest: "S2T5",
              downloadPage: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/",
              file: "LTO7_S2T5.sas_hh.fmrz", notes: "SAS half-height", checked: "2026-12-01"),
        Entry(vendor: "IBM", model: "ULTRIUM", latest: nil,
              downloadPage: "https://www.ibm.com/support/fixcentral/",
              file: nil, notes: "IBM publishes firmware on Fix Central (account needed). Versions are not tracked here yet.", checked: "2026-12-01"),
        Entry(vendor: "HP", model: "ULTRIUM", latest: nil,
              downloadPage: "https://support.hpe.com/",
              file: nil, notes: "HPE firmware is vendor-locked (support contract) and installed with HPE L&TT on Windows or Linux; ITDT cannot flash it.", checked: "2026-12-01"),
    ])

    /// A local override (Application Support/AlphaReplica/firmware.json) wins over the built-in table.
    public static func current(overrideURL: URL? = nil) -> FirmwareCatalog {
        let url = overrideURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/firmware.json")
        if let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(FirmwareCatalog.self, from: d) { return c }
        return builtIn
    }

    public func entry(for hw: TapeHardware) -> Entry? {
        let v = hw.vendor.uppercased(), m = hw.model.uppercased()
        return entries.first { v.hasPrefix($0.vendor.uppercased()) && m == $0.model.uppercased() }
            ?? entries.first { v.hasPrefix($0.vendor.uppercased()) && m.hasPrefix($0.model.uppercased()) }
    }

    public enum Status: Equatable, Sendable {
        case upToDate(String)
        case updateAvailable(current: String, latest: String)
        case newerThanCatalogue(current: String, latest: String)
        case vendorLocked(String)
        case unknown(String)
    }

    public func status(of hw: TapeHardware) -> Status {
        guard let e = entry(for: hw) else { return .unknown("No firmware information for \(hw.vendor) \(hw.model).") }
        if e.vendor.uppercased().hasPrefix("HP") { return .vendorLocked(e.notes ?? "") }
        guard let latest = e.latest else { return .unknown(e.notes ?? "Latest version not tracked.") }
        let cur = hw.firmware.uppercased(), lat = latest.uppercased()
        if cur == lat { return .upToDate(cur) }
        // Same family (first two characters, e.g. S2T4 → S2T5): ordering by characters is the vendors' scheme.
        if cur.count == lat.count && cur.prefix(2) == lat.prefix(2) {
            return cur < lat ? .updateAvailable(current: cur, latest: lat) : .newerThanCatalogue(current: cur, latest: lat)
        }
        return .unknown("Firmware \(cur) is from a different family than \(lat); check the vendor's release notes.")
    }
}

// MARK: - Software components

public struct Components: Sendable {
    public struct MacFUSE: Sendable, Equatable {
        public var installed: String?
        public var loaded: Bool
        /// Installed but waiting for approval in System Settings (and a restart).
        public var staged: Bool
    }
    public struct LTFSInstall: Sendable, Equatable { public var path: String; public var version: String?; public var origin: String }
    public struct ITDT: Sendable, Equatable { public var path: String; public var version: String? }

    public var macFUSE: MacFUSE
    public var ltfs: [LTFSInstall]
    public var itdt: ITDT?

    public static func detect() -> Components {
        let installed = LTFSDriver.macFUSEVersion
        let loaded = run("/usr/bin/kmutil", ["showloaded", "--list-only"], timeout: 20).contains("io.macfuse")
        let staged = FileManager.default.fileExists(atPath: "/Library/StagedExtensions/Library/Filesystems/macfuse.fs") && !loaded
        var ltfs: [LTFSInstall] = []
        for (dir, origin) in [("/usr/local/canister/bin", "Canister"),
                              ("/Library/Frameworks/LTFS.framework/Versions/Current/usr/bin", "LTFS.framework"),
                              ("/opt/homebrew/bin", "Homebrew")] {
            let tool = dir + "/ltfs"
            guard FileManager.default.isExecutableFile(atPath: tool) else { continue }
            // Opening the pane runs nothing that any process of this user could have replaced.
            guard !userCanReplace(tool) else {
                ltfs.append(LTFSInstall(path: tool, version: nil, origin: origin + ", version not read: the folder is writable by this user"))
                continue
            }
            let text = run(tool, ["-V"], timeout: 10)
            let v = text.range(of: #"LTFS version ([0-9.]+[0-9])"#, options: .regularExpression)
            ltfs.append(LTFSInstall(path: tool, version: v.map { String(text[$0]).replacingOccurrences(of: "LTFS version ", with: "") }, origin: origin))
        }
        return Components(macFUSE: MacFUSE(installed: installed, loaded: loaded, staged: staged), ltfs: ltfs, itdt: ITDTTool.locate().map { t in
            ITDT(path: t.path, version: userCanReplace(t.path) ? nil : ITDTTool.version(t))
        })
    }

    /// The file or its folder is writable by the current user (Homebrew, ~/…): another process of
    /// this user could have swapped it, so it is not run just to display a version.
    static func userCanReplace(_ path: String) -> Bool {
        let fm = FileManager.default
        return fm.isWritableFile(atPath: path) || fm.isWritableFile(atPath: (path as NSString).deletingLastPathComponent)
    }

    /// Exit status and combined output (status -1 when it could not start or timed out).
    static func runStatus(_ tool: String, _ args: [String], timeout: TimeInterval) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "") }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return (-1, "timed out") }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func run(_ tool: String, _ args: [String], timeout: TimeInterval) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Latest published versions, from the projects themselves (GitHub releases).
    public struct Latest: Sendable, Equatable {
        public var macFUSE: String?
        public var macFUSEDownload: URL?
        public var ltfsOpenSource: String?
    }

    public static func latest() async -> Latest {
        func tag(_ repo: String) async -> (String?, URL?) {
            guard let u = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return (nil, nil) }
            var r = URLRequest(url: u); r.timeoutInterval = 10
            r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            guard let (d, _) = try? await URLSession.shared.data(for: r),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let t = j["tag_name"] as? String else { return (nil, nil) }
            // Only the release's own installer image, from the project's own download area.
            let dmg = (j["assets"] as? [[String: Any]])?.compactMap { $0["browser_download_url"] as? String }
                .first { $0.hasPrefix("https://github.com/\(repo)/releases/download/") && $0.hasSuffix("/\(t).dmg") }
            return (t, dmg.flatMap(URL.init(string:)))
        }
        let (mf, dmg) = await tag("macfuse/macfuse")
        let (lt, _) = await tag("LinearTapeFileSystem/ltfs")
        return Latest(macFUSE: mf?.replacingOccurrences(of: "macfuse-", with: ""), macFUSEDownload: dmg,
                      ltfsOpenSource: lt?.replacingOccurrences(of: "v", with: "").components(separatedBy: "-").first)
    }
}

// MARK: - IBM Tape Diagnostic Tool (ITDT) — firmware updates

/// Firmware is flashed with IBM's free ITDT (the tool Canister's documentation walks through by hand),
/// driven in its scripting mode: `itdt -f tape0 ucode "<file.fmrz>"`. IBM and Quantum drives; HPE drives
/// need HPE's own tool.
public enum ITDTTool {
    /// Where ITDT is looked for, in order: the installed application first; a copy in the home
    /// folder (writable by any process of this user) only when there is none.
    static func candidates(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        ["/Applications/ITDT/itdt", "/usr/local/bin/itdt", "\(home)/ITDT/itdt", "/opt/homebrew/bin/itdt"]
    }

    public static func locate() -> URL? {
        for p in candidates() where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    public static func version(_ tool: URL) -> String? {
        let text = Components.run(tool.path, ["-version"], timeout: 10)
        return text.range(of: #"Program Version\.*\s*([0-9.]+)"#, options: .regularExpression)
            .map { String(text[$0]).components(separatedBy: CharacterSet(charactersIn: ". ")).filter { !$0.isEmpty && $0.first!.isNumber }.joined(separator: ".") }
    }

    public enum Refusal: Error, CustomStringConvertible, Equatable {
        case noITDT, noFile, wrongFile(String), driveBusy(String), ltoAppRunning(String), notConfirmed(String), hpeDrive
        case noTarget, ambiguousTarget(String)
        public var description: String {
            switch self {
            case .noITDT: return "ITDT is not installed (IBM Tape Diagnostic Tool, free from IBM or Quantum's support site)."
            case .noFile: return "Choose a firmware file (.fmrz)."
            case .wrongFile(let s): return s
            case .driveBusy(let s): return s
            case .ltoAppRunning(let s): return "Quit \(s) first: a firmware update needs the drive to itself."
            case .notConfirmed(let serial): return "Type the serial number of the chosen drive (\(serial)) to confirm."
            case .hpeDrive: return "HPE drives use vendor-locked firmware flashed with HPE L&TT; ITDT cannot update them."
            case .noTarget: return "Choose the drive to update: list the drives with ITDT, then pick it by its serial number."
            case .ambiguousTarget(let s): return s
            }
        }
    }

    /// A drive as ITDT names it, from `itdt scan`: the device name ITDT is given (`-f`), the model,
    /// the firmware and the serial number, which is what tells two identical drives apart.
    public struct Device: Sendable, Equatable, Hashable, Identifiable {
        public var id: String { name }
        public var name: String
        public var model: String
        public var firmware: String
        public var serial: String
        public init(name: String, model: String, firmware: String, serial: String) {
            self.name = name; self.model = model; self.firmware = firmware; self.serial = serial
        }
    }

    /// `itdt scan` lines in the documented form
    /// `#0 /dev/IBMtape0 - [ULT3580-TD8]-[HB81] S/N:10WT036789 H0-B0-T0-L0 (Generic-Device)`.
    /// A line without a device name and a serial number is ignored. (Format from IBM's ITDT guide; not
    /// yet checked against ITDT on macOS — a drive it cannot read simply never becomes a target.)
    public static func parseScan(_ text: String) -> [Device] {
        guard let rx = try? NSRegularExpression(pattern: #"^\s*#\d+\s+(\S+)\s+-\s+\[([^\]]*)\]-\[([^\]]*)\]\s+S/N:\s*([A-Za-z0-9]+)"#) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let l = String(line) as NSString
            guard let g = rx.firstMatch(in: l as String, range: NSRange(location: 0, length: l.length)) else { return nil }
            return Device(name: l.substring(with: g.range(at: 1)), model: l.substring(with: g.range(at: 2)).trimmingCharacters(in: .whitespaces),
                          firmware: l.substring(with: g.range(at: 3)), serial: l.substring(with: g.range(at: 4)))
        }
    }

    /// The drives ITDT sees. It inquires every drive, so it runs only when the operator asks and only
    /// when `busy(processList:)` is empty (no LTFS mount, no Canister).
    public static func scan(tool: URL) -> [Device] {
        let p = Process()
        p.executableURL = tool
        p.currentDirectoryURL = tool.deletingLastPathComponent()
        p.arguments = ["scan"]
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + 120) == .timedOut { p.terminate(); return [] }
        p.waitUntilExit()
        return parseScan(String(decoding: data, as: UTF8.self))
    }

    /// Another program holds a drive (an LTFS mount, Canister): nothing may open any drive, not even to scan.
    public static func busy(processList: String? = nil) -> [Refusal] {
        var r: [Refusal] = []
        if let b = LTFSDriver.busy(drive: "0", processList: processList) {
            r.append(.driveBusy("Drive 0 is mounted by \(b.owner)\(b.tape.map { " (\($0))" } ?? ""). Unmount the tape first."))
        }
        let ps = processList ?? Components.run("/bin/ps", ["-axww", "-o", "command="], timeout: 5)
        for (needle, app) in [("Canister.app/Contents/MacOS/Canister", "Canister"), ("/ltfs ", "an LTFS mount")] where ps.contains(needle) {
            if !r.contains(where: { if case .driveBusy = $0 { return true }; return false }) || app == "Canister" { r.append(.ltoAppRunning(app)) }
        }
        return r
    }

    /// Everything that must be true before flashing. `processList` is for tests.
    /// `target` is the drive the operator picked from `scanned` (ITDT's list): the firmware goes to that
    /// device and nowhere else, and `confirmation` must be its serial number. There is no default device.
    /// `fileSHA256` and `catalog`: when the catalogue knows the published SHA-256 of this drive's firmware, the file must match it.
    public static func preflight(drive hw: TapeHardware, file: URL?, confirmation: String, tool: URL?, processList: String? = nil,
                                 target: Device? = nil, scanned: [Device] = [],
                                 fileSHA256: String? = nil, catalog: FirmwareCatalog? = nil) -> [Refusal] {
        var r: [Refusal] = []
        if tool == nil { r.append(.noITDT) }
        if let file, let want = catalog?.entry(for: hw)?.sha256, !want.isEmpty,
           file.lastPathComponent.caseInsensitiveCompare(catalog?.entry(for: hw)?.file ?? "") == .orderedSame,
           fileSHA256?.lowercased() != want.lowercased() {
            r.append(.wrongFile("\(file.lastPathComponent) does not match the SHA-256 the vendor published for it."))
        }
        if hw.vendor.uppercased().hasPrefix("HP") { r.append(.hpeDrive) }
        if let file {
            let name = file.lastPathComponent.lowercased()
            if !(name.hasSuffix(".fmrz") || name.hasSuffix(".ro")) { r.append(.wrongFile("\(file.lastPathComponent) is not a drive firmware file (.fmrz).")) }
            if let g = hw.generation, name.range(of: #"lto\s*[-_]?\s*(\d{1,2})"#, options: .regularExpression) != nil,
               !name.contains("lto\(g)") && !name.contains("lto-\(g)") && !name.contains("lto_\(g)") {
                r.append(.wrongFile("\(file.lastPathComponent) is not for an LTO-\(g) drive."))
            }
            if name.contains("fc") && !name.contains("sas") { r.append(.wrongFile("\(file.lastPathComponent) looks like a Fibre Channel firmware; Thunderbolt/SAS drives take the SAS file.")) }
            if !FileManager.default.fileExists(atPath: file.path) { r.append(.noFile) }
        } else { r.append(.noFile) }
        r += busy(processList: processList)
        guard let t = target else { r.append(.noTarget); return r }
        let serial = t.serial.trimmingCharacters(in: .whitespaces)
        let sameSerial = scanned.filter { $0.serial.caseInsensitiveCompare(serial) == .orderedSame }
        if serial.isEmpty || sameSerial.count != 1 || sameSerial.first?.name != t.name {
            r.append(.ambiguousTarget("ITDT does not list \(t.name) with serial \(serial.isEmpty ? "?" : serial) exactly once: list the drives again."))
        } else if scanned.filter({ $0.name == t.name }).count != 1 {
            r.append(.ambiguousTarget("ITDT lists the device name \(t.name) more than once: list the drives again."))
        }
        let norm = { (s: String) in s.uppercased().filter { $0.isLetter || $0.isNumber } }
        if !norm(t.model).contains(norm(hw.model)) && !norm(hw.model).contains(norm(t.model)) {
            r.append(.ambiguousTarget("\(t.name) is a \(t.model), not the \(hw.model) this update is for."))
        }
        if confirmation.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(serial) != .orderedSame || serial.isEmpty {
            r.append(.notConfirmed(serial))
        }
        return r
    }

    public struct UpdateResult: Sendable { public var passed: Bool; public var output: String }

    /// Flash `file` onto `device` (ITDT's name for the drive the operator picked; there is no default).
    /// Runs from ITDT's folder (it reads its configuration from there). Never call without `preflight` returning nothing.
    public static func updateFirmware(tool: URL, device: String, file: URL, timeout: TimeInterval = 1800,
                                      onLine: @escaping (String) -> Void = { _ in }) -> UpdateResult {
        let p = Process()
        p.executableURL = tool
        p.currentDirectoryURL = tool.deletingLastPathComponent()
        p.arguments = ["-f", device, "ucode", file.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        var text = ""
        let lock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            let s = String(decoding: d, as: UTF8.self)
            lock.lock(); text += s; lock.unlock()
            s.split(separator: "\n").forEach { onLine(String($0)) }
        }
        guard (try? p.run()) != nil else { return UpdateResult(passed: false, output: "ITDT could not be started.") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        let timedOut = p.isRunning
        // A firmware load is never killed half-way by us; report and let the operator decide.
        p.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); let all = text; lock.unlock()
        let passed = p.terminationStatus == 0 && !all.uppercased().contains("FAILED") && !timedOut
        return UpdateResult(passed: passed, output: all + (timedOut ? "\n(ran longer than expected)" : ""))
    }
}

// MARK: - macFUSE download (checksum, signature, quarantine)

public enum MacFUSEInstaller {
    /// macFUSE is signed by its author, Benjamin Fleischer: Developer ID team 3T5GSNBU6W
    /// (read with `codesign -dv` and accepted by `spctl` on macfuse-5.5.0.dmg, 2026-12-01).
    public static let teamID = "3T5GSNBU6W"
    /// Where macFUSE's own releases live; nothing else is downloaded.
    public static let releasePrefix = "https://github.com/macfuse/macfuse/releases/download/"

    public enum Signature: Sendable, Equatable {
        /// Developer ID signature of macFUSE's team, accepted by Gatekeeper. Nothing else is kept or opened.
        case verified(team: String)
    }

    public struct Downloaded: Sendable {
        public var dmg: URL
        public var sha256: String
        public var signature: Signature
        public var summary: String {
            switch signature {
            case .verified(let t):
                return "\(dmg.lastPathComponent): checksum matches, signed by macFUSE's developer (team \(t)) and accepted by Gatekeeper"
            }
        }
    }

    /// Download the official release disk image, check it against the `.sha256` published with it
    /// and its signature against macFUSE's team, and keep it quarantined so Gatekeeper assesses it
    /// again when it is opened. Opening the installer, approving the extension and restarting stay
    /// with the operator. A file that fails a check — an unsigned one included — is deleted, never opened.
    public static func download(dmg: URL, to folder: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]) async throws -> Downloaded {
        let name = dmg.lastPathComponent
        guard dmg.isFileURL || dmg.absoluteString.hasPrefix(releasePrefix), name.hasSuffix(".dmg"), !name.contains("/") else {
            throw TapeError("\(dmg.absoluteString) is not a macFUSE release disk image.")
        }
        let sumsURL = dmg.deletingLastPathComponent().appendingPathComponent(name.replacingOccurrences(of: ".dmg", with: ".sha256"))
        let (sums, _) = try await URLSession.shared.data(from: sumsURL)
        guard let expected = String(decoding: sums, as: UTF8.self).split(separator: "\n")
            .first(where: { $0.hasSuffix(name) })?.split(separator: " ").first.map(String.init) else {
            throw TapeError("No checksum published for \(name).")
        }
        let (tmp, _) = try await URLSession.shared.download(from: dmg)
        let digest = try sha256(of: tmp)
        guard digest == expected.lowercased() else {
            try? FileManager.default.removeItem(at: tmp)
            throw TapeError("\(name) does not match its published SHA-256; it was not kept.")
        }
        let dest = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        // A URLSession download carries no quarantine, so Gatekeeper would not look at it: add it back.
        try quarantine(dest, from: dmg)
        do {
            return Downloaded(dmg: dest, sha256: digest, signature: try checkSignature(dest))
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }

    /// Mark `url` as downloaded from the internet (what a browser does).
    static func quarantine(_ url: URL, from origin: URL) throws {
        var u = url
        var v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                  kLSQuarantineAgentNameKey as String: "AlphaReplica",
                                  kLSQuarantineDataURLKey as String: origin.absoluteString]
        try u.setResourceValues(v)
    }

    /// `.verified` when the image is signed by macFUSE's team and Gatekeeper accepts it. Throws
    /// otherwise: no signature, an invalid one, another team, or a Gatekeeper refusal.
    public static func checkSignature(_ url: URL, expectedTeam: String = teamID) throws -> Signature {
        let verify = Components.runStatus("/usr/bin/codesign", ["--verify", "--strict", "--verbose=2", url.path], timeout: 60)
        if verify.status != 0 {
            if verify.output.contains("not signed at all") {
                throw TapeError("\(url.lastPathComponent) carries no signature from macFUSE's developer (team \(expectedTeam)); it was not kept and not opened.")
            }
            throw TapeError("\(url.lastPathComponent): its signature is not valid (\(verify.output.trimmingCharacters(in: .whitespacesAndNewlines))); it was not kept.")
        }
        let display = Components.runStatus("/usr/bin/codesign", ["-dv", "--verbose=2", url.path], timeout: 60).output
        guard let team = teamID(fromCodesignDisplay: display) else {
            throw TapeError("\(url.lastPathComponent) is signed without a team identifier; it was not kept.")
        }
        guard team == expectedTeam else {
            throw TapeError("\(url.lastPathComponent) is signed by team \(team), not by macFUSE's developer (\(expectedTeam)); it was not kept.")
        }
        let gk = Components.runStatus("/usr/sbin/spctl", ["--assess", "--type", "open", "--context", "context:primary-signature", "-v", url.path], timeout: 60)
        guard gk.status == 0 else {
            throw TapeError("Gatekeeper refuses \(url.lastPathComponent): \(gk.output.trimmingCharacters(in: .whitespacesAndNewlines)); it was not kept.")
        }
        return .verified(team: team)
    }

    /// "TeamIdentifier=3T5GSNBU6W" from `codesign -dv` (nil when absent or "not set").
    public static func teamID(fromCodesignDisplay text: String) -> String? {
        for line in text.split(separator: "\n") where line.hasPrefix("TeamIdentifier=") {
            let v = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
            return v.isEmpty || v == "not set" ? nil : v
        }
        return nil
    }

    public static func sha256(of url: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        p.arguments = ["-a", "256", url.path]
        let out = Pipe(); p.standardOutput = out
        try p.run(); p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
    }
}
