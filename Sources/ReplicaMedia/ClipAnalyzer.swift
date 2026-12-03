import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// One clip as a picture report shows it.
public struct ClipInfo: Sendable, Codable, Equatable {
    public var path: String
    public var size: UInt64
    public var codec: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var duration: Double?
    public var timecode: String?
    public var audioChannels: Int?
    /// JPEG stills (not encoded in JSON).
    public var thumbnails: [Data] = []
    /// Why there is no picture: a RAW format that needs a vendor plugin, an unreadable file.
    public var note: String?
    /// Camera metadata from a vendor tool or plugin: camera, iso, wb, tint, lens, focal, shutter, sensorFps.
    public var camera: [String: String] = [:]
    /// Which provider supplied the pictures/metadata (ffmpeg, AVFoundation, REDline, art-cmd, a plugin id).
    public var source: String?

    enum CodingKeys: String, CodingKey { case path, size, codec, width, height, fps, duration, timecode, audioChannels, note, camera, source }

    /// "ALEXA 35 · EI 800 · 5600K · Signature Prime 35 · 172.8°"
    public var cameraLine: String? {
        let parts = [camera["camera"], camera["iso"].map { "EI \($0)" }, camera["wb"].map { $0.hasSuffix("K") ? $0 : "\($0)K" },
                     camera["lens"], camera["focal"], camera["shutter"].map { $0.contains("°") || $0.contains("/") ? $0 : "\($0)°" }]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var frames: Int? { duration.flatMap { d in fps.map { Int((d * $0).rounded()) } } }
    public var resolution: String? { width.flatMap { w in height.map { "\(w)×\($0)" } } }
    public var durationTC: String? {
        guard let d = duration else { return nil }
        let f = fps.map { Int((d.truncatingRemainder(dividingBy: 1) * $0).rounded(.down)) } ?? 0
        let s = Int(d)
        return String(format: "%02d:%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60, f)
    }
}

/// Reads clip metadata and stills from a *copied* clip (never the card): ffprobe/ffmpeg
/// when installed (they read MXF and most pro formats), AVFoundation otherwise.
public enum ClipAnalyzer {
    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "mxf", "avi", "mts", "m2ts", "mkv", "braw", "r3d", "ari", "arx", "crm", "dng"]
    /// Formats whose pictures need a vendor SDK plugin (not redistributable in an open-source app).
    public static let rawExtensions: Set<String> = ["braw", "r3d", "ari", "arx", "crm", "dng"]

    public static var ffprobe: URL? = locate("ffprobe")
    public static var ffmpeg: URL? = locate("ffmpeg")

    /// Resolved once, from fixed folders only (never $PATH); the app shows which file it uses.
    static func locate(_ tool: String) -> URL? {
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        for d in dirs { let u = URL(fileURLWithPath: d).appendingPathComponent(tool); if FileManager.default.isExecutableFile(atPath: u.path) { return u } }
        return nil
    }

    /// Video files under `root`, relative paths, sorted. A RED clip is its .R3D files; spanned segments are listed as found.
    public static func clips(in root: URL, paths: [String]) -> [String] {
        paths.filter { videoExtensions.contains(($0 as NSString).pathExtension.lowercased()) && !($0 as NSString).lastPathComponent.hasPrefix(".") }.sorted()
    }

    public static func analyze(_ url: URL, relativePath: String, stills: Int = 3, maxEdge: Int = 480) -> ClipInfo {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        var info = ClipInfo(path: relativePath, size: size)
        let ext = url.pathExtension.lowercased()
        if let probe = ffprobe, let j = runJSON(probe, ffprobeArguments(url)) {
            apply(ffprobe: j, to: &info)
            info.source = "ffprobe"
        } else if !rawExtensions.contains(ext) {
            applyAVFoundation(url, to: &info)
            info.source = "AVFoundation"
        }
        // A Sony camera's XML beside the clip: camera settings, and what ffprobe cannot name (X-OCN).
        if let sony = SonyClipXML.info(for: url) { apply(sony: sony, to: &info) }
        // Vendor tools and plugins: their metadata wins where they have it.
        let providers = MediaProviders.providers(for: ext)
        var stillProvider: MediaProvider?
        for p in providers {
            guard let v = p.probe(url) else { continue }
            info.codec = v.codec ?? info.codec
            info.width = v.width ?? info.width
            info.height = v.height ?? info.height
            info.fps = v.fps ?? info.fps
            info.duration = v.duration ?? info.duration
            info.timecode = v.timecode ?? info.timecode
            info.audioChannels = v.audioChannels ?? info.audioChannels
            info.camera.merge(v.camera) { _, new in new }
            info.source = p.name
            stillProvider = p
            break
        }
        let decodable = stillProvider != nil || (!rawExtensions.contains(ext) && info.codec != nil && !Self.isRawCodec(info.codec))
        if !decodable {
            info.note = MediaProviders.hint(for: ext) ?? MediaProviders.hint(forCodec: info.codec)
                ?? (Self.isRawCodec(info.codec) ? "RAW pictures need a vendor tool or plugin" : "no picture could be decoded")
            return info
        }
        guard stills > 0, let d = info.duration, d > 0 else { return info }
        let times = stills == 1 ? [0.5] : (0..<stills).map { 0.1 + 0.8 * Double($0) / Double(stills - 1) }
        let snapshot = info
        info.thumbnails = times.compactMap { t in
            if let p = stillProvider { return p.still(url, at: d * t, info: snapshot, maxEdge: maxEdge) }
            return still(url, at: d * t, maxEdge: maxEdge)
        }
        if info.thumbnails.isEmpty { info.note = MediaProviders.hint(for: ext) ?? "no picture could be decoded" }
        return info
    }

    /// ffprobe names an MXF/ARRIRAW essence it cannot decode; don't try ffmpeg on it.
    static func isRawCodec(_ codec: String?) -> Bool {
        guard let c = codec?.lowercased() else { return false }
        return c.contains("arri") || c.contains("redcode") || c.contains("raw") || c.contains("x-ocn") || c == "none" || c.contains("unknown")
    }

    /// The Sony XML is the camera's own record: its camera settings are kept, and it fills what ffprobe
    /// could not read (an X-OCN essence has no codec, size or rate for ffprobe).
    static func apply(sony x: ClipInfo, to info: inout ClipInfo) {
        let unread = info.codec == nil || isRawCodec(info.codec) || (info.width ?? 0) == 0
        if unread { info.codec = x.codec ?? info.codec }
        if (info.width ?? 0) == 0 { info.width = x.width; info.height = x.height }
        if info.fps == nil { info.fps = x.fps }
        if info.duration == nil { info.duration = x.duration }
        if info.timecode == nil { info.timecode = x.timecode }
        if info.audioChannels == nil { info.audioChannels = x.audioChannels }
        info.camera.merge(x.camera) { old, _ in old }
        info.source = [info.source, x.source].compactMap { $0 }.joined(separator: " + ")
    }

    // MARK: ffprobe

    /// A clip from a card is outside input: ffmpeg may open only local files for it (a crafted
    /// playlist or reference cannot make it fetch a URL or run another protocol).
    static let inputRestrictions = ["-protocol_whitelist", "file"]

    static func ffprobeArguments(_ url: URL) -> [String] {
        ["-v", "error"] + inputRestrictions + ["-print_format", "json", "-show_streams", "-show_format", url.path]
    }

    static func stillArguments(_ url: URL, at seconds: Double, maxEdge: Int) -> [String] {
        ["-v", "error"] + inputRestrictions + ["-ss", String(format: "%.3f", seconds), "-i", url.path, "-frames:v", "1",
         "-vf", "scale='if(gt(iw,ih),\(maxEdge),-2)':'if(gt(iw,ih),-2,\(maxEdge))'", "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "4", "-"]
    }

    /// AVFoundation never follows a reference movie to another file or a URL.
    static let assetOptions: [String: Any] = [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
    static func asset(_ url: URL) -> AVURLAsset { AVURLAsset(url: url, options: assetOptions) }

    static func runJSON(_ tool: URL, _ args: [String]) -> [String: Any]? {
        guard let d = run(tool, args, timeout: 30) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func run(_ tool: URL, _ args: [String], timeout: TimeInterval) -> Data? {
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        var data = Data()
        let reader = DispatchQueue(label: "replica.media.read")
        let done = DispatchSemaphore(value: 0)
        reader.async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    static func apply(ffprobe j: [String: Any], to info: inout ClipInfo) {
        let streams = j["streams"] as? [[String: Any]] ?? []
        if let v = streams.first(where: { ($0["codec_type"] as? String) == "video" && (($0["disposition"] as? [String: Any])?["attached_pic"] as? Int ?? 0) == 0 }) {
            info.codec = (v["codec_long_name"] as? String).map(shortCodec) ?? (v["codec_name"] as? String)
            if let p = v["profile"] as? String, !p.isEmpty, info.codec?.lowercased().contains("prores") == true { info.codec = "ProRes \(p)" }
            info.width = v["width"] as? Int
            info.height = v["height"] as? Int
            info.fps = rate(v["r_frame_rate"] as? String) ?? rate(v["avg_frame_rate"] as? String)
            if let tc = (v["tags"] as? [String: Any])?["timecode"] as? String { info.timecode = tc }
        }
        info.audioChannels = streams.filter { ($0["codec_type"] as? String) == "audio" }.reduce(0) { $0 + ($1["channels"] as? Int ?? 0) }
        if info.audioChannels == 0 { info.audioChannels = nil }
        if let f = j["format"] as? [String: Any] {
            info.duration = (f["duration"] as? String).flatMap(Double.init)
            if info.timecode == nil, let tc = (f["tags"] as? [String: Any])?["timecode"] as? String { info.timecode = tc }
        }
        if info.timecode == nil, let tc = streams.compactMap({ ($0["tags"] as? [String: Any])?["timecode"] as? String }).first { info.timecode = tc }
    }

    static func rate(_ s: String?) -> Double? {
        guard let s else { return nil }
        let p = s.split(separator: "/").compactMap { Double($0) }
        guard p.count == 2, p[1] > 0, p[0] > 0 else { return nil }
        return p[0] / p[1]
    }

    static func shortCodec(_ long: String) -> String {
        if long.lowercased().contains("prores") { return "ProRes" }
        if long.contains("H.264") { return "H.264" }
        if long.contains("H.265") || long.contains("HEVC") { return "HEVC" }
        if long.contains("DNxHD") || long.contains("DNxHR") { return "DNxHR" }
        if long.contains("JPEG 2000") { return "JPEG 2000" }
        return long.components(separatedBy: " / ").first ?? long
    }

    // MARK: AVFoundation fallback

    final class Box: @unchecked Sendable { var info: ClipInfo; init(_ i: ClipInfo) { info = i } }

    static func applyAVFoundation(_ url: URL, to info: inout ClipInfo) {
        let asset = asset(url)
        let box = Box(info)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            defer { sem.signal() }
            guard let d = try? await asset.load(.duration), d.seconds.isFinite else { return }
            box.info.duration = d.seconds
            if let v = try? await asset.loadTracks(withMediaType: .video).first {
                if let size = try? await v.load(.naturalSize) { box.info.width = Int(size.width); box.info.height = Int(size.height) }
                if let r = try? await v.load(.nominalFrameRate), r > 0 { box.info.fps = Double(r) }
                if let f = try? await v.load(.formatDescriptions).first { box.info.codec = fourCC(CMFormatDescriptionGetMediaSubType(f)) }
            }
            if let a = try? await asset.loadTracks(withMediaType: .audio), !a.isEmpty { box.info.audioChannels = a.count }
        }
        _ = sem.wait(timeout: .now() + 20)
        info = box.info
    }

    static func fourCC(_ c: FourCharCode) -> String {
        let s = String(bytes: [UInt8(c >> 24 & 0xFF), UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)], encoding: .ascii) ?? "?"
        switch s {
        case "apch": return "ProRes 422 HQ"; case "apcn": return "ProRes 422"; case "apcs": return "ProRes 422 LT"; case "apco": return "ProRes 422 Proxy"
        case "ap4h": return "ProRes 4444"; case "ap4x": return "ProRes 4444 XQ"; case "avc1": return "H.264"; case "hvc1", "hev1": return "HEVC"
        default: return s.trimmingCharacters(in: .whitespaces)
        }
    }

    // MARK: Stills

    static func still(_ url: URL, at seconds: Double, maxEdge: Int) -> Data? {
        if let ff = ffmpeg {
            if let d = run(ff, stillArguments(url, at: seconds, maxEdge: maxEdge), timeout: 30), !d.isEmpty { return d }
        }
        let gen = AVAssetImageGenerator(asset: asset(url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else { return nil }
        return jpeg(cg)
    }

    static func jpeg(_ img: CGImage) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }
}
