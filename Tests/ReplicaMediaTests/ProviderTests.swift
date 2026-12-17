import XCTest
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
@testable import ReplicaMedia

/// Plugins and vendor tools are separate programs; here they are small shell scripts
/// that behave like the documented interfaces, so the plumbing and parsing are tested
/// without the vendors' software.
final class ProviderTests: XCTestCase {
    var root: URL!
    var saved: [MediaProvider] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-prov-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        saved = MediaProviders.all
        try image(type: .jpeg).write(to: root.appendingPathComponent("frame.jpg"))
        try image(type: .tiff).write(to: root.appendingPathComponent("frame.tif"))
    }
    override func tearDownWithError() throws { MediaProviders.all = saved; try? FileManager.default.removeItem(at: root) }

    func image(type: UTType) throws -> Data {
        let ctx = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        let d = NSMutableData()
        let dest = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
        return d as Data
    }

    func script(_ name: String, _ body: String) throws -> URL {
        let u = root.appendingPathComponent(name)
        try ("#!/bin/bash\n" + body).write(to: u, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
        return u
    }

    func testExternalPluginProtocol() throws {
        let dir = root.appendingPathComponent("Plugins/braw")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"id":"braw","name":"Blackmagic RAW","extensions":["braw"],"executable":"braw-replica","protocol":1}"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let exe = dir.appendingPathComponent("braw-replica")
        try """
        #!/bin/bash
        if [ "$1" = probe ]; then
          echo '{"codec":"Blackmagic RAW 5:1","width":6144,"height":3456,"fps":24,"frames":48,"timecode":"10:00:00:00","audioChannels":2,"camera":{"camera":"URSA Cine 12K","iso":800,"wb":"5600","lens":"Zeiss 35mm"}}'
        elif [ "$1" = still ]; then
          while [ $# -gt 0 ]; do [ "$1" = --out ] && cp "\(root.appendingPathComponent("frame.jpg").path)" "$2"; shift; done
        else exit 2; fi
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        let plugins = ExternalPlugin.discover(in: root.appendingPathComponent("Plugins"))
        XCTAssertEqual(plugins.map(\.id), ["braw"])
        MediaProviders.all = plugins
        let clip = root.appendingPathComponent("A001_C001.braw")
        try Data(repeating: 0, count: 100).write(to: clip)
        let i = ClipAnalyzer.analyze(clip, relativePath: "A001_C001.braw")
        XCTAssertEqual(i.codec, "Blackmagic RAW 5:1")
        XCTAssertEqual(i.resolution, "6144×3456")
        XCTAssertEqual(i.duration ?? 0, 2, accuracy: 0.01)
        XCTAssertEqual(i.timecode, "10:00:00:00")
        XCTAssertEqual(i.thumbnails.count, 3)
        XCTAssertEqual(i.source, "Blackmagic RAW")
        XCTAssertEqual(i.cameraLine, "URSA Cine 12K · EI 800 · 5600K · Zeiss 35mm")
        XCTAssertNil(i.note)
    }

    func testREDline() throws {
        let fake = try script("REDline", """
        out=""; for a in "$@"; do :; done
        if [[ " $* " == *" --printMeta 1 "* ]]; then
          echo "[12-01-15-08-12-555526]<0x206c9be00> REDline Build 65.2.1   64bit Public Release"
          echo "Clip Name: A001_C002_0512AB"
          echo "Camera Model: V-RAPTOR [X] 8K VV"
          echo "Frame Width: 8192"
          echo "Frame Height: 4320"
          echo "Record FPS: 23.976"
          echo "Total Frames: 240"
          echo "Abs TC: 14:22:10:05"
          echo "ISO: 800"
          echo "Kelvin: 5600"
          echo "Lens: Canon CN-E 50mm"
          echo "Shutter (deg): 180.0"
          exit 0
        fi
        dir=""; prev=""; for a in "$@"; do [ "$prev" = --outDir ] && dir="$a"; prev="$a"; done
        cp "\(root.appendingPathComponent("frame.jpg").path)" "$dir/still.000120.jpg"
        """)
        MediaProviders.all = [REDlineProvider(tool: fake)]
        let clip = root.appendingPathComponent("A001_C002_0512AB_001.R3D")
        try Data(repeating: 0, count: 100).write(to: clip)
        let i = ClipAnalyzer.analyze(clip, relativePath: "A001_C002_0512AB.RDC/A001_C002_0512AB_001.R3D")
        XCTAssertEqual(i.codec, "REDCODE RAW")
        XCTAssertEqual(i.resolution, "8192×4320")
        XCTAssertEqual(i.fps ?? 0, 23.976, accuracy: 0.001)
        XCTAssertEqual(i.frames, 240)
        XCTAssertEqual(i.timecode, "14:22:10:05")
        XCTAssertEqual(i.thumbnails.count, 3)
        XCTAssertEqual(i.camera["camera"], "V-RAPTOR [X] 8K VV")
        XCTAssertEqual(i.camera["shutter"], "180.0")
        XCTAssertEqual(i.source, "REDline")
    }

    func testARRIReferenceTool() throws {
        let fake = try script("art-cmd", """
        mode="$1"; shift; out=""; prev=""
        for a in "$@"; do [ "$prev" = --output ] && out="$a"; prev="$a"; done
        if [ "$mode" = export ]; then
          printf 'Frame Line,Camera Model,Exposure Index ASA,White Balance,Lens Model,Shutter Angle,Project Fps,Image Width,Image Height,Master TC\\n0,ALEXA 35,800,5600,Signature Prime 35,172.8,25,4608,3164,10:12:00:00\\n' > "$out"
        elif [ "$mode" = process ]; then
          d=$(dirname "$out"); cp "\(root.appendingPathComponent("frame.tif").path)" "$d/0000000.tif"
        fi
        """)
        MediaProviders.all = [ARRIReferenceToolProvider(tool: fake)]
        let clip = root.appendingPathComponent("A_0001C001_240504_104800_a12NR.mxf")
        try Data(repeating: 0, count: 100).write(to: clip)
        let i = ClipAnalyzer.analyze(clip, relativePath: "A_0001_12NR/A_0001C001_240504_104800_a12NR.mxf")
        XCTAssertEqual(i.codec, "ARRIRAW")
        XCTAssertEqual(i.resolution, "4608×3164")
        XCTAssertEqual(i.timecode, "10:12:00:00")
        XCTAssertEqual(i.camera["iso"], "800")
        XCTAssertEqual(i.cameraLine, "ALEXA 35 · EI 800 · 5600K · Signature Prime 35 · 172.8°")
        XCTAssertEqual(i.source, "ARRI Reference Tool")
        // Without duration (fake file, no ffprobe answer) there are no stills, but the metadata is there.
        XCTAssertTrue(ARRIReferenceToolProvider.isARRIClip(URL(fileURLWithPath: "A_0001C001_240504_104800_h12NR.mxf")))
        XCTAssertTrue(ARRIReferenceToolProvider.isARRIClip(URL(fileURLWithPath: "A001C001_160101_R1AB.mxf")))
        XCTAssertTrue(ARRIReferenceToolProvider.isARRIClip(URL(fileURLWithPath: "DW0001C001_251020_111956_c1I7H.mxf")), "two-letter camera index")
        XCTAssertFalse(ARRIReferenceToolProvider.isARRIClip(URL(fileURLWithPath: "53f66c85-7cd2-4d36-a4ae-ccf43982f00c_audio.mxf")))
        // A still request goes through art-cmd's process mode.
        var withRate = i; withRate.fps = 25
        XCTAssertNotNil(ARRIReferenceToolProvider(tool: fake).still(clip, at: 1, info: withRate, maxEdge: 480))
    }

    /// art-cmd 1.1.1 as it really answers (checked on an ALEXA 35 HDE clip, 2026-12-17): a CSV separated
    /// by semicolons, keys named by path, one row per frame, and the clip's length only when the whole
    /// clip is exported. It was read as nothing at all: the HDE reports had no pictures.
    func testARRIReferenceTool11Export() throws {
        let fake = try script("art-cmd", """
        mode="$1"; shift; out=""; prev=""; dur=""
        for a in "$@"; do [ "$prev" = --output ] && out="$a"; [ "$prev" = --duration ] && dur="$a"; prev="$a"; done
        if [ "$mode" = export ]; then
          n=165; [ -n "$dur" ] && n="$dur"
          printf 'checksumDynamic/checksumValue;frameNo;lensState/lensFocalLength;sensorState/exposureIndex;sensorState/exposureTime;sensorState/sensorSampleRate;timecode;whiteBalance/colorTemperature;whiteBalance/whiteBalanceTint;cameraDevice/cameraModel;clipInfo/clipDuration;imageSize/displayRect/width;imageSize/storedSize/height;imageSize/storedSize/width;lensDevice/lensModel;projectRate/timebase;sensorDevice/sensorDimensions/width\n' > "$out"
          i=0; while [ $i -lt 3 ]; do printf 'SVebfw==;%d;64968;800;1/50;24/1;13:23:05:17;5600;0.0;ARRI ALEXA 35;%d;2048;1152;2048;ARRI SZ65-300 T2.8;24/1;27.989999771118164\n' $i $n >> "$out"; i=$((i+1)); done
        elif [ "$mode" = process ]; then
          d=$(dirname "$out"); cp "\(root.appendingPathComponent("frame.tif").path)" "$d/0000000.tif"
        fi
        """)
        MediaProviders.all = [ARRIReferenceToolProvider(tool: fake)]
        let clip = root.appendingPathComponent("DW0001C021_251020_132307_h1I7H.mxf")
        try Data(repeating: 0, count: 100).write(to: clip)
        let i = ClipAnalyzer.analyze(clip, relativePath: "DW0001_1I7H/DW0001C021_251020_132307_h1I7H.mxf")
        XCTAssertEqual(i.codec, "ARRIRAW HDE")
        XCTAssertEqual(i.resolution, "2048×1152")
        XCTAssertEqual(i.fps, 24)
        XCTAssertEqual(i.frames, 165)
        XCTAssertEqual(i.timecode, "13:23:05:17")
        XCTAssertEqual(i.cameraLine, "ARRI ALEXA 35 · EI 800 · 5600K · ARRI SZ65-300 T2.8 · 65 mm · 1/50 s")
        XCTAssertEqual(i.thumbnails.count, 3, i.note ?? "")
        XCTAssertNil(i.note)
    }

    func testNoProviderGivesAnInstallHint() {
        MediaProviders.all = []
        let clip = root.appendingPathComponent("X.R3D")
        try? Data(repeating: 0, count: 10).write(to: clip)
        XCTAssertEqual(ClipAnalyzer.analyze(clip, relativePath: "X.R3D").note, "R3D: install REDCINE-X PRO (it provides REDline); see RAW tools in AlphaReplica")
    }

    func testParsingHelpers() {
        let kv = Tool.keyValues("[12-01-15]<0x1> Frame Width: 8192\nnot a pair\nISO : 800\n")
        XCTAssertEqual(kv["Frame Width"], "8192")
        XCTAssertEqual(kv["ISO"], "800")
        XCTAssertEqual(Tool.csvFirstRow("a,\"b,c\",d\n1,\"2,3\",4\n")["b,c"], "2,3")
        XCTAssertEqual(Tool.csvFirstRow("a/x;b;c\n1;2,5;3\n4;5;6\n")["b"], "2,5")
        XCTAssertEqual(Tool.number("23.976 fps"), 23.976)
        XCTAssertEqual(Tool.number("24000/1001")!, 23.976, accuracy: 0.001)
    }
}

final class ARRIHDETests: XCTestCase {
    func testNamesAndInvocation() throws {
        XCTAssertTrue(ARRIHDE.isNewStyleARRIRAW("A_0001C001_240504_104800_a12NR.mxf"))
        XCTAssertFalse(ARRIHDE.isNewStyleARRIRAW("A_0001C001_240504_104800_h12NR.mxf"), "already HDE")
        XCTAssertFalse(ARRIHDE.isNewStyleARRIRAW("A001C001_160101_R1AB.mxf"), "old style is not supported by the transcoder")
        XCTAssertTrue(ARRIHDE.isNewStyleARRIRAW("DW0001C001_251020_111956_a1I7H.mxf"), "two-letter camera index")
        XCTAssertFalse(ARRIHDE.isNewStyleARRIRAW("DW0001C001_251020_111956_c1I7H.mxf"), "ARRICORE cannot become HDE")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-hde-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("RAID/A_0001_12NR")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: input.appendingPathComponent("A_0001C001_240504_104800_a12NR.mxf"))
        // A fake transcoder that behaves like the documented CLI: -i folder -o folder, renames a→h.
        let fake = root.appendingPathComponent("arrirawhde")
        try """
        #!/bin/bash
        args="$*"; in=""; out=""; rep=""; prev=""
        for a in "$@"; do case "$prev" in -i) in="$a";; -o) out="$a";; -r) rep="$a";; esac; prev="$a"; done
        echo "args: $args"
        for f in "$in"/*_a*.mxf; do b=$(basename "$f"); n="${b/_a/_h}"; cp "$f" "$out/$n"; echo "encoded $n"; done
        echo '{"clips":1}' > "$rep"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var lines: [String] = []
        let out = root.appendingPathComponent("RAID/A_0001_12NR_HDE")
        let r = ARRIHDE.encode(input: input, output: out, tool: fake) { lines.append($0) }
        XCTAssertTrue(r.ok, r.output)
        XCTAssertTrue(r.output.contains("args: -v -c m2-xxh128 -r \(out.path)_report.json -i \(input.path) -o \(out.path)"), r.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("A_0001C001_240504_104800_h12NR.mxf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.report.path))
        XCTAssertTrue(lines.contains { $0.contains("encoded") })
        XCTAssertFalse(r.blockedByGatekeeper)
    }
}

/// Security review L2: plugins and tools come only from where they are expected.
final class ToolPlacementTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-l2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func plugin(_ folder: String, executable: String) throws -> URL {
        let dir = root.appendingPathComponent("Plugins/\(folder)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"id":"\#(folder)","name":"\#(folder)","extensions":["xyz"],"executable":"\#(executable)","protocol":1}"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return dir
    }

    func exe(_ u: URL, mode: Int = 0o755) throws {
        try "#!/bin/bash\nexit 0\n".write(to: u, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: u.path)
    }

    /// The reviewer's finding: "executable":"../../x" ran a program from anywhere.
    func testPluginExecutableMustLiveInItsFolder() throws {
        try exe(root.appendingPathComponent("outside-tool"))
        _ = try plugin("escape", executable: "../../outside-tool")
        _ = try plugin("absolute", executable: root.appendingPathComponent("outside-tool").path)
        let linked = try plugin("linked", executable: "tool")
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("tool"), withDestinationURL: root.appendingPathComponent("outside-tool"))
        let shared = try plugin("shared", executable: "tool")
        try exe(shared.appendingPathComponent("tool"), mode: 0o777)
        let good = try plugin("good", executable: "tool")
        try exe(good.appendingPathComponent("tool"))

        let s = ExternalPlugin.scan(root.appendingPathComponent("Plugins"))
        XCTAssertEqual(s.plugins.map(\.id), ["good"])
        XCTAssertEqual(Set(s.refused.map(\.folder)), ["escape", "absolute", "linked", "shared"])
        XCTAssertEqual(ExternalPlugin.discover(in: root.appendingPathComponent("Plugins")).map(\.id), ["good"])
    }

    /// A tool is never found through $PATH.
    func testToolsAreNotLookedUpInPATH() throws {
        let name = "replica-l2-probe-\(UUID().uuidString.prefix(8))"
        try exe(root.appendingPathComponent(name))
        let saved = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", root.path + ":" + saved, 1)
        defer { setenv("PATH", saved, 1) }
        XCTAssertNil(Tool.locate([name]))
        XCTAssertNil(ClipAnalyzer.locate(name))
    }

    /// A tool that writes a log where it runs (art-cmd's art.log) writes it in a temporary folder.
    func testToolsRunInATemporaryFolder() throws {
        let pwd = root.appendingPathComponent("where")
        try "#!/bin/bash\npwd -P\n".write(to: pwd, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pwd.path)
        let (rc, out) = Tool.run(pwd, [])
        XCTAssertEqual(rc, 0)
        let ran = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(ran.hasSuffix(Tool.workingFolder.path), "\(ran)")  // pwd -P adds /private before /var
        XCTAssertNotEqual(ran, FileManager.default.currentDirectoryPath)
    }
}

/// Security review L6: a clip from a card may only make ffmpeg / AVFoundation read local files.
final class MediaInputRestrictionTests: XCTestCase {
    func testFFmpegOnlyOpensLocalFiles() {
        let u = URL(fileURLWithPath: "/Volumes/CARD/A001C001.mov")
        for args in [ClipAnalyzer.ffprobeArguments(u), ClipAnalyzer.stillArguments(u, at: 1, maxEdge: 480)] {
            let w = try! XCTUnwrap(args.firstIndex(of: "-protocol_whitelist"))
            XCTAssertEqual(args[w + 1], "file")
            XCTAssertLessThan(w, args.firstIndex(of: u.path)!, "the restriction applies to the clip's input")
        }
    }

    func testAVFoundationFollowsNoReferences() {
        // The asset is created with AVAssetReferenceRestrictions.forbidAll.
        let a = ClipAnalyzer.asset(URL(fileURLWithPath: "/nonexistent.mov"))
        XCTAssertEqual(a.url.path, "/nonexistent.mov")
        XCTAssertEqual(ClipAnalyzer.assetOptions[AVURLAssetReferenceRestrictionsKey] as? UInt, AVAssetReferenceRestrictions.forbidAll.rawValue)
    }
}
