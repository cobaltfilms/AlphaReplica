import Foundation

/// Image sequences: pictures kept as one file per frame, numbered, in one folder.
///
/// A film scan, a VFX render, a DCP's pictures before they are wrapped, and some cameras' RAW come
/// this way: `SHOT_010.0086400.dpx`, `SHOT_010.0086401.dpx`, … A sequence is one clip, though it is
/// thousands of files. It is recognised from its structure (files of one folder whose names differ
/// only by the number that ends them, in a format kept one file per frame) and used where clips are
/// counted and shown: what a source is said to hold, and the picture report, where a sequence is one
/// clip.
///
/// It decides nothing about the copy. Every file is copied, read back and sealed the same way, and
/// the files read ahead of the copy (`FilePrefetcher`) are chosen by their size, never by their name:
/// a frame of any format is read ahead like any other small file. The formats, where the list comes
/// from and what was left out are in docs/image-sequences.md.
public enum ImageSequences {
    public enum Family: String, Sendable, CaseIterable {
        /// Film scanning, grading and mastering.
        case mastering
        /// VFX, animation and graphics renders.
        case render
        /// Camera RAW recorded one file per frame.
        case cameraRaw
        /// A photo format first: a sequence only when many are numbered in a row (time-lapse, stop
        /// motion, proxies of a sequence).
        case photo
    }

    public struct Format: Sendable, Equatable {
        public let name: String
        public let family: Family
        /// Cameras also save single photos in it (DCIM/…/DJI_0001.DNG): never a sequence inside a
        /// camera's own stills folder.
        public var alsoPhotos: Bool { family == .photo || name == "CinemaDNG" }
    }

    /// Extension (lower case, no dot) → the format it is, for those kept one file per frame.
    public static let formats: [String: Format] = {
        var f: [String: Format] = [:]
        func add(_ family: Family, _ name: String, _ exts: String...) { for e in exts { f[e] = Format(name: name, family: family) } }
        add(.mastering, "DPX", "dpx")
        add(.mastering, "Cineon", "cin")
        add(.mastering, "OpenEXR", "exr")
        add(.mastering, "TIFF", "tif", "tiff")
        add(.mastering, "JPEG 2000", "j2c", "j2k", "jp2", "jpc", "jph")
        add(.mastering, "JPEG XS", "jxs")
        add(.mastering, "Cintel RAW", "cri")
        add(.render, "PNG", "png")
        add(.render, "Targa", "tga", "targa", "tpic")
        add(.render, "SGI", "sgi", "rgb", "rgba", "bw")
        add(.render, "Maya IFF", "iff")
        add(.render, "Wavefront RLA", "rla")
        add(.render, "Softimage PIC", "pic")
        add(.render, "Radiance HDR", "hdr")
        add(.render, "BMP", "bmp")
        add(.render, "Netpbm", "ppm", "pgm", "pbm", "pnm", "pfm")
        add(.render, "JPEG XL", "jxl")
        add(.cameraRaw, "CinemaDNG", "dng")
        add(.cameraRaw, "ARRIRAW", "ari")
        add(.cameraRaw, "ARRIRAW HDE", "arx")
        add(.cameraRaw, "Canon Cinema RAW", "rmf")
        add(.photo, "JPEG", "jpg", "jpeg", "jpe")
        return f
    }()

    public static let extensions = Set(formats.keys)

    /// The fewest numbered files that make a sequence.
    public static let minimumFrames = 4
    /// A photo format needs a second of pictures, and a row with few holes: photos picked from a
    /// shoot are numbered too, but with gaps.
    public static let minimumPhotoFrames = 24
    public static let photoMissingShare = 0.1

    public struct Sequence: Sendable, Equatable {
        /// The folder the frames are in, relative ("" at the root).
        public var folder: String
        /// The file name before and after the frame number ("SHOT_010." and ".dpx").
        public var prefix: String
        public var suffix: String
        /// Digits of the frame number when every frame has as many (0086400: 7), else 0.
        public var padding: Int
        public var first: Int
        public var last: Int
        /// The frames' relative paths, in frame order.
        public var paths: [String]
        public var format: Format

        public var count: Int { paths.count }
        /// Numbers of the range that no file has (a frame that was not rendered, or was lost).
        public var missing: Int { max(0, (last - first + 1) - count) }
        /// "SHOT_010.[0086400-0086459].dpx"
        public var fileName: String {
            func n(_ v: Int) -> String { padding > 0 ? String(repeating: "0", count: max(0, padding - String(v).count)) + String(v) : String(v) }
            return "\(prefix)[\(n(first))-\(n(last))]\(suffix)"
        }
        /// The sequence as one path: its folder and `fileName`.
        public var path: String { folder.isEmpty ? fileName : folder + "/" + fileName }
    }

    /// A file name taken apart at its frame number: the digits that end it, just before the
    /// extension (`name.0001.dpx`, `name_0001.dpx`, `name0001.dpx`, `0001.dpx`). nil: no number
    /// there, a hidden file, or an extension that is not a frame's.
    static func parse(_ name: String) -> (prefix: String, digits: String, suffix: String, format: Format)? {
        guard !name.hasPrefix("."), let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        guard let format = formats[name[name.index(after: dot)...].lowercased()] else { return nil }
        var start = dot
        while start > name.startIndex {
            let before = name.index(before: start)
            guard name[before].isASCII, name[before].isNumber else { break }
            start = before
        }
        let digits = name[start..<dot]
        guard !digits.isEmpty, digits.count <= 18 else { return nil }
        return (String(name[..<start]), String(digits), String(name[dot...]), format)
    }

    /// `paths` (relative, files only) sorted into sequences and the files that belong to none.
    /// Sequences come in the order of their first frame's path; `others` keeps the order given.
    public static func group(_ paths: [String]) -> (sequences: [Sequence], others: [String]) {
        struct Key: Hashable { let folder: String; let prefix: String; let ext: String }
        struct Frame { let number: Int; let digits: Int; let path: String; let suffix: String }
        var groups: [Key: [Frame]] = [:]
        var formatOf: [Key: Format] = [:]
        var keyOf: [String: Key] = [:]
        for p in paths {
            let slash = p.lastIndex(of: "/")
            let name = slash.map { String(p[p.index(after: $0)...]) } ?? p
            guard let (prefix, digits, suffix, format) = parse(name), let number = Int(digits) else { continue }
            // .DPX and .dpx are one sequence.
            let key = Key(folder: slash.map { String(p[..<$0]) } ?? "", prefix: prefix, ext: suffix.lowercased())
            groups[key, default: []].append(Frame(number: number, digits: digits.count, path: p, suffix: suffix))
            formatOf[key] = format
            keyOf[p] = key
        }
        var sequences: [Sequence] = []
        var inSequence = Set<Key>()
        for (key, var frames) in groups {
            guard let format = formatOf[key], frames.count >= minimumFrames else { continue }
            if format.alsoPhotos, ("/" + key.folder.lowercased() + "/").contains("/dcim/") { continue }
            frames.sort { ($0.number, $0.path) < ($1.number, $1.path) }
            let first = frames[0].number, last = frames[frames.count - 1].number
            // The same number twice (0001.dpx beside 001.dpx): not one sequence.
            guard Set(frames.map(\.number)).count == frames.count else { continue }
            if format.family == .photo {
                let missing = Double((last - first + 1) - frames.count)
                if frames.count < minimumPhotoFrames || missing > photoMissingShare * Double(frames.count) { continue }
            }
            let widths = Set(frames.map(\.digits))
            sequences.append(Sequence(folder: key.folder, prefix: key.prefix, suffix: frames[0].suffix, padding: widths.count == 1 ? widths.first! : 0,
                                      first: first, last: last, paths: frames.map(\.path), format: format))
            inSequence.insert(key)
        }
        sequences.sort { $0.paths[0] < $1.paths[0] }
        let others = paths.filter { p in keyOf[p].map { !inSequence.contains($0) } ?? true }
        return (sequences, others)
    }
}
