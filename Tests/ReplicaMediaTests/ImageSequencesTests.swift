import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import ReplicaMedia

/// Image sequences recognised from file names alone (docs/image-sequences.md).
final class ImageSequencesTests: XCTestCase {
    func frames(_ folder: String, _ prefix: String, _ range: ClosedRange<Int>, _ ext: String, pad: Int = 7) -> [String] {
        range.map { folder + "/" + prefix + String(repeating: "0", count: max(0, pad - String($0).count)) + String($0) + "." + ext }
    }

    func testAScanIsOneSequence() {
        let paths = frames("SCAN/REEL_01", "REEL_01.", 86400...86459, "dpx") + ["SCAN/REEL_01/REEL_01.wav", "SCAN/notes.txt"]
        let g = ImageSequences.group(paths.shuffled())
        XCTAssertEqual(g.sequences.count, 1)
        let s = g.sequences[0]
        XCTAssertEqual(s.format.name, "DPX")
        XCTAssertEqual(s.format.family, .mastering)
        XCTAssertEqual(s.count, 60)
        XCTAssertEqual([s.first, s.last, s.missing, s.padding], [86400, 86459, 0, 7])
        XCTAssertEqual(s.path, "SCAN/REEL_01/REEL_01.[0086400-0086459].dpx")
        XCTAssertEqual(s.paths.first, "SCAN/REEL_01/REEL_01.0086400.dpx")
        XCTAssertEqual(s.paths.last, "SCAN/REEL_01/REEL_01.0086459.dpx")
        XCTAssertEqual(Set(g.others), ["SCAN/REEL_01/REEL_01.wav", "SCAN/notes.txt"])
    }

    func testHowFramesAreNumbered() {
        for (name, prefix, digits) in [("shot.0001.exr", "shot.", "0001"), ("shot_0001.exr", "shot_", "0001"), ("shot0001.exr", "shot", "0001"),
                                       ("0001.exr", "", "0001"), ("A001C003_211001_R1AB.0001234.ari", "A001C003_211001_R1AB.", "0001234"),
                                       ("Clip_2026-12-01_1234_C0000_000017.DNG", "Clip_2026-12-01_1234_C0000_", "000017")] {
            let p = ImageSequences.parse(name)
            XCTAssertEqual(p?.prefix, prefix, name)
            XCTAssertEqual(p?.digits, digits, name)
        }
        // No number at the end of the name, a hidden file, a format that is not a frame's.
        for name in ["shot.exr", "shot_v2b.exr", "._shot.0001.exr", ".0001.exr", "A001C001.mov", "take_0001.wav", "0001", "reel1.mxf"] {
            XCTAssertNil(ImageSequences.parse(name), name)
        }
        // The frame number ends the name: a number followed by something else is not one.
        let versions = (1...8).map { "S/shot_000\($0)_v2.exr" }
        XCTAssertTrue(ImageSequences.group(versions).sequences.isEmpty)
        XCTAssertEqual(ImageSequences.group(versions).others, versions)
    }

    func testEveryFormatOfTheListIsRecognised() {
        XCTAssertEqual(ImageSequences.formats["dpx"]?.name, "DPX")
        for ext in ["dng", "dpx", "tif", "tiff", "exr", "jpg", "jpeg", "j2c", "j2k", "cin", "png", "tga", "ari", "arx", "jp2", "sgi"] {
            XCTAssertNotNil(ImageSequences.formats[ext], ext)
        }
        for (ext, format) in ImageSequences.formats {
            let g = ImageSequences.group(frames("RENDER", "f.", 1...30, ext.uppercased(), pad: 4))
            XCTAssertEqual(g.sequences.count, 1, ext)
            XCTAssertEqual(g.sequences.first?.format, format, ext)
            XCTAssertEqual(g.sequences.first?.suffix, "." + ext.uppercased(), "the extension is kept as it is written")
            XCTAssertTrue(g.others.isEmpty, ext)
        }
        // Clips in one file, sound, documents and photo RAW are never frames, however they are numbered.
        for ext in ["mov", "mxf", "mp4", "r3d", "braw", "crm", "wav", "pdf", "cr3", "nef", "arw", "heic", "psd"] {
            let paths = frames("X", "f.", 1...30, ext, pad: 4)
            let g = ImageSequences.group(paths)
            XCTAssertTrue(g.sequences.isEmpty, ext)
            XCTAssertEqual(g.others, paths, ext)
        }
    }

    func testOneFolderOneNameOneExtension() {
        let a = frames("VFX/sh010", "sh010_comp.", 1001...1010, "exr", pad: 4)
        let b = frames("VFX/sh010", "sh010_matte.", 1001...1010, "exr", pad: 4)
        let c = frames("VFX/sh020", "sh010_comp.", 1001...1010, "exr", pad: 4)
        let d = frames("VFX/sh010", "sh010_comp.", 1001...1010, "png", pad: 4)
        let g = ImageSequences.group(a + b + c + d)
        XCTAssertEqual(g.sequences.map(\.path), ["VFX/sh010/sh010_comp.[1001-1010].exr", "VFX/sh010/sh010_comp.[1001-1010].png",
                                                 "VFX/sh010/sh010_matte.[1001-1010].exr", "VFX/sh020/sh010_comp.[1001-1010].exr"])
        // .DPX and .dpx in one folder are one sequence.
        let mixed = frames("S", "r.", 1...5, "DPX", pad: 4) + frames("S", "r.", 6...9, "dpx", pad: 4)
        XCTAssertEqual(ImageSequences.group(mixed).sequences.map(\.count), [9])
        // At the root of the copy.
        XCTAssertEqual(ImageSequences.group((1...4).map { "f\($0).tif" }).sequences.first?.path, "f[1-4].tif")
    }

    func testTooFewOrNotInARow() {
        let three = frames("S", "plate.", 1...3, "exr", pad: 4)
        XCTAssertTrue(ImageSequences.group(three).sequences.isEmpty)
        XCTAssertEqual(ImageSequences.group(three).others, three)
        XCTAssertEqual(ImageSequences.group(frames("S", "plate.", 1...4, "exr", pad: 4)).sequences.count, 1)
        // A hole in a scan or a render is a sequence with frames missing, and says how many.
        let holed = frames("S", "plate.", 1...10, "exr", pad: 4) + frames("S", "plate.", 21...30, "exr", pad: 4)
        let s = ImageSequences.group(holed).sequences
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.missing, 10)
        XCTAssertEqual(s.first?.count, 20)
        // Numbers written with and without zeros: a range without padding. The same number twice: not a sequence.
        XCTAssertEqual(ImageSequences.group((8...12).map { "S/f.\($0).dpx" }).sequences.first?.fileName, "f.[8-12].dpx")
        XCTAssertTrue(ImageSequences.group(frames("S", "f.", 1...4, "dpx", pad: 4) + ["S/f.001.dpx"]).sequences.isEmpty)
    }

    func testPhotosAreNotASequence() {
        // A camera's own stills folder: numbered photos, JPEG or DNG, stay photos.
        let card = frames("DCIM/100MEDIA", "DJI_", 1...200, "JPG", pad: 4) + frames("DCIM/100MEDIA", "DJI_", 1...200, "DNG", pad: 4)
        XCTAssertTrue(ImageSequences.group(card).sequences.isEmpty)
        XCTAssertEqual(ImageSequences.group(card).others.count, 400)
        // A few numbered JPEGs, or photos picked from a shoot (numbered, with gaps): photos.
        XCTAssertTrue(ImageSequences.group(frames("PHOTOS", "IMG_", 1...23, "jpg", pad: 4)).sequences.isEmpty)
        let picked = stride(from: 1, to: 400, by: 3).map { "PHOTOS/IMG_\(String(format: "%04d", $0)).jpg" }
        XCTAssertTrue(ImageSequences.group(picked).sequences.isEmpty)
        // A time-lapse or the JPEG proxies of a sequence: many, in a row.
        let lapse = frames("TIMELAPSE", "TL_", 1...240, "jpg", pad: 5)
        XCTAssertEqual(ImageSequences.group(lapse).sequences.first?.format.family, .photo)
        XCTAssertEqual(ImageSequences.group(lapse).sequences.first?.count, 240)
        // CinemaDNG outside a stills folder is a clip from four frames on.
        let dng = frames("A001/A001_C001_1201XY", "A001_C001_1201XY_", 0...47, "dng", pad: 6)
        XCTAssertEqual(ImageSequences.group(dng).sequences.first?.format.name, "CinemaDNG")
    }

    func testManyFramesAreGroupedQuickly() {
        var paths: [String] = []
        for reel in 1...8 { paths += frames("SCAN/REEL_0\(reel)", "REEL_0\(reel).", 1...20_000, "dpx") }
        let start = Date()
        let g = ImageSequences.group(paths)
        XCTAssertEqual(g.sequences.map(\.count), Array(repeating: 20_000, count: 8))
        XCTAssertLessThan(Date().timeIntervalSince(start), 20, "160,000 frames")
    }

    // MARK: The picture report

    func testClipListCountsASequenceOnce() {
        let dng = frames("A001/A001_C002", "A001_C002_", 0...99, "dng", pad: 6)
        let paths = ["A001/A001_C001.mov", "A001/still.dng", "A001/A001_C002/A001_C002.wav", "A001/._A001_C001.mov"] + dng
        let clips = ClipAnalyzer.clipList(paths: paths.shuffled())
        XCTAssertEqual(clips.count, 3, "a movie, a sequence of 100 frames, a RAW frame alone")
        XCTAssertEqual(clips.map(\.sortPath), ["A001/A001_C001.mov", "A001/A001_C002/A001_C002_000000.dng", "A001/still.dng"])
        guard case .sequence(let s) = clips[1] else { return XCTFail("the DNG frames are one clip") }
        XCTAssertEqual(s.count, 100)
        XCTAssertEqual(ClipAnalyzer.clips(in: URL(fileURLWithPath: "/nowhere"), paths: paths).count, 3)
    }

    func testASequenceIsAnalysedAsOneClip() throws {
        let saved = MediaProviders.all
        MediaProviders.all = []
        defer { MediaProviders.all = saved }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-seq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("SCAN/REEL_01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var total: UInt64 = 0
        var paths: [String] = []
        for i in 0..<12 where i != 5 {   // frame 5 is missing
            let name = "REEL_01.\(String(format: "%07d", 86400 + i)).tif"
            let url = folder.appendingPathComponent(name)
            try Self.writeTIFF(url, width: 96, height: 54, grey: CGFloat(i) / 12)
            total += UInt64((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0)
            paths.append("SCAN/REEL_01/" + name)
        }
        let clips = ClipAnalyzer.clipList(paths: paths)
        XCTAssertEqual(clips.count, 1)
        let info = ClipAnalyzer.analyze(clips[0], in: root, stills: 3, maxEdge: 64)
        XCTAssertEqual(info.path, "SCAN/REEL_01/REEL_01.[0086400-0086411].tif")
        XCTAssertEqual(info.codec, "TIFF")
        XCTAssertEqual(info.resolution, "96×54")
        XCTAssertEqual(info.frameCount, 11)
        XCTAssertEqual(info.frames, 11)
        XCTAssertEqual(info.size, total)
        XCTAssertNil(info.fps, "a frame does not say how fast it is played")
        XCTAssertNil(info.duration)
        XCTAssertNil(info.audioChannels)
        XCTAssertEqual(info.thumbnails.count, 3, "first, middle and last frame")
        XCTAssertEqual(info.note, "1 frame missing in the range")
        // The number of frames is kept in the report's JSON, and an older report still reads.
        let json = try JSONEncoder().encode(info)
        XCTAssertEqual(try JSONDecoder().decode(ClipInfo.self, from: json).frameCount, 11)
        XCTAssertNil(try JSONDecoder().decode(ClipInfo.self, from: Data(#"{"path":"a.mov","size":1,"camera":{}}"#.utf8)).frameCount)
    }

    /// Real DPX and OpenEXR frames (written by ffmpeg; skipped without it): the report reads their
    /// size and shows pictures, and does not take ffprobe's 25 frames a second for the film's rate.
    func testRealDPXAndEXRFrames() throws {
        guard let ff = ClipAnalyzer.locate("ffmpeg"), ClipAnalyzer.locate("ffprobe") != nil else { throw XCTSkip("ffmpeg not installed") }
        let saved = MediaProviders.all
        MediaProviders.all = []
        defer { MediaProviders.all = saved }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-seq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var paths: [String] = []
        for (ext, args) in [("dpx", ["-pix_fmt", "gbrp10le"]), ("exr", ["-pix_fmt", "gbrpf32le"])] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("SCAN/\(ext)"), withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = ff
            p.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24", "-frames:v", "8"] + args
                + ["-start_number", "1001", root.appendingPathComponent("SCAN/\(ext)/shot.%04d.\(ext)").path]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, ext)
            paths += (1001...1008).map { "SCAN/\(ext)/shot.\($0).\(ext)" }
        }
        let clips = ClipAnalyzer.clipList(paths: paths)
        XCTAssertEqual(clips.count, 2)
        for (clip, name) in zip(clips, ["DPX", "OpenEXR"]) {
            let info = ClipAnalyzer.analyze(clip, in: root, stills: 3, maxEdge: 160)
            XCTAssertEqual(info.codec, name)
            XCTAssertEqual(info.resolution, "320×180", name)
            XCTAssertEqual(info.frames, 8, name)
            XCTAssertNil(info.fps, name)
            XCTAssertNil(info.durationTC, name)
            XCTAssertEqual(info.thumbnails.count, 3, name)
            XCTAssertNil(info.note, name)
            XCTAssertGreaterThan(info.size, 8 * 100_000, name)
        }
    }

    /// A camera maker's tool reads the frame: its rate gives the sequence a duration.
    func testAMakersToolGivesTheRate() throws {
        struct Tool24: MediaProvider {
            let id = "test.raw", name = "Test RAW tool", extensions: Set<String> = ["ari"], isAvailable = true
            func probe(_ url: URL) -> ClipInfo? {
                var i = ClipInfo(path: "", size: 0)
                i.width = 4448; i.height = 3096; i.fps = 24; i.timecode = "10:00:00:00"; i.camera = ["camera": "ALEXA"]
                return i
            }
            func still(_ url: URL, at seconds: Double, info: ClipInfo, maxEdge: Int) -> Data? { Data([0xFF, 0xD8, 0xFF, 0xD9]) }
        }
        let saved = MediaProviders.all
        MediaProviders.all = [Tool24()]
        defer { MediaProviders.all = saved }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-seq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("A001C001_261201_R1AB")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let paths = (0..<48).map { "A001C001_261201_R1AB/A001C001_261201_R1AB.\(String(format: "%07d", $0)).ari" }
        for p in paths { try Data(repeating: 3, count: 2000).write(to: root.appendingPathComponent(p)) }
        let clips = ClipAnalyzer.clipList(paths: paths)
        XCTAssertEqual(clips.count, 1)
        let info = ClipAnalyzer.analyze(clips[0], in: root, stills: 3)
        XCTAssertEqual(info.codec, "ARRIRAW")
        XCTAssertEqual(info.resolution, "4448×3096")
        XCTAssertEqual(info.fps, 24)
        XCTAssertEqual(info.duration, 2)
        XCTAssertEqual(info.durationTC, "00:00:02:00")
        XCTAssertEqual(info.frames, 48)
        XCTAssertEqual(info.size, 96_000)
        XCTAssertEqual(info.timecode, "10:00:00:00")
        XCTAssertEqual(info.thumbnails.count, 3)
        XCTAssertNil(info.note)
        XCTAssertEqual(info.cameraLine, "ALEXA")
    }

    static func writeTIFF(_ url: URL, width: Int, height: Int, grey: CGFloat) throws {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: grey, green: grey, blue: 1 - grey, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
}
