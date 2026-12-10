import Foundation
import ReplicaMedia

/// What a mounted card or folder most likely is, from its structure alone.
/// Used to suggest a label, a media folder (CAMERA / SOUND / DATA) and the
/// card's icon — never to decide what gets copied: everything is copied.
public struct CardInfo: Equatable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        case sony, arri, red, blackmagic, canon, panasonic, sound, photo, generic
    }
    public enum Media: String, Sendable, Codable { case camera = "CAMERA", sound = "SOUND", data = "DATA" }

    public var kind: Kind
    public var media: Media
    /// "Sony · XDCAM / X-OCN", "ARRI · MXF ARRIRAW", …
    public var formatDescription: String
    public var clipCount: Int
    /// A reel name found on the card (volume name, ARRI reel folder, RED .RDM), if any.
    public var reelName: String?

    public init(kind: Kind, media: Media, formatDescription: String, clipCount: Int, reelName: String?) {
        self.kind = kind; self.media = media; self.formatDescription = formatDescription
        self.clipCount = clipCount; self.reelName = reelName
    }

    public var maker: String {
        switch kind {
        case .sony: return "Sony"
        case .arri: return "ARRI"
        case .red: return "RED"
        case .blackmagic: return "Blackmagic"
        case .canon: return "Canon"
        case .panasonic: return "Panasonic"
        case .sound: return "Sound"
        case .photo: return "Photo"
        case .generic: return "Drive"
        }
    }
}

public enum CardDetector {
    static let videoExtensions: Set<String> = ["mxf", "mov", "mp4", "r3d", "braw", "ari", "arx", "crm", "mts", "avi", "dng"]
    static let soundExtensions: Set<String> = ["wav", "bwf", "aif", "aiff"]
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "cr2", "cr3", "nef", "arw", "heic", "raf"]

    /// Volume names cameras and OSes give a card when nobody named it.
    static let anonymousNames: Set<String> = ["untitled", "no name", "eos_digital", "canon", "sony", "nikon", "lumix",
                                              "camera", "sdcard", "sd card", "card", "sandisk", "disk", "usb", "ssd"]

    /// Scan at most `limit` entries, `maxDepth` levels deep, and classify.
    public static func detect(root: URL, volumeName: String? = nil, maxDepth: Int = 5, limit: Int = 4000) -> CardInfo {
        var entries: [String] = []
        func walk(_ url: URL, _ rel: String, _ depth: Int) {
            guard depth <= maxDepth, entries.count < limit,
                  let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                                           options: [.skipsHiddenFiles]) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if entries.count >= limit { return }
                let r = rel.isEmpty ? item.lastPathComponent : rel + "/" + item.lastPathComponent
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                // A RED .RDC clip folder is one clip: record it, don't descend into every .R3D segment.
                entries.append(isDir ? r + "/" : r)
                if isDir && !r.lowercased().hasSuffix(".rdc") { walk(item, r, depth + 1) }
            }
        }
        walk(root, "", 0)
        return classify(volumeName: volumeName ?? root.lastPathComponent, entries: entries)
    }

    /// Pure classification from relative paths (directories end with "/").
    public static func classify(volumeName: String, entries: [String]) -> CardInfo {
        let lower = entries.map { $0.lowercased() }
        let files = lower.filter { !$0.hasSuffix("/") }
        let names = files.map { ($0 as NSString).lastPathComponent }
        func ext(_ s: String) -> String { (s as NSString).pathExtension }
        func has(_ dir: String) -> Bool { lower.contains { $0 == dir + "/" || $0.hasPrefix(dir + "/") || $0.contains("/" + dir + "/") } }
        // An image sequence is one clip, however many frames it has (docs/image-sequences.md): its frames
        // are not counted one by one as clips or photos.
        let sequences = ImageSequences.group(files).sequences
        var frames = Set<String>()
        for s in sequences { frames.formUnion(s.paths) }
        let video = files.filter { videoExtensions.contains(ext($0)) && !frames.contains($0) }
        let sound = files.filter { soundExtensions.contains(ext($0)) }
        let photo = files.filter { photoExtensions.contains(ext($0)) && !frames.contains($0) }

        var reel: String? = isReelLike(volumeName) ? volumeName : nil

        // RED: .RDM magazine folder containing .RDC clip folders.
        let rdc = lower.filter { $0.hasSuffix(".rdc/") }
        if !rdc.isEmpty || files.contains(where: { ext($0) == "r3d" }) {
            if let rdm = entries.first(where: { $0.lowercased().hasSuffix(".rdm/") }) {
                reel = reel ?? ((rdm.dropLast() as Substring).split(separator: "/").last.map { String($0).replacingOccurrences(of: ".RDM", with: "", options: .caseInsensitive) })
            }
            return CardInfo(kind: .red, media: .camera, formatDescription: "RED · R3D", clipCount: max(rdc.count, 1), reelName: reel)
        }

        // ARRI: A_0001C001_240504_104800_a12NR.mxf (ALEXA 35/265; the camera index has two characters,
        // "A_" or "DW") or A001C001_160101_R1AB.mxf, .ari sequences.
        let arriNew = names.filter { $0.range(of: #"^[a-z][a-z_]\d{4}c\d{3}_\d{6}_\d{6}_[a-z][0-9a-z]{4}\.(mxf|mov)$"#, options: .regularExpression) != nil }
        let arriOld = names.filter { $0.range(of: #"^[a-z]\d{3}c\d{3}_\d{6}_[0-9a-z]{4}\.(mxf|mov|ari)$"#, options: .regularExpression) != nil }
        if !arriNew.isEmpty || (!arriOld.isEmpty && !has("xdroot")) || files.contains(where: { ext($0) == "ari" }) {
            let codec: String
            if let f = arriNew.first {
                // The codec identifier: a = ARRIRAW, h = HDE, c = ARRICORE, p = ProRes.
                let id = f.split(separator: "_").last?.first
                codec = id == "a" ? "MXF ARRIRAW" : id == "h" ? "MXF HDE" : id == "c" ? "ARRICORE" : "MXF"
            } else { codec = files.contains(where: { ext($0) == "ari" }) ? "ARRIRAW .ari" : ext(arriOld.first ?? "mxf").uppercased() }
            if reel == nil, let dir = entries.first(where: { $0.range(of: #"^[A-Z][A-Z_]\d{4}_[0-9A-Z]{4}/$"#, options: .regularExpression) != nil }) {
                reel = String(dir.dropLast())
            }
            let clips = arriNew.count + arriOld.filter { !$0.hasSuffix(".ari") }.count
                + sequences.filter { $0.format.name.hasPrefix("ARRIRAW") }.count
            return CardInfo(kind: .arri, media: .camera, formatDescription: "ARRI · \(codec)", clipCount: max(clips, 1), reelName: reel)
        }

        // Sony: XDROOT (VENICE / FX9 / XDCAM SxS) or PRIVATE/M4ROOT (FX3/FX6/Alpha).
        if has("xdroot") || has("private/m4root") || names.contains("mediapro.xml") {
            let clips = video.filter { $0.contains("/clip/") || $0.contains("m4root/clip") }.count
            let desc = files.contains { $0.contains("/clip/") && ext($0) == "mxf" } ? "Sony · XAVC / X-OCN" : "Sony · XAVC"
            return CardInfo(kind: .sony, media: .camera, formatDescription: desc, clipCount: max(clips, video.count), reelName: reel)
        }

        if files.contains(where: { ext($0) == "braw" }) {
            return CardInfo(kind: .blackmagic, media: .camera, formatDescription: "Blackmagic · BRAW",
                            clipCount: files.filter { ext($0) == "braw" }.count, reelName: reel)
        }

        // Canon Cinema EOS: CONTENTS/CLIPS001 (XF-AVC MXF) or .CRM (Cinema RAW Light).
        if has("contents/clips001") || files.contains(where: { ext($0) == "crm" }) {
            return CardInfo(kind: .canon, media: .camera, formatDescription: files.contains { ext($0) == "crm" } ? "Canon · Cinema RAW Light" : "Canon · XF-AVC",
                            clipCount: video.count, reelName: reel)
        }

        if has("private/avchd") || has("contents/video") && has("contents/clip") {
            return CardInfo(kind: .panasonic, media: .camera, formatDescription: "Panasonic · P2 / AVCHD", clipCount: video.count, reelName: reel)
        }

        // A sound recorder card holds audio and almost nothing else. A working drive that
        // happens to contain many WAVs next to video, scripts and documents is a drive.
        let visibleFiles = files.filter { !($0 as NSString).lastPathComponent.hasPrefix(".") }
        if !sound.isEmpty && video.isEmpty && sequences.isEmpty && Double(sound.count) >= 0.8 * Double(visibleFiles.count) {
            return CardInfo(kind: .sound, media: .sound, formatDescription: "Sound · \(sound.count) WAV", clipCount: sound.count, reelName: reel)
        }
        if !video.isEmpty || !sound.isEmpty || !sequences.isEmpty {
            var parts: [String] = []
            if !video.isEmpty { parts.append("\(video.count) clips") }
            if !sequences.isEmpty {
                let kinds = Set(sequences.map(\.format.name)).sorted()
                parts.append("\(sequences.count) image sequence\(sequences.count == 1 ? "" : "s") (\(kinds.prefix(3).joined(separator: ", "))\(kinds.count > 3 ? "…" : ""))")
            }
            if !sound.isEmpty { parts.append("\(sound.count) WAV") }
            return CardInfo(kind: .generic, media: .data, formatDescription: "Drive · " + parts.joined(separator: ", "),
                            clipCount: video.count + sequences.count, reelName: reel)
        }
        if !photo.isEmpty && has("dcim") {
            return CardInfo(kind: .photo, media: .data, formatDescription: "Photos · DCIM", clipCount: photo.count, reelName: reel)
        }
        return CardInfo(kind: .generic, media: .data, formatDescription: "Files", clipCount: 0, reelName: reel)
    }

    /// "A012_SXS", "A_0001_12NR", "B007", "SOUND_DAY04" read as a reel; "Untitled", "NO NAME" do not.
    public static func isReelLike(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty || anonymousNames.contains(n.lowercased()) { return false }
        if n.range(of: #"^(untitled|no name|eos_digital)( \d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return n.range(of: #"^[A-Za-z]{1,2}_?\d{3,4}"#, options: .regularExpression) != nil || n.contains("_")
    }
}
