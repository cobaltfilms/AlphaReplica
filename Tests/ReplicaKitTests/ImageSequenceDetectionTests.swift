import XCTest
@testable import ReplicaKit

/// What a source is said to hold when it holds image sequences: a sequence is one clip.
final class ImageSequenceDetectionTests: XCTestCase {
    func frames(_ folder: String, _ prefix: String, _ range: ClosedRange<Int>, _ ext: String, pad: Int = 7) -> [String] {
        range.map { folder + "/" + prefix + String(repeating: "0", count: max(0, pad - String($0).count)) + String($0) + "." + ext }
    }

    func testAScanDriveHoldsSequencesNotFiles() {
        let entries = ["SCAN/", "SCAN/REEL_01/", "SCAN/REEL_02/"] + frames("SCAN/REEL_01", "REEL_01.", 86400...88399, "dpx")
            + frames("SCAN/REEL_02", "REEL_02.", 1...1500, "DPX") + ["SCAN/REEL_01/REEL_01.wav"]
        let i = CardDetector.classify(volumeName: "SCANS_2026", entries: entries)
        XCTAssertEqual(i.kind, .generic)
        XCTAssertEqual(i.media, .data, "a drive, copied as it is")
        XCTAssertEqual(i.clipCount, 2)
        XCTAssertEqual(i.formatDescription, "Drive · 2 image sequences (DPX), 1 WAV")
    }

    func testCinemaDNGClipsAreCountedOnceEach() {
        var entries = ["A001/"]
        for clip in 1...3 {
            let name = "A001_C00\(clip)_1201XY"
            entries += ["A001/\(name)/"] + frames("A001/\(name)", name + "_", 0...239, "dng", pad: 6) + ["A001/\(name)/\(name).wav"]
        }
        entries.append("A001/A001_C004.mov")
        let i = CardDetector.classify(volumeName: "Untitled", entries: entries)
        XCTAssertEqual(i.media, .data)
        XCTAssertEqual(i.clipCount, 4, "three sequences of 240 frames and a movie, not 721 clips")
        XCTAssertEqual(i.formatDescription, "Drive · 1 clips, 3 image sequences (CinemaDNG), 3 WAV")
    }

    func testMixedRendersNameTheirFormats() {
        let entries = frames("VFX/sh010", "sh010.", 1001...1100, "exr", pad: 4) + frames("VFX/sh020", "sh020.", 1001...1100, "tif", pad: 4)
            + frames("VFX/sh030", "sh030.", 1001...1100, "png", pad: 4) + frames("VFX/sh040", "sh040.", 1001...1100, "j2c", pad: 4)
        let i = CardDetector.classify(volumeName: "VFX_PULL", entries: entries)
        XCTAssertEqual(i.clipCount, 4)
        XCTAssertEqual(i.formatDescription, "Drive · 4 image sequences (JPEG 2000, OpenEXR, PNG…)")
    }

    func testArriRawFramesAreClipsOfAnArriCard() {
        let entries = ["A001C001_261201_R1AB/", "A001C002_261201_R1AB/"]
            + frames("A001C001_261201_R1AB", "A001C001_261201_R1AB.", 0...99, "ari")
            + frames("A001C002_261201_R1AB", "A001C002_261201_R1AB.", 0...99, "ari")
        let i = CardDetector.classify(volumeName: "A001R1AB", entries: entries)
        XCTAssertEqual(i.kind, .arri)
        XCTAssertEqual(i.formatDescription, "ARRI · ARRIRAW .ari")
        XCTAssertEqual(i.clipCount, 2)
    }

    func testAPhotoCardStaysAPhotoCard() {
        let entries = ["DCIM/", "DCIM/100CANON/"] + frames("DCIM/100CANON", "IMG_", 1...300, "JPG", pad: 4) + frames("DCIM/100CANON", "IMG_", 1...300, "CR3", pad: 4)
        let i = CardDetector.classify(volumeName: "EOS_DIGITAL", entries: entries)
        XCTAssertEqual(i.kind, .photo)
        XCTAssertEqual(i.clipCount, 600)
        XCTAssertEqual(i.formatDescription, "Photos · DCIM")
    }

    func testCameraCardsAreUnchanged() {
        let sony = CardDetector.classify(volumeName: "A012_SXS", entries: ["XDROOT/", "XDROOT/Clip/", "XDROOT/Clip/A012C001_261201_R3KQ.MXF",
                                                                              "XDROOT/Clip/A012C002_261201_R3KQ.MXF", "XDROOT/MEDIAPRO.XML"])
        XCTAssertEqual(sony.kind, .sony)
        XCTAssertEqual(sony.clipCount, 2)
        let sound = CardDetector.classify(volumeName: "F8N", entries: ["FOLDER01/", "FOLDER01/261201_001.WAV", "FOLDER01/261201_002.WAV",
                                                                         "FOLDER01/261201_003.WAV", "FOLDER01/261201_004.WAV"])
        XCTAssertEqual(sound.kind, .sound)
        XCTAssertEqual(sound.clipCount, 4)
    }
}
