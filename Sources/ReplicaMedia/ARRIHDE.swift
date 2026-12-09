import Foundation

/// ARRI's ARRIRAW HDE Transcoder CLI (`arrirawhde`), installed by the user — free from ARRI,
/// never bundled (its EULA grants no redistribution). From the Quick Guide 1.6.4:
///
///   arrirawhde [options] -i <input.mxf | input_folder | job.json> -o <output.mxf | output_folder>
///     -c <list>-<type>  hash list: m2 = ASC MHL v2 with md5, sha1, sha256, c4, xxh64, xxh3, xxh128
///     -r <file>         JSON report
///     -v                verbose
///
/// Input: "new style" MXF/ARRIRAW (RDD 54/55) from ALEXA 35, 35 Xtreme, 265. Lossless, ~40 %
/// smaller; the codec letter in the clip name changes from `a` to `h`; other files are copied.
/// Every encode writes a new MXF Instance UID, so encode once and copy the result.
public enum ARRIHDE {
    /// Tests point this at a stand-in; nil uses the installed tool.
    nonisolated(unsafe) public static var override: URL?
    public static var tool: URL? { override ?? Tool.locate(["arrirawhde"]) }

    /// New-style ARRIRAW clip names carry the codec letter `a`: A_0001C001_240504_104800_a12NR.mxf
    /// (two-character camera index: `A_` or `DW`).
    public static func isNewStyleARRIRAW(_ name: String) -> Bool {
        name.lowercased().range(of: #"^[a-z][a-z_]\d{4}c\d{3}_\d{6}_\d{6}_a[0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil
    }

    public struct Result: Sendable {
        public var ok: Bool
        public var exitCode: Int32
        public var output: String
        public var report: URL
        /// macOS refused to start a downloaded tool (quarantine).
        public var blockedByGatekeeper: Bool
    }

    /// Encode everything under `input` (a sealed copy of a card) into `output`, hashing with ASC MHL v2.
    public static func encode(input: URL, output: URL, algorithm: String = "xxh128", timeout: TimeInterval = 24 * 3600,
                              tool: URL? = ARRIHDE.tool, onLine: @escaping (String) -> Void = { _ in }) -> Result {
        let report = output.deletingLastPathComponent().appendingPathComponent(output.lastPathComponent + "_report.json")
        guard let tool else {
            return Result(ok: false, exitCode: -1, output: "arrirawhde is not installed (copy it to /usr/local/bin)", report: report, blockedByGatekeeper: false)
        }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = tool
        p.arguments = ["-v", "-c", "m2-\(algorithm)", "-r", report.path, "-i", input.path, "-o", output.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var text = ""
        let lock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            let s = String(decoding: d, as: UTF8.self)
            lock.lock(); text += s; lock.unlock()
            for line in s.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty { onLine(String(line)) }
        }
        do { try p.run() } catch {
            return Result(ok: false, exitCode: -1, output: "\(error)", report: report, blockedByGatekeeper: isQuarantined(tool))
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); let all = text; lock.unlock()
        // A quarantined binary is killed by the system before printing anything (SIGKILL → status 9).
        let blocked = (p.terminationReason == .uncaughtSignal && p.terminationStatus == 9 && all.isEmpty) || (all.isEmpty && isQuarantined(tool) && p.terminationStatus != 0)
        return Result(ok: p.terminationStatus == 0 && p.terminationReason == .exit, exitCode: p.terminationStatus, output: all,
                      report: report, blockedByGatekeeper: blocked)
    }

    public static func isQuarantined(_ url: URL) -> Bool { getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 }
}
