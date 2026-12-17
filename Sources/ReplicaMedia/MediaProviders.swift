import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Something that can describe a clip and give a still of it.
///
/// RAW formats need vendor SDKs that are proprietary and may not be linked into a GPL
/// program. So AlphaReplica never links them: it talks to *separate programs* — the
/// vendors' own free command-line tools (REDline, ARRI Reference Tool) or plugins built
/// against an SDK and installed by the user (see docs/plugins.md). Everything crosses a
/// process boundary as files and JSON.
public protocol MediaProvider: Sendable {
    var id: String { get }
    var name: String { get }
    var extensions: Set<String> { get }
    var isAvailable: Bool { get }
    /// Metadata only; nil when the provider cannot read the file.
    func probe(_ url: URL) -> ClipInfo?
    /// A JPEG of the frame at `seconds`, longest edge `maxEdge`.
    func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data?
    /// Why no still came, in words for the report (the tool's own message), when the provider can tell.
    func whyNoStill(_ url: URL, info: ClipInfo) -> String?
}

public extension MediaProvider {
    func whyNoStill(_ url: URL, info: ClipInfo) -> String? { nil }
}

public enum MediaProviders {
    /// Where users drop plugins: <folder>/<plugin>/plugin.json + executable.
    public static var pluginFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica/Plugins", isDirectory: true)
    }

    /// Order matters: installed plugins first, then vendor tools, ffmpeg, AVFoundation.
    nonisolated(unsafe) public static var all: [MediaProvider] = loadDefault()

    public static func loadDefault() -> [MediaProvider] {
        ExternalPlugin.discover(in: pluginFolder) + [REDlineProvider(), ARRIReferenceToolProvider(), SonyRAWViewerProvider()]
    }

    public static func reload() { all = loadDefault() }

    public static func providers(for ext: String) -> [MediaProvider] {
        all.filter { $0.isAvailable && $0.extensions.contains(ext.lowercased()) }
    }

    /// What to install to get pictures for an extension nobody handles.
    public static func hint(for ext: String) -> String? {
        switch ext.lowercased() {
        case "r3d": return "R3D: install REDCINE-X PRO (it provides REDline); see RAW tools in AlphaReplica"
        case "braw": return "BRAW: install the Blackmagic RAW plugin (Plugins/braw); see RAW tools in AlphaReplica"
        case "ari", "arx": return "ARRIRAW: install ARRI Reference Tool CMD; see RAW tools in AlphaReplica"
        case "crm": return "Cinema RAW Light: needs a Canon SDK plugin"
        case "dng": return "CinemaDNG: needs a DNG plugin"
        default: return nil
        }
    }

    /// The same, for a format known by its codec inside a common container (X-OCN in MXF).
    public static func hint(forCodec codec: String?) -> String? {
        guard let c = codec?.lowercased() else { return nil }
        if c.hasPrefix("x-ocn") { return "X-OCN: install Sony RAW Viewer (free from Sony); see RAW tools in AlphaReplica" }
        return nil
    }
}

// MARK: - Shared helpers

enum Tool {
    /// Where command-line tools are looked for. Fixed folders only, never $PATH: what runs on
    /// the operator's clips must not depend on the environment a process was started with.
    static let searchDirs = ["/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin"]

    static func locate(_ names: [String], extraDirs: [String] = []) -> URL? {
        for d in extraDirs + searchDirs { for n in names {
            let u = URL(fileURLWithPath: d).appendingPathComponent(n)
            if FileManager.default.isExecutableFile(atPath: u.path) { return u }
        } }
        return nil
    }

    /// Where tools run: some write a log into their current folder (art-cmd writes art.log), which
    /// must never be the app's folder, the user's repository or a card.
    static var workingFolder: URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("AlphaReplica-tools", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Run and return (status, stdout+stderr). Never throws; a tool that hangs is killed.
    static func run(_ tool: URL, _ args: [String], timeout: TimeInterval = 60) -> (Int32, Data) {
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        p.currentDirectoryURL = workingFolder
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (-1, Data()) }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return (-2, Data()) }
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    static func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("replica-media-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Any image file → JPEG with the longest edge at most `maxEdge`.
    static func jpeg(fromImageAt url: URL, maxEdge: Int) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                     kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                                                                     kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return ClipAnalyzer.jpeg(img)
    }

    static func firstImage(in dir: URL) -> URL? {
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        while let u = e?.nextObject() as? URL {
            if ["jpg", "jpeg", "tif", "tiff", "png", "dpx", "exr"].contains(u.pathExtension.lowercased()) { return u }
        }
        return nil
    }

    /// "Key: value" lines (tool logs often prefix lines with "[timestamp]<thread>").
    static func keyValues(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            var line = Substring(raw)
            while line.hasPrefix("["), let close = line.firstIndex(of: "]") { line = line[line.index(after: close)...] }
            if line.hasPrefix("<"), let close = line.firstIndex(of: ">") { line = line[line.index(after: close)...] }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && k.count < 60 && !v.isEmpty && out[k] == nil { out[k] = v }
        }
        return out
    }

    /// First header+row pair of a CSV, as a dictionary. The separator is a comma or, as art-cmd 1.1 writes
    /// it, a semicolon: whichever the header holds more of.
    static func csvFirstRow(_ text: String) -> [String: String] {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2 else { return [:] }
        let separator: Character = lines[0].filter { $0 == ";" }.count > lines[0].filter { $0 == "," }.count ? ";" : ","
        let h = splitCSV(lines[0], separator: separator), v = splitCSV(lines[1], separator: separator)
        guard h.count >= 2 else { return [:] }
        var out: [String: String] = [:]
        for (i, k) in h.enumerated() where i < v.count { out[k.trimmingCharacters(in: .whitespaces)] = v[i].trimmingCharacters(in: .whitespaces) }
        return out
    }

    static func splitCSV(_ line: String, separator: Character = ",") -> [String] {
        var out: [String] = [], cur = "", quoted = false
        for ch in line {
            if ch == "\"" { quoted.toggle() } else if ch == separator && !quoted { out.append(cur); cur = "" } else { cur.append(ch) }
        }
        out.append(cur)
        return out
    }

    static func pick(_ d: [String: String], _ keys: [String]) -> String? {
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let table = d.map { (norm($0.key), $0.value) }
        for k in keys.map(norm) { if let hit = table.first(where: { $0.0 == k }) { return hit.1 } }
        for k in keys.map(norm) { if let hit = table.first(where: { $0.0.contains(k) }) { return hit.1 } }
        return nil
    }

    static func number(_ s: String?) -> Double? {
        guard let s else { return nil }
        let t = s.split(whereSeparator: { !($0.isNumber || $0 == "." || $0 == "/") }).first.map(String.init) ?? ""
        if t.contains("/") { let p = t.split(separator: "/").compactMap { Double($0) }; return p.count == 2 && p[1] > 0 ? p[0] / p[1] : nil }
        return Double(t)
    }

    /// Camera metadata worth printing, from whatever keys a tool uses.
    static func cameraFields(_ d: [String: String]) -> [String: String] {
        var c: [String: String] = [:]
        if let v = pick(d, ["Camera Model", "Camera Type", "Camera"]) { c["camera"] = v }
        if let v = pick(d, ["Exposure Index", "ISO", "EI", "Exposure Index ASA"]) { c["iso"] = v }
        if let v = pick(d, ["White Balance", "Kelvin", "Color Temperature", "Colour Temperature", "CCT"]) { c["wb"] = v }
        if let v = pick(d, ["Tint"]) { c["tint"] = v }
        if let v = pick(d, ["Lens Model", "Lens Type", "Lens"]) { c["lens"] = v }
        if let v = pick(d, ["Focal Length"]) { c["focal"] = v }
        if let v = pick(d, ["Shutter Angle", "Shutter (deg)", "Shutter"]) { c["shutter"] = v }
        if let v = pick(d, ["Sensor Fps", "Sensor Frame Rate", "Record FPS"]) { c["sensorFps"] = v }
        return c
    }
}

// MARK: - External plugins (plugin.json + executable)

/// A plugin is a folder with `plugin.json`:
/// `{"id":"braw","name":"Blackmagic RAW","extensions":["braw"],"executable":"braw-replica","protocol":1}`
/// and an executable answering:
///   `<exe> probe <file>`                                → JSON ClipInfo fields on stdout (+ "camera": {…})
///   `<exe> still <file> --seconds S --max N --out F`   → writes a JPEG (or PNG/TIFF) at F, exit 0
public struct ExternalPlugin: MediaProvider {
    public let id: String
    public let name: String
    public let extensions: Set<String>
    public let executable: URL
    public var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    struct Manifest: Decodable { var id: String; var name: String; var extensions: [String]; var executable: String; var `protocol`: Int? }

    public static func discover(in folder: URL) -> [ExternalPlugin] { scan(folder).plugins }

    /// Plugins in `folder`, and the folders refused with the reason (shown in the app).
    /// A plugin's executable is a plain file name inside its own folder: a regular file, not a
    /// link, not writable by other users. "../../x", "/usr/bin/x" or a link out are refused.
    public static func scan(_ folder: URL) -> (plugins: [ExternalPlugin], refused: [(folder: String, why: String)]) {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var plugins: [ExternalPlugin] = [], refused: [(String, String)] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent("plugin.json")),
                  let m = try? JSONDecoder().decode(Manifest.self, from: d), (m.protocol ?? 1) == 1 else { continue }
            switch executable(named: m.executable, in: dir) {
            case .success(let exe):
                plugins.append(ExternalPlugin(id: m.id, name: m.name, extensions: Set(m.extensions.map { $0.lowercased() }), executable: exe))
            case .failure(let why):
                refused.append((dir.lastPathComponent, why.description))
            }
        }
        return (plugins, refused)
    }

    struct Refusal: Error, CustomStringConvertible { let description: String }

    static func executable(named name: String, in dir: URL) -> Result<URL, Refusal> {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != "..", !name.hasPrefix("."),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .failure(Refusal(description: "its executable “\(name)” is not a plain file name in the plugin's folder"))
        }
        let u = dir.appendingPathComponent(name)
        var st = stat()
        guard lstat(u.path, &st) == 0 else { return .failure(Refusal(description: "\(name) is missing")) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .failure(Refusal(description: "\(name) is a link or not a regular file")) }
        guard st.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return .failure(Refusal(description: "\(name) can be changed by other users")) }
        let base = dir.resolvingSymlinksInPath().path
        guard u.resolvingSymlinksInPath().path.hasPrefix(base + "/") else { return .failure(Refusal(description: "\(name) is outside the plugin's folder")) }
        return .success(u)
    }

    public func probe(_ url: URL) -> ClipInfo? {
        let (rc, out) = Tool.run(executable, ["probe", url.path], timeout: 60)
        guard rc == 0, let j = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else { return nil }
        var i = ClipInfo(path: url.lastPathComponent, size: 0)
        i.codec = j["codec"] as? String
        i.width = j["width"] as? Int
        i.height = j["height"] as? Int
        i.fps = (j["fps"] as? NSNumber)?.doubleValue
        i.duration = (j["duration"] as? NSNumber)?.doubleValue
            ?? (j["frames"] as? NSNumber).flatMap { f in i.fps.map { f.doubleValue / $0 } }
        i.timecode = j["timecode"] as? String
        i.audioChannels = j["audioChannels"] as? Int
        i.camera = (j["camera"] as? [String: Any])?.compactMapValues { "\($0)" } ?? [:]
        return i
    }

    public func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data? {
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("still.jpg")
        let (rc, _) = Tool.run(executable, ["still", url.path, "--seconds", String(format: "%.3f", seconds), "--max", "\(maxEdge)", "--out", out.path], timeout: 120)
        guard rc == 0 else { return nil }
        return Tool.jpeg(fromImageAt: Tool.firstImage(in: dir) ?? out, maxEdge: maxEdge)
    }
}

// MARK: - RED: REDline (REDCINE-X PRO), free from RED

/// R3D through RED's own command-line tool. `--printMeta 1` gives "Key: value" lines;
/// `--format 3` renders JPEG; `--useMeta` applies the look recorded in camera.
/// Key names are matched loosely; verify against a real R3D before relying on them.
public struct REDlineProvider: MediaProvider {
    public let id = "redline"
    public let name = "REDline"
    public let extensions: Set<String> = ["r3d"]
    public var tool: URL? = Tool.locate(["REDline"], extraDirs: ["/Applications/REDCINE-X Professional/REDCINE-X PRO.app/Contents/MacOS"])
    public var isAvailable: Bool { tool != nil }
    public init() {}
    public init(tool: URL?) { self.tool = tool }

    public func probe(_ url: URL) -> ClipInfo? {
        guard let tool else { return nil }
        let (rc, out) = Tool.run(tool, ["--i", url.path, "--printMeta", "1"], timeout: 60)
        let kv = Tool.keyValues(String(decoding: out, as: UTF8.self))
        guard rc == 0, Tool.pick(kv, ["Frame Width", "Width"]) != nil else { return nil }
        var i = ClipInfo(path: url.lastPathComponent, size: 0)
        i.codec = "REDCODE RAW"
        i.width = Tool.number(Tool.pick(kv, ["Frame Width", "Width"])).map { Int($0) }
        i.height = Tool.number(Tool.pick(kv, ["Frame Height", "Height"])).map { Int($0) }
        i.fps = Tool.number(Tool.pick(kv, ["Record FPS", "FPS", "Frame Rate", "Timebase"]))
        let frames = Tool.number(Tool.pick(kv, ["Total Frames", "Frame Count", "Frames"]))
        if let f = frames, let r = i.fps, r > 0 { i.duration = f / r }
        i.timecode = Tool.pick(kv, ["Abs TC", "Absolute Timecode", "Start Absolute Timecode", "Timecode", "Edge TC"])
        i.audioChannels = Tool.number(Tool.pick(kv, ["Audio Channels"])).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        i.camera = Tool.cameraFields(kv)
        return i
    }

    public func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data? {
        guard let tool else { return nil }
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let frame = Int((seconds * (info.fps ?? 24)).rounded(.down))
        let (_, _) = Tool.run(tool, ["--i", url.path, "--format", "3", "--start", "\(frame)", "--frameCount", "1", "--res", "4",
                                     "--resizeX", "\(maxEdge)", "--fit", "1", "--useMeta", "--outDir", dir.path, "--o", "still"], timeout: 120)
        return Tool.firstImage(in: dir).flatMap { Tool.jpeg(fromImageAt: $0, maxEdge: maxEdge) }
    }
}

// MARK: - ARRI: ARRI Reference Tool CMD (art-cmd), free from ARRI

/// MXF/ARRIRAW, MXF/HDE, ARRICORE and legacy .ari/.arx through ARRI's own tool
/// (syntax from the ART CMD 1.1 user manual):
///   metadata: `art-cmd export --input <clip> --duration 1 --output meta.csv`
///   still:    `art-cmd process --input <clip> --start N --duration 1 --target-colorspace Rec.709/D65/BT.1886
///              --output-width W --output dir/%07d.tif`
/// ffprobe still supplies duration, rate and timecode of MXF clips; this adds camera metadata and pictures.
public struct ARRIReferenceToolProvider: MediaProvider {
    public let id = "art-cmd"
    public let name = "ARRI Reference Tool"
    public let extensions: Set<String> = ["mxf", "ari", "arx"]
    /// The copy installed through Settings › RAW tools first (its ARRI signature was checked), then the usual places.
    public var tool: URL? = MediaTools.installedExecutable(MediaTools.arri)
        ?? Tool.locate(["art-cmd"], extraDirs: ["/Applications/art-cmd/bin", "/Applications/art-cmd", "/Applications/ARRI Reference Tool CMD/bin",
                                                "/Applications/ARRI Reference Tool CMD", "/usr/local/art-cmd/bin"])
    public var isAvailable: Bool { tool != nil }
    public init() {}
    public init(tool: URL?) { self.tool = tool }

    /// Only ARRI clips: new-style names carry a codec letter (a ARRIRAW, h HDE, c ARRICORE), old ones the ARRI pattern.
    public static func isARRIClip(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        if ["ari", "arx"].contains(url.pathExtension.lowercased()) { return true }
        return n.range(of: #"^[a-z][a-z_]\d{4}c\d{3}_\d{6}_\d{6}_[ahc][0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil
            || n.range(of: #"^[a-z]\d{3}c\d{3}_\d{6}_[0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil
    }

    /// Every metadata column art-cmd exports for the clip's first frame, and the end of its log when it fails.
    ///
    /// The whole clip is exported (metadata only: a fraction of a second for a clip of a few hundred
    /// frames), because only then does `clipInfo/clipDuration` give its length: with `--duration 1` it
    /// says 1. One row per frame; only the header and the first row are read.
    public func exportedColumns(_ url: URL) -> (columns: [String: String], log: String) {
        guard let tool else { return ([:], "art-cmd is not installed") }
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appendingPathComponent("meta.csv")
        let (rc, out) = Tool.run(tool, ["export", "--input", url.path, "--output", csv.path], timeout: 300)
        guard rc == 0, let h = FileHandle(forReadingAtPath: csv.path) else { return ([:], MediaTools.lastLine(out)) }
        defer { try? h.close() }
        // The header and the first rows (a few KB each): never the whole file, one row per frame.
        let head = String(decoding: (try? h.read(upToCount: 1 << 20)) ?? Data(), as: UTF8.self)
        let columns = Tool.csvFirstRow(head)
        return (columns, columns.isEmpty ? MediaTools.lastLine(out) : "")
    }

    /// What art-cmd exports, under the names it gives (1.1: `cameraDevice/cameraModel`…) or under the
    /// older spaced names ("Camera Model"…).
    static func info(from d: [String: String], name: String) -> ClipInfo {
        var i = ClipInfo(path: name, size: 0)
        let n = name.lowercased()
        i.codec = n.range(of: #"_h[0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil ? "ARRIRAW HDE"
                : n.range(of: #"_c[0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil ? "ARRICORE" : "ARRIRAW"
        i.width = Tool.number(Tool.pick(d, ["imageSize/storedSize/width", "Image Width", "Active Image Width"])).map { Int($0) }
        i.height = Tool.number(Tool.pick(d, ["imageSize/storedSize/height", "Image Height", "Active Image Height"])).map { Int($0) }
        i.fps = Tool.number(Tool.pick(d, ["projectRate/timebase", "Project Fps", "Project Frame Rate", "Frame Rate"]))
        if let frames = Tool.number(d["clipInfo/clipDuration"]), frames > 1, let fps = i.fps, fps > 0 { i.duration = frames / fps }
        i.timecode = Tool.pick(d, ["timecode", "Master TC", "Timecode", "Start TC"])
        var c: [String: String] = [:]
        if let v = d["cameraDevice/cameraModel"] { c["camera"] = v }
        if let v = d["sensorState/exposureIndex"] { c["iso"] = v }
        if let v = d["whiteBalance/colorTemperature"] { c["wb"] = v }
        if let v = d["whiteBalance/whiteBalanceTint"], let t = Double(v), t != 0 { c["tint"] = v }
        if let v = d["lensDevice/lensModel"], !v.isEmpty { c["lens"] = v }
        // ARRI's lens data counts focal length in thousandths of a millimetre.
        if let v = Tool.number(d["lensState/lensFocalLength"]), v > 0 { c["focal"] = String(format: "%.0f mm", v / 1000) }
        if let v = d["sensorState/exposureTime"], !v.isEmpty { c["shutter"] = v + " s" }
        if let v = d["sensorState/sensorSampleRate"], let f = Tool.number(v) { c["sensorFps"] = f == f.rounded() ? String(Int(f)) : String(format: "%.3f", f) }
        i.camera = c.isEmpty ? Tool.cameraFields(d) : c
        return i
    }

    public func probe(_ url: URL) -> ClipInfo? {
        guard tool != nil, Self.isARRIClip(url) else { return nil }
        let d = exportedColumns(url).columns
        guard !d.isEmpty else { return nil }
        return Self.info(from: d, name: url.lastPathComponent)
    }

    public func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data? {
        guard let tool, Self.isARRIClip(url) else { return nil }
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let frame = Int((seconds * (info.fps ?? 24)).rounded(.down))
        let args = ["process", "--input", url.path, "--start", "\(frame)", "--duration", "1", "--target-colorspace", "Rec.709/D65/BT.1886",
                    "--output", dir.appendingPathComponent("%07d.tif").path]
        // A small width first; art-cmd refuses one below what the clip renders to, then the full frame is scaled here.
        _ = Tool.run(tool, args + ["--output-width", "\(maxEdge)"], timeout: 180)
        if Tool.firstImage(in: dir) == nil { _ = Tool.run(tool, args, timeout: 300) }
        return Tool.firstImage(in: dir).flatMap { Tool.jpeg(fromImageAt: $0, maxEdge: maxEdge) }
    }
}
