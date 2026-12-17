import XCTest
import PDFKit
@testable import ReplicaMedia
@testable import ReplicaReports
import ReplicaEngine
import ReplicaKit

/// Clips are generated with ffmpeg (test pattern, tone, timecode). Skipped when ffmpeg is not installed.
final class ClipAnalyzerTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        guard let ff = ClipAnalyzer.locate("ffmpeg") else { throw XCTSkip("ffmpeg not installed") }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("A001/Clip"), withIntermediateDirectories: true)
        for (name, args) in [("A001C001.mov", ["-c:v", "prores_ks", "-profile:v", "2"]), ("A001C002.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p"])] {
            let p = Process()
            p.executableURL = ff
            p.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=25", "-f", "lavfi", "-i", "sine=frequency=1000",
                           "-t", "2", "-timecode", "01:00:00:00"] + args + ["-c:a", "aac", root.appendingPathComponent("A001/Clip/\(name)").path]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        try Data(repeating: 1, count: 1000).write(to: root.appendingPathComponent("A001/Clip/A001C003.braw"))
    }
    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    func testFFprobePath() {
        let i = ClipAnalyzer.analyze(root.appendingPathComponent("A001/Clip/A001C001.mov"), relativePath: "Clip/A001C001.mov")
        XCTAssertEqual(i.codec, "ProRes Standard")
        XCTAssertEqual(i.resolution, "640×360")
        XCTAssertEqual(i.fps ?? 0, 25, accuracy: 0.01)
        XCTAssertEqual(i.duration ?? 0, 2, accuracy: 0.1)
        XCTAssertEqual(i.frames, 50)
        XCTAssertEqual(i.timecode, "01:00:00:00")
        XCTAssertEqual(i.audioChannels, 1)
        XCTAssertEqual(i.thumbnails.count, 3)
        XCTAssertNotNil(NSImage(data: i.thumbnails[0]))
    }

    /// Sony's XAVC in MP4 is named as the camera names it, with sampling and depth: an FX5's
    /// XAVC S-I HD was reported as "H.264" (2026-12-17).
    func testXAVCIsNamedPrecisely() {
        func codec(_ profile: String, _ pix: String, brand: String?, name: String = "h264", long: String = "H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10") -> String? {
            var j: [String: Any] = ["streams": [["codec_type": "video", "codec_name": name, "codec_long_name": long, "profile": profile, "pix_fmt": pix,
                                                  "bits_per_raw_sample": "10", "width": 1920, "height": 1080, "r_frame_rate": "25/1"]]]
            if let brand { j["format"] = ["duration": "13.44", "tags": ["major_brand": brand]] }
            var i = ClipInfo(path: "x", size: 0)
            ClipAnalyzer.apply(ffprobe: j, to: &i)
            return i.codec
        }
        XCTAssertEqual(codec("High 4:2:2 Intra", "yuv422p10le", brand: "XAVC"), "XAVC S-I 4:2:2 10-bit")
        XCTAssertEqual(codec("High 4:2:2", "yuv422p10le", brand: "XAVC"), "XAVC S 4:2:2 10-bit")
        XCTAssertEqual(codec("Main 4:2:2 10", "yuv422p10le", brand: "XAVC", name: "hevc", long: "H.265 / HEVC (High Efficiency Video Coding)"), "XAVC HS 4:2:2 10-bit")
        XCTAssertEqual(codec("High", "yuv420p", brand: "mp42"), "H.264 High 4:2:0 8-bit")
        XCTAssertEqual(ClipAnalyzer.sampling(pixelFormat: "yuv444p12le"), "4:4:4 12-bit")
        XCTAssertNil(ClipAnalyzer.sampling(pixelFormat: "rgb48le"))
    }

    func testAVFoundationFallback() {
        let (p, f) = (ClipAnalyzer.ffprobe, ClipAnalyzer.ffmpeg)
        ClipAnalyzer.ffprobe = nil; ClipAnalyzer.ffmpeg = nil
        defer { ClipAnalyzer.ffprobe = p; ClipAnalyzer.ffmpeg = f }
        let i = ClipAnalyzer.analyze(root.appendingPathComponent("A001/Clip/A001C002.mp4"), relativePath: "Clip/A001C002.mp4")
        XCTAssertEqual(i.codec, "H.264")
        XCTAssertEqual(i.resolution, "640×360")
        XCTAssertEqual(i.duration ?? 0, 2, accuracy: 0.1)
        XCTAssertEqual(i.thumbnails.count, 3)
    }

    func testRawWithoutPluginIsListedWithANote() {
        let i = ClipAnalyzer.analyze(root.appendingPathComponent("A001/Clip/A001C003.braw"), relativePath: "Clip/A001C003.braw")
        XCTAssertTrue(i.thumbnails.isEmpty)
        XCTAssertEqual(i.note, "BRAW: install the Blackmagic RAW plugin (Plugins/braw); see RAW tools in AlphaReplica")
    }

    func testPictureReportInCertificate() throws {
        var o = CopyOptions(); o.algorithms = [.xxh128]
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: root.appendingPathComponent("A001"), destinations: [root.appendingPathComponent("RAID/A001")], options: o))
        XCTAssertTrue(r.isSealed)
        var cert = Certificate(result: r, options: o, project: ProjectInfo(name: "Test", shootDay: "DAY01"), card: "A001", info: nil, reportNumber: "0001")
        let dest = r.destinations[0].url
        cert.clips = ClipAnalyzer.clips(in: dest, paths: Array(r.sourceHashes.keys)).map { ClipAnalyzer.analyze(dest.appendingPathComponent($0), relativePath: $0) }
        XCTAssertEqual(cert.clips.map(\.path), ["Clip/A001C001.mov", "Clip/A001C002.mp4", "Clip/A001C003.braw"])
        let w = try cert.write(to: root.appendingPathComponent("Reports"))
        let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(w.pdf)))
        XCTAssertEqual(pdf.pageCount, 2)
        let page2 = pdf.page(at: 1)?.string ?? ""
        XCTAssertTrue(page2.contains("PICTURE REPORT"))
        XCTAssertTrue(page2.contains("TC 01:00:00:00"))
        XCTAssertTrue(page2.contains("Blackmagic RAW plugin"), page2)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: w.json)) as! [String: Any]
        XCTAssertEqual((json["clips"] as? [[String: Any]])?.first?["codec"] as? String, "ProRes Standard")
        XCTAssertNil((json["clips"] as? [[String: Any]])?.first?["thumbnails"], "stills stay out of the JSON")
    }
}
