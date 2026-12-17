import Foundation
import CoreGraphics

// MARK: - The XML a Sony camera writes beside each clip

/// Sony cameras (VENICE, BURANO, FX9, FX6, FX3, F55…) write `<clip>M01.XML` beside every clip
/// (XDROOT/Clip on VENICE cards, PRIVATE/M4ROOT/CLIP on FX cards): the codec, the start timecode and
/// the camera settings (ISO, white balance, shutter, lens). AlphaReplica reads it for every Sony clip,
/// with or without Sony's software. A copy that kept only the clips (no XML) gives none of this.
public enum SonyClipXML {
    /// Camera model codes as written in CameraAttributes ("MPC-3628 0003077 Version1.03").
    static let models = ["MPC-3610": "VENICE", "MPC-3626": "VENICE 2", "MPC-3628": "VENICE 2", "MPC-2610": "BURANO"]

    /// `<name>M01.XML` (or .xml) in the clip's folder.
    public static func sidecar(for clip: URL) -> URL? {
        let base = clip.deletingPathExtension().lastPathComponent
        let dir = clip.deletingLastPathComponent()
        return ["M01.XML", "M01.xml"].map { dir.appendingPathComponent(base + $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// What the XML beside `clip` says, or nil without one.
    public static func info(for clip: URL) -> ClipInfo? {
        guard let xml = sidecar(for: clip),
              let size = (try? FileManager.default.attributesOfItem(atPath: xml.path)[.size] as? NSNumber)?.intValue,
              size < 1 << 20, let data = try? Data(contentsOf: xml) else { return nil }
        return parse(data, clipName: clip.lastPathComponent)
    }

    /// The fields of a NonRealTimeMeta document.
    public static func parse(_ data: Data, clipName: String = "") -> ClipInfo? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.isSony else { return nil }
        let a = reader.attributes, items = reader.items
        var i = ClipInfo(path: clipName, size: 0)
        if let c = a["VideoFrame.videoCodec"] { i.codec = codecName(c) }
        i.width = a["VideoLayout.pixel"].flatMap { Int($0) }
        i.height = a["VideoLayout.numOfVerticalLine"].flatMap { Int($0) }
        i.fps = rate(a["VideoFrame.formatFps"]) ?? a["LtcChangeTable.tcFps"].flatMap(Double.init)
        if let frames = a["Duration.value"].flatMap(Double.init), let fps = i.fps, fps > 0 { i.duration = frames / fps }
        if let ltc = reader.firstLtc { i.timecode = timecode(ltc) }
        i.audioChannels = a["AudioFormat.numOfChannel"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }

        var cam: [String: String] = [:]
        let attributes = items["CameraAttributes"]?.split(separator: " ").map(String.init) ?? []
        if let model = a["Device.modelName"], !model.isEmpty {
            cam["camera"] = model
        } else if let code = attributes.first {
            cam["camera"] = models[code] ?? code
        }
        if let serial = a["Device.serialNo"] ?? (attributes.count > 1 ? attributes[1] : nil), !serial.isEmpty { cam["serial"] = serial }
        if let v = items["ISOSensitivity"] ?? items["ExposureIndexOfPhotoMeter"] { cam["iso"] = v }
        if let v = items["WhiteBalance"] { cam["wb"] = v }
        if let v = items["TintCorrection"] { cam["tint"] = trimNumber(v) }
        if let v = a["Lens.modelName"], !v.isEmpty { cam["lens"] = v }
        if let v = items["LensZoomActualFocalLength"] { cam["focal"] = trimNumber(v) }
        if let v = items["ShutterSpeed_Angle"] {
            cam["shutter"] = trimNumber(v.replacingOccurrences(of: "deg", with: "")) + "°"
        } else if let v = items["ShutterSpeed_Time"] {
            cam["shutter"] = v
        }
        if let v = items["IrisTNumber"] { cam["tstop"] = "T" + trimNumber(v) } else if let v = items["IrisFNumber"] { cam["fstop"] = "f/" + trimNumber(v) }
        if let v = items["NeutralDensityFilterWheelSetting"], let n = Int(v) { cam["nd"] = n <= 1 ? "clear" : "1/\(n)" }
        if let v = rate(a["VideoFrame.captureFps"]) { cam["sensorFps"] = trimNumber(String(format: "%.3f", v)) }
        if let g = items["CaptureGammaEquation"] {
            cam["gamma"] = [items["CaptureColorPrimaries"], g].compactMap { $0 }.map(colourName).joined(separator: " / ")
        }
        i.camera = cam
        i.source = "Sony XML"
        return i
    }

    /// "F55_X-OCN_LT_8192_4320" → "X-OCN LT", "ProRes4444_4096_2160" → "ProRes 4444",
    /// "AVC_3840_2160_HP@L51" → "AVC HP@L51" (XAVC): the resolution is reported on its own.
    static func codecName(_ raw: String) -> String {
        var parts = raw.split(separator: "_").map(String.init).filter { Int($0) == nil }
        if let x = parts.firstIndex(of: "X-OCN") { parts = Array(parts[x...]) }
        var s = parts.joined(separator: " ")
        if s.hasPrefix("ProRes"), !s.hasPrefix("ProRes ") { s = "ProRes " + s.dropFirst(6) }
        return s.isEmpty ? raw : s
    }

    /// Sony's colour names as people write them: "s-gamut3-cine" → "S-Gamut3.Cine", "s-log3-cine" → "S-Log3".
    static func colourName(_ raw: String) -> String {
        let known = ["s-gamut3-cine": "S-Gamut3.Cine", "s-gamut3": "S-Gamut3", "s-gamut": "S-Gamut",
                     "s-log3-cine": "S-Log3", "s-log3": "S-Log3", "s-log2": "S-Log2", "s-log": "S-Log",
                     "rec709": "Rec.709", "rec2020": "Rec.2020", "rec2100-hlg": "HLG", "hlg": "HLG", "scene-linear": "scene linear"]
        return known[raw.lowercased()] ?? raw
    }

    /// "24p" → 24, "23.98p" → 24000/1001, "59.94i" → 60000/1001.
    static func rate(_ s: String?) -> Double? {
        guard let s, let v = Double(s.trimmingCharacters(in: CharacterSet(charactersIn: "pPiI "))), v > 0 else { return nil }
        let whole = v.rounded()
        if abs(v - whole) < 0.001 { return whole }
        let ntsc = (v * 1.001).rounded() / 1.001
        return abs(v - ntsc) < 0.02 ? ntsc : v
    }

    /// The LTC value as written ("04104808"): BCD bytes frames, seconds, minutes, hours, with the
    /// drop-frame flag in bit 6 of the frames byte.
    static func timecode(_ value: String) -> String? {
        guard value.count == 8, let raw = UInt32(value, radix: 16) else { return nil }
        func bcd(_ b: UInt32) -> Int { Int(b >> 4) * 10 + Int(b & 0x0F) }
        let ff = raw >> 24 & 0xFF, ss = raw >> 16 & 0xFF, mm = raw >> 8 & 0xFF, hh = raw & 0xFF
        let drop = ff & 0x40 != 0
        guard [raw >> 24, raw >> 16, raw >> 8, raw].allSatisfy({ $0 & 0x0F <= 9 }) else { return nil }
        let f = bcd(ff & 0x3F), s = bcd(ss & 0x7F), m = bcd(mm & 0x7F), h = bcd(hh & 0x3F)
        guard f < 120, s < 60, m < 60, h < 24 else { return nil }
        return String(format: "%02d:%02d:%02d%@%02d", h, m, s, drop ? ";" : ":", f)
    }

    /// "40.00mm" → "40mm", "6.90" → "6.9", "0.00000" → "0".
    static func trimNumber(_ s: String) -> String {
        guard let r = s.range(of: #"^-?\d+\.\d+"#, options: .regularExpression) else { return s }
        var n = String(s[r])
        while n.hasSuffix("0") { n.removeLast() }
        if n.hasSuffix(".") { n.removeLast() }
        return n + s[r.upperBound...]
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var attributes: [String: String] = [:]
        var items: [String: String] = [:]
        var firstLtc: String?
        var isSony = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            if local == "NonRealTimeMeta" { isSony = true }
            if local == "Item", let n = a["name"], let v = a["value"] { if items[n] == nil { items[n] = v }; return }
            if local == "LtcChange", firstLtc == nil, a["status"] != "end", let v = a["value"] { firstLtc = v }
            for (k, v) in a where attributes["\(local).\(k)"] == nil { attributes["\(local).\(k)"] = v }
        }
    }
}

// MARK: - X-OCN: Sony RAW Viewer's rawexporter, run where Sony installed it

/// Sony X-OCN clips through `rawexporter`, the command-line exporter inside Sony's free RAW Viewer
/// (documented by `rawexporter --help`):
///   metadata: `rawexporter -I <clip> --metalist`  ("Key:<tab>value" lines)
///   still:    `rawexporter -I <clip> --in N --duration 1 -V DPX -A NONE --width 2048 --height 1080 -D dir -O still`
/// Sony's licence forbids copying RAW Viewer or giving it to others: AlphaReplica runs it in place,
/// never copies or bundles it, and uses it only when it carries Sony's own Developer ID signature.
/// Other Sony clips (XAVC, ProRes) are read by ffmpeg; the camera XML gives their camera details.
public struct SonyRAWViewerProvider: MediaProvider {
    public let id = "rawexporter"
    public let name = "Sony RAW Viewer"
    public let extensions: Set<String> = ["mxf"]
    /// Sony Corporation's Developer ID team.
    public static let sonyTeam = "VH49J2FYHE"
    public static let app = URL(fileURLWithPath: "/Applications/RAW Viewer.app", isDirectory: true)
    public static var installedExecutable: URL { app.appendingPathComponent("Contents/MacOS/rawexporter") }
    public static let downloadPage = URL(string: "https://www.sony.co.uk/electronics/support/software/00380509")!

    public var tool: URL?
    public var isAvailable: Bool { tool != nil }
    public init() { tool = Self.locate() }
    public init(tool: URL?) { self.tool = tool }

    public enum Found: Equatable { case missing, ready(URL), refused(URL, String) }

    /// RAW Viewer's rawexporter, if it is there and signed by Sony.
    public static func find(at exe: URL = installedExecutable, checkSignature: (URL) -> MediaTools.Signature = MediaTools.signature(of:)) -> Found {
        guard FileManager.default.isExecutableFile(atPath: exe.path) else { return .missing }
        let sig = checkSignature(exe)
        guard sig.valid, sig.developerID, sig.teamID == sonyTeam else {
            return .refused(exe, sig.valid ? "it is not signed by Sony (\(sig.organisation ?? "no Developer ID"))" : "its signature is missing or broken")
        }
        return .ready(exe)
    }

    static func locate() -> URL? {
        if case .ready(let u) = find() { return u }
        return nil
    }

    /// Everything `--metalist` reports, in its order (empty values left out).
    public func metadata(_ url: URL) -> [(key: String, value: String)] {
        guard let tool else { return [] }
        let (rc, out) = Tool.run(tool, ["-I", url.path, "--metalist"], timeout: 60)
        guard rc == 0 else { return [] }
        return Self.parseList(String(decoding: out, as: UTF8.self))
    }

    static func parseList(_ text: String) -> [(key: String, value: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return k.isEmpty || v.isEmpty || k.count > 60 ? nil : (k, v)
        }
    }

    /// Only X-OCN: an XML beside the clip that names another codec saves running the tool.
    public func probe(_ url: URL) -> ClipInfo? {
        guard tool != nil else { return nil }
        let xml = SonyClipXML.info(for: url)
        if let codec = xml?.codec, !codec.hasPrefix("X-OCN") { return nil }
        let list = metadata(url)
        var d: [String: String] = [:]
        for kv in list where d[kv.key] == nil { d[kv.key] = kv.value }
        guard let codec = d["Video Codec"], codec.hasPrefix("X-OCN") else { return nil }
        var i = ClipInfo(path: url.lastPathComponent, size: 0)
        i.codec = codec
        if let r = d["Resolution"]?.split(separator: "x"), r.count == 2 { i.width = Int(r[0]); i.height = Int(r[1]) }
        i.fps = SonyClipXML.rate(d["Format FPS"])
        if let dur = d["Duration"], let fps = i.fps, let frames = Self.frames(dur, fps: fps) { i.duration = Double(frames) / fps }
        i.timecode = d["Start"].map { d["Drop Frame"] == "DF" ? Self.dropFrame($0) : $0 }
        i.audioChannels = d["Number of Audio Channels"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        var cam: [String: String] = [:]
        let attributes = d["Camera Attributes"]?.split(separator: " ").map(String.init) ?? []
        if let c = d["Camera"]?.split(separator: "/").first.map(String.init), !c.isEmpty { cam["camera"] = c }
        else if let code = attributes.first { cam["camera"] = SonyClipXML.models[code] ?? code }
        if attributes.count > 1 { cam["serial"] = attributes[1] }
        if let v = d["ISO Sensitivity"] ?? d["Exposure Index"] { cam["iso"] = v }
        if let v = d["White Balance"] { cam["wb"] = v }
        if let v = d["Tint Correction"] { cam["tint"] = SonyClipXML.trimNumber(v) }
        if let v = d["Lens Zoom Actual Focal Length"] { cam["focal"] = v }
        if let v = d["Shutter Speed Angle"] { cam["shutter"] = SonyClipXML.trimNumber(v.replacingOccurrences(of: "deg", with: "")) + "°" }
        else if let v = d["Shutter Speed Time"] { cam["shutter"] = v.replacingOccurrences(of: "sec", with: "") }
        if let v = d["Iris T-Number"] { cam["tstop"] = "T" + v }
        if let v = d["ND Filter Wheel"] { cam["nd"] = v }
        if let v = SonyClipXML.rate(d["Capture FPS"]) { cam["sensorFps"] = SonyClipXML.trimNumber(String(format: "%.3f", v)) }
        if let g = d["Gamma For Look"] { cam["gamma"] = [d["Color For Look"], g].compactMap { $0 }.map(SonyClipXML.colourName).joined(separator: " / ") }
        // The camera's own XML names the camera: rawexporter 5.3 calls an FX5 "F55" (2026-12-17).
        if let model = xml?.camera["camera"] { cam["camera"] = model }
        i.camera = cam
        return i
    }

    /// The installed RAW Viewer's version ("5.3.0"), from its bundle.
    public static var installedVersion: String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String)
            .map { $0.split(separator: ".").prefix(3).joined(separator: ".") }
    }

    /// rawexporter's own reason, once: a camera newer than the installed RAW Viewer is refused with
    /// "this resolution is not supported" whatever is asked (FX5 X-OCN with 5.3.0, 2026-12-17).
    public func whyNoStill(_ url: URL, info: ClipInfo) -> String? {
        guard let tool else { return nil }
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let (w, h) = Self.outputSize(width: info.width, height: info.height)
        let (_, out) = Tool.run(tool, ["-I", url.path, "--in", "0", "--duration", "1", "-V", "DPX", "-A", "NONE", "--display", "0",
                                       "--width", "\(w)", "--height", "\(h)", "-D", dir.path, "-O", "why"], timeout: 120)
        return Self.failureNote(String(decoding: out, as: UTF8.self), version: Self.installedVersion, camera: info.camera["camera"])
    }

    /// "failed : [this resolution is not supported]" → what the report says.
    static func failureNote(_ output: String, version: String?, camera: String?) -> String? {
        guard let r = output.range(of: #"failed\s*:\s*\[([^\]]+)\]"#, options: .regularExpression) else { return nil }
        let reason = output[r].split(separator: "[", maxSplits: 1).last.map { String($0.dropLast()) } ?? ""
        let tool = "Sony RAW Viewer" + (version.map { " \($0)" } ?? "")
        if reason.contains("resolution is not supported") {
            return "\(tool) cannot decode this clip (“\(reason)”): \(camera.map { "the \($0)'s" } ?? "this camera's") X-OCN needs a newer RAW Viewer; see RAW tools in AlphaReplica"
        }
        return "\(tool) gave no picture: “\(reason)”"
    }

    public func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data? {
        guard let tool else { return nil }
        let dir = Tool.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let fps = info.fps ?? 24
        var frame = max(0, Int((seconds * fps).rounded(.down)))
        if let total = info.frames, total > 0 { frame = min(frame, total - 1) }
        let (w, h) = Self.outputSize(width: info.width, height: info.height)
        _ = Tool.run(tool, ["-I", url.path, "--in", "\(frame)", "--duration", "1", "-V", "DPX", "-A", "NONE", "--display", "0",
                            "--width", "\(w)", "--height", "\(h)", "-D", dir.path, "-O", "still"], timeout: 180)
        guard let dpx = Tool.firstImage(in: dir) else { return nil }
        if let img = DPX.image(at: dpx), let small = DPX.scaled(img, maxEdge: maxEdge) { return ClipAnalyzer.jpeg(small) }
        if let ff = ClipAnalyzer.ffmpeg {
            return ClipAnalyzer.run(ff, ["-v", "error", "-i", dpx.path, "-vf", "scale='if(gt(iw,ih),\(maxEdge),-2)':'if(gt(iw,ih),-2,\(maxEdge))'",
                                         "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "4", "-"], timeout: 30)
        }
        return nil
    }

    /// rawexporter only renders to broadcast sizes; the smallest that fits the clip's shape.
    static func outputSize(width: Int?, height: Int?) -> (Int, Int) {
        guard let w = width, let h = height, h > 0 else { return (2048, 1080) }
        return Double(w) / Double(h) >= 1.85 ? (2048, 1080) : (1920, 1080)
    }

    /// "00:00:15:00" at 24 fps → 360.
    static func frames(_ tc: String, fps: Double) -> Int? {
        let p = tc.split(whereSeparator: { $0 == ":" || $0 == ";" }).compactMap { Int($0) }
        guard p.count == 4 else { return nil }
        let base = Int(fps.rounded())
        return ((p[0] * 60 + p[1]) * 60 + p[2]) * base + p[3]
    }

    static func dropFrame(_ tc: String) -> String {
        guard let i = tc.lastIndex(of: ":") else { return tc }
        return tc.replacingCharacters(in: i...i, with: ";")
    }
}

// MARK: - DPX (what rawexporter writes)

/// Reads the uncompressed 16-bit RGB DPX that rawexporter writes (SMPTE 268M), so no other program
/// is needed to make a JPEG of it. Other layouts return nil (the caller then tries ffmpeg).
enum DPX {
    static func image(at url: URL) -> CGImage? {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? h.close() }
        guard let header = try? h.read(upToCount: 2048), header.count >= 820 else { return nil }
        let magic = header.prefix(4)
        let big: Bool
        if magic == Data("SDPX".utf8) { big = true } else if magic == Data("XPDS".utf8) { big = false } else { return nil }
        func u32(_ o: Int) -> Int {
            let b = [UInt8](header[o..<o + 4])
            let v = big ? (UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
                        : (UInt32(b[3]) << 24 | UInt32(b[2]) << 16 | UInt32(b[1]) << 8 | UInt32(b[0]))
            return Int(v)
        }
        func u16(_ o: Int) -> Int { let b = [UInt8](header[o..<o + 2]); return Int(big ? UInt16(b[0]) << 8 | UInt16(b[1]) : UInt16(b[1]) << 8 | UInt16(b[0])) }
        let offset = u32(4), width = u32(772), height = u32(776)
        let descriptor = Int(header[800]), bits = Int(header[803]), packing = u16(804), encoding = u16(806)
        guard descriptor == 50, bits == 16, packing == 0, encoding == 0,
              (1...16384).contains(width), (1...16384).contains(height), offset >= 768 else { return nil }
        let rowBytes = width * 6, count = rowBytes * height
        guard (try? h.seek(toOffset: UInt64(offset))) != nil, let pixels = try? h.read(upToCount: count), pixels.count == count,
              let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let order: CGBitmapInfo = big ? .byteOrder16Big : .byteOrder16Little
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: rowBytes, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | order.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The picture with its longest edge at most `maxEdge`, 8 bits, the code values kept as they are.
    static func scaled(_ img: CGImage, maxEdge: Int) -> CGImage? {
        let scale = min(1, Double(maxEdge) / Double(max(img.width, img.height)))
        let w = max(1, Int((Double(img.width) * scale).rounded())), h = max(1, Int((Double(img.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
