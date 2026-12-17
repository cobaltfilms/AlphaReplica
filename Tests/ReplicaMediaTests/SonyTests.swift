import XCTest
import CoreGraphics
import ImageIO
@testable import ReplicaMedia

/// Sony clips: the camera's XML beside each clip, and X-OCN through RAW Viewer's rawexporter.
/// Everything here is made up and written to a temporary folder; the real check runs only on a clip
/// named by ALPHAREPLICA_XOCN_CLIP with RAW Viewer installed (Sony's clips never enter the repository).
final class SonyTests: XCTestCase {
    var root: URL!
    var saved: [MediaProvider] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-sony-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        saved = MediaProviders.all
    }

    override func tearDownWithError() throws {
        MediaProviders.all = saved
        try? FileManager.default.removeItem(at: root)
    }

    /// A VENICE-style document (CameraAttributes, no Device element).
    static func veniceXML(codec: String = "F55_X-OCN_LT_8192_4320") -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="no" ?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.00" xmlns:lib="urn:schemas-professionalDisc:lib:ver.2.00">
          <Duration value="240"/>
          <LtcChangeTable tcFps="24">
            <LtcChange frameCount="0" status="increment" value="15304210"/>
            <LtcChange frameCount="239" status="end" value="14394210"/>
          </LtcChangeTable>
          <VideoFormat>
            <VideoRecPort port="MXF"/>
            <VideoFrame captureFps="24p" formatFps="24p" videoCodec="\(codec)"/>
            <VideoLayout aspectRatio="256:135" numOfVerticalLine="4320" pixel="8192" pixelAspect="1:1"/>
          </VideoFormat>
          <AudioFormat numOfChannel="4"/>
          <AcquisitionRecord>
            <Group name="LensUnitMetadataSet">
              <Item name="IrisTNumber" value="2.80"/>
              <Item name="LensZoomActualFocalLength" value="40.00mm"/>
            </Group>
            <Group name="CameraUnitMetadataSet">
              <Item name="ExposureIndexOfPhotoMeter" value="800"/>
              <Item name="NeutralDensityFilterWheelSetting" value="4"/>
              <Item name="ShutterSpeed_Angle" value="180.00deg"/>
              <Item name="ISOSensitivity" value="800"/>
              <Item name="WhiteBalance" value="5600"/>
              <Item name="TintCorrection" value="0"/>
              <Item name="CaptureGammaEquation" value="s-log3-cine"/>
              <Item name="CaptureColorPrimaries" value="s-gamut3-cine"/>
              <Item name="CameraAttributes" value="MPC-3628 0001234 Version1.00"/>
            </Group>
          </AcquisitionRecord>
        </NonRealTimeMeta>
        """
    }

    func testVeniceXML() throws {
        let i = try XCTUnwrap(SonyClipXML.parse(Data(Self.veniceXML().utf8), clipName: "A001C001_250101AB.mxf"))
        XCTAssertEqual(i.codec, "X-OCN LT")
        XCTAssertEqual(i.width, 8192)
        XCTAssertEqual(i.height, 4320)
        XCTAssertEqual(i.fps, 24)
        XCTAssertEqual(i.duration, 10)
        XCTAssertEqual(i.timecode, "10:42:30:15")
        XCTAssertEqual(i.audioChannels, 4)
        XCTAssertEqual(i.camera["camera"], "VENICE 2")
        XCTAssertEqual(i.camera["serial"], "0001234")
        XCTAssertEqual(i.camera["iso"], "800")
        XCTAssertEqual(i.camera["wb"], "5600")
        XCTAssertEqual(i.camera["tint"], "0")
        XCTAssertEqual(i.camera["focal"], "40mm")
        XCTAssertEqual(i.camera["shutter"], "180°")
        XCTAssertEqual(i.camera["tstop"], "T2.8")
        XCTAssertEqual(i.camera["nd"], "1/4")
        XCTAssertEqual(i.camera["sensorFps"], "24")
        XCTAssertEqual(i.camera["gamma"], "S-Gamut3.Cine / S-Log3")
        XCTAssertEqual(i.cameraLine, "VENICE 2 · EI 800 · 5600K · 40mm · 180° · S-Gamut3.Cine / S-Log3")
    }

    /// Device and Lens elements name the camera and lens when the document has them.
    func testDeviceAndLensElements() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.00">
          <Duration value="48"/>
          <LtcChangeTable tcFps="24"><LtcChange frameCount="0" status="increment" value="00000001"/></LtcChangeTable>
          <VideoFormat><VideoFrame videoCodec="AVC_3840_2160_HP@L51" captureFps="23.98p" formatFps="23.98p"/>
            <VideoLayout pixel="3840" numOfVerticalLine="2160" aspectRatio="16:9"/></VideoFormat>
          <Device manufacturer="Sony" modelName="TEST-CAM" serialNo="9990001"/>
          <Lens modelName="Test Zoom 24-70mm"/>
        </NonRealTimeMeta>
        """
        let i = try XCTUnwrap(SonyClipXML.parse(Data(xml.utf8)))
        XCTAssertEqual(i.codec, "AVC HP@L51")
        XCTAssertEqual(i.fps ?? 0, 24000.0 / 1001, accuracy: 0.0001)
        XCTAssertEqual(i.duration ?? 0, 48 * 1001 / 24000.0, accuracy: 0.0001)
        XCTAssertEqual(i.timecode, "01:00:00:00")
        XCTAssertEqual(i.camera["camera"], "TEST-CAM")
        XCTAssertEqual(i.camera["serial"], "9990001")
        XCTAssertEqual(i.camera["lens"], "Test Zoom 24-70mm")
    }

    func testOtherDocumentsAreNotSony() {
        XCTAssertNil(SonyClipXML.parse(Data("<Other><Item name=\"WhiteBalance\" value=\"5600\"/></Other>".utf8)))
        XCTAssertNil(SonyClipXML.parse(Data("not xml".utf8)))
    }

    func testTimecodeRatesAndCodecs() {
        XCTAssertEqual(SonyClipXML.timecode("04104808"), "08:48:10:04")
        XCTAssertEqual(SonyClipXML.timecode("40000001"), "01:00:00;00", "drop-frame flag")
        XCTAssertNil(SonyClipXML.timecode("zz"))
        XCTAssertNil(SonyClipXML.timecode("0A000010"), "not BCD")
        XCTAssertNil(SonyClipXML.timecode("00000025"), "hour 25")
        XCTAssertEqual(SonyClipXML.rate("25p"), 25)
        XCTAssertEqual(SonyClipXML.rate("59.94i") ?? 0, 60000.0 / 1001, accuracy: 0.0001)
        XCTAssertNil(SonyClipXML.rate("p"))
        XCTAssertEqual(SonyClipXML.codecName("F55_X-OCN_XT_8192_4320"), "X-OCN XT")
        XCTAssertEqual(SonyClipXML.codecName("ProRes4444_4096_2160"), "ProRes 4444")
        XCTAssertEqual(SonyClipXML.trimNumber("6.90"), "6.9")
        XCTAssertEqual(SonyClipXML.trimNumber("0.00000"), "0")
        XCTAssertEqual(SonyRAWViewerProvider.frames("00:00:15:00", fps: 24), 360)
        XCTAssert(SonyRAWViewerProvider.outputSize(width: 8192, height: 4320) == (2048, 1080))
        XCTAssert(SonyRAWViewerProvider.outputSize(width: 3840, height: 2160) == (1920, 1080))
    }

    /// Without RAW Viewer, an X-OCN clip still gets its codec, camera settings and a hint, from the XML.
    func testAnalyzerReadsTheXMLBesideTheClip() throws {
        MediaProviders.all = []
        let clip = root.appendingPathComponent("A001C001_250101AB.mxf")
        try Data(repeating: 0x5A, count: 4096).write(to: clip)
        XCTAssertNil(SonyClipXML.sidecar(for: clip))
        try Self.veniceXML().write(to: root.appendingPathComponent("A001C001_250101ABM01.XML"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(SonyClipXML.sidecar(for: clip))
        let info = ClipAnalyzer.analyze(clip, relativePath: "Clip/A001C001_250101AB.mxf", stills: 1)
        XCTAssertEqual(info.codec, "X-OCN LT")
        XCTAssertEqual(info.width, 8192)
        XCTAssertEqual(info.timecode, "10:42:30:15")
        XCTAssertEqual(info.camera["iso"], "800")
        XCTAssertTrue(info.thumbnails.isEmpty)
        XCTAssertTrue(info.note?.contains("Sony RAW Viewer") == true, info.note ?? "")
        XCTAssertTrue(info.source?.contains("Sony XML") == true, info.source ?? "")
    }

    // MARK: RAW Viewer, played by a script that answers like rawexporter

    /// A 16-bit RGB DPX like rawexporter's, filled with one colour.
    static func dpx(width: Int, height: Int, rgb: (UInt16, UInt16, UInt16)) -> Data {
        var d = Data(count: 2048)
        func put32(_ o: Int, _ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { d.replaceSubrange(o..<o + 4, with: $0) } }
        d.replaceSubrange(0..<4, with: Data("SDPX".utf8))
        put32(4, 2048); put32(16, UInt32(2048 + width * height * 6)); put32(772, UInt32(width)); put32(776, UInt32(height))
        d[800] = 50; d[803] = 16
        var px = Data(capacity: width * height * 6)
        for _ in 0..<(width * height) { for c in [rgb.0, rgb.1, rgb.2] { withUnsafeBytes(of: c.bigEndian) { px.append(contentsOf: $0) } } }
        return d + px
    }

    func standIn(log: URL) throws -> URL {
        let frame = root.appendingPathComponent("frame.dpx")
        try Self.dpx(width: 64, height: 34, rgb: (0xFFFF, 0, 0)).write(to: frame)
        let exe = root.appendingPathComponent("rawexporter")
        try """
        #!/bin/bash
        echo "$@" >> "\(log.path)"
        for a in "$@"; do if [ "$a" = --metalist ]; then
          printf 'Start:\\t10:00:00:00\\nDuration:\\t00:00:02:00\\nDrop Frame:\\tNDF\\nCamera:\\tVENICE 2/CineAltaV 2\\nVideo Codec:\\tX-OCN ST\\n'
          printf 'Resolution:\\t8192x4320\\nFormat FPS:\\t24p\\nCapture FPS:\\t24p\\nNumber of Audio Channels:\\t4\\nExposure Index:\\t800\\n'
          printf 'ISO Sensitivity:\\t800\\nWhite Balance:\\t4300\\nTint Correction:\\t0.00000\\nShutter Speed Angle:\\t172.80deg\\n'
          printf 'Camera Attributes:\\tMPC-3628 0001234 Version1.00\\nLens Zoom Actual Focal Length:\\t35mm\\nIris T-Number:\\t2\\nUser Frame Line1:\\t\\n'
          exit 0
        fi; done
        dir=""; name=""
        while [ $# -gt 0 ]; do case "$1" in -D) dir="$2"; shift;; -O) name="$2"; shift;; esac; shift; done
        cp "\(frame.path)" "$dir/$name.00000.dpx"
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        return exe
    }

    func testRAWViewerProvider() throws {
        let log = root.appendingPathComponent("calls.log")
        let p = SonyRAWViewerProvider(tool: try standIn(log: log))
        let clip = root.appendingPathComponent("A001C002_250101CD.mxf")
        try Data(repeating: 1, count: 64).write(to: clip)
        let info = try XCTUnwrap(p.probe(clip))
        XCTAssertEqual(info.codec, "X-OCN ST")
        XCTAssertEqual(info.width, 8192)
        XCTAssertEqual(info.fps, 24)
        XCTAssertEqual(info.duration, 2)
        XCTAssertEqual(info.timecode, "10:00:00:00")
        XCTAssertEqual(info.camera["camera"], "VENICE 2")
        XCTAssertEqual(info.camera["serial"], "0001234")
        XCTAssertEqual(info.camera["wb"], "4300")
        XCTAssertEqual(info.camera["shutter"], "172.8°")
        XCTAssertEqual(info.camera["tstop"], "T2")
        XCTAssertFalse(p.metadata(clip).contains { $0.key == "User Frame Line1" }, "empty values are left out")

        let jpeg = try XCTUnwrap(p.still(clip, at: 1, info: info, maxEdge: 32))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        let img = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(img.width, 32)
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("--in 24 --duration 1 -V DPX"), calls)
        XCTAssertTrue(calls.contains("--width 2048 --height 1080"), calls)

        // A clip whose XML names another codec is left to ffmpeg, without running the tool.
        let prores = root.appendingPathComponent("A001C003_250101EF.mxf")
        try Data(repeating: 1, count: 64).write(to: prores)
        try Self.veniceXML(codec: "ProRes4444_4096_2160").write(to: root.appendingPathComponent("A001C003_250101EFM01.xml"), atomically: true, encoding: .utf8)
        let before = try String(contentsOf: log, encoding: .utf8)
        XCTAssertNil(p.probe(prores))
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), before)
    }

    /// A camera newer than the installed RAW Viewer: rawexporter refuses the clip whatever is asked
    /// (FX5 X-OCN C2 with RAW Viewer 5.3.0, 2026-12-17). The report says why, not "no picture".
    func testRAWViewerRefusalIsSaid() {
        let out = "version : 5.3.0.03130\nfailed : [this resolution is not supported]\n"
        XCTAssertEqual(SonyRAWViewerProvider.failureNote(out, version: "5.3.0", camera: "ILME-FX5"),
                       "Sony RAW Viewer 5.3.0 cannot decode this clip (“this resolution is not supported”): the ILME-FX5's X-OCN needs a newer RAW Viewer; see RAW tools in AlphaReplica")
        XCTAssertEqual(SonyRAWViewerProvider.failureNote("failed : [cannot open]", version: nil, camera: nil), "Sony RAW Viewer gave no picture: “cannot open”")
        XCTAssertNil(SonyRAWViewerProvider.failureNote("done", version: "5.3.0", camera: nil))
    }

    func testColourNames() {
        XCTAssertEqual(SonyClipXML.colourName("s-gamut3-cine"), "S-Gamut3.Cine")
        XCTAssertEqual(SonyClipXML.colourName("s-log3-cine"), "S-Log3")
        XCTAssertEqual(SonyClipXML.colourName("rec709"), "Rec.709")
        XCTAssertEqual(SonyClipXML.colourName("something-new"), "something-new")
    }

    func testDPXReader() throws {
        let url = root.appendingPathComponent("red.dpx")
        try Self.dpx(width: 40, height: 20, rgb: (0xFFFF, 0x8000, 0)).write(to: url)
        let img = try XCTUnwrap(DPX.image(at: url))
        XCTAssertEqual(img.width, 40)
        XCTAssertEqual(img.height, 20)
        let small = try XCTUnwrap(DPX.scaled(img, maxEdge: 10))
        XCTAssertEqual(small.width, 10)
        let px = try XCTUnwrap(small.dataProvider?.data as Data?)
        XCTAssertEqual(px[0], 255)
        XCTAssertEqual(Double(px[1]), 128, accuracy: 2)
        XCTAssertEqual(px[2], 0)
        try Data("not a dpx".utf8).write(to: url)
        XCTAssertNil(DPX.image(at: url))
    }

    func testOnlyRAWViewerSignedBySonyIsUsed() throws {
        let exe = try standIn(log: root.appendingPathComponent("calls.log"))
        let other = MediaTools.Signature(valid: true, developerID: true, teamID: "AAAAAAAAAA", signer: "Developer ID Application: Someone Else (AAAAAAAAAA)")
        let sony = MediaTools.Signature(valid: true, developerID: true, teamID: SonyRAWViewerProvider.sonyTeam, signer: "Developer ID Application: Sony Corporation (VH49J2FYHE)")
        XCTAssertEqual(SonyRAWViewerProvider.find(at: exe, checkSignature: { _ in sony }), .ready(exe))
        guard case .refused(_, let why) = SonyRAWViewerProvider.find(at: exe, checkSignature: { _ in other }) else { return XCTFail() }
        XCTAssertTrue(why.contains("not signed by Sony (Someone Else)"), why)
        if case .ready = SonyRAWViewerProvider.find(at: exe) { XCTFail("an unsigned script passed") }
        XCTAssertEqual(SonyRAWViewerProvider.find(at: root.appendingPathComponent("none")), .missing)
    }

    /// The real thing, on a clip given by ALPHAREPLICA_XOCN_CLIP, with RAW Viewer installed.
    func testRealXOCNClip() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHAREPLICA_XOCN_CLIP"] else { throw XCTSkip("ALPHAREPLICA_XOCN_CLIP not set") }
        let p = SonyRAWViewerProvider()
        guard p.isAvailable else { throw XCTSkip("RAW Viewer not installed (or not signed by Sony)") }
        let clip = URL(fileURLWithPath: path)
        let info = try XCTUnwrap(p.probe(clip))
        XCTAssertTrue(info.codec?.hasPrefix("X-OCN") == true)
        XCTAssertGreaterThan(info.width ?? 0, 0)
        XCTAssertGreaterThan(info.fps ?? 0, 0)
        XCTAssertNotNil(info.camera["camera"])
        let still = try XCTUnwrap(p.still(clip, at: 1, info: info, maxEdge: 480))
        XCTAssertEqual(Array(still.prefix(2)), [0xFF, 0xD8])
        MediaProviders.all = [p]
        let analyzed = ClipAnalyzer.analyze(clip, relativePath: clip.lastPathComponent, stills: 1)
        XCTAssertEqual(analyzed.thumbnails.count, 1)
        XCTAssertEqual(analyzed.source, "Sony RAW Viewer")
    }
}
