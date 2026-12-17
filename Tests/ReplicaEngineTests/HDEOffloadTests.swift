import XCTest
@testable import ReplicaEngine
import ReplicaMHL
import ReplicaHash

/// The HDE offload with a stand-in for ARRI's `arrirawhde` that behaves like it (measured with
/// 1.6.4 on 2026-12-09): one run writes every `-o` at once, `_a####.mxf` becomes `_h####.mxf`
/// (smaller), the other files of the folder are copied (the ALE with the HDE names, hidden files
/// too), each output folder gets an ASC MHL history, and the JSON report lists every clip.
/// `FAKE_HDE_MODE`: `corrupt-second` changes a clip on the second output after its MHL is
/// written; `fail` exits with status 3.
final class HDEOffloadTests: XCTestCase {
    var root: URL!
    var card: URL!
    var tool: URL!
    let fm = FileManager.default

    static let isARRIRAW: (String) -> Bool = { name in
        name.lowercased().range(of: #"^[a-z][a-z_]\d{4}c\d{3}_\d{6}_\d{6}_a[0-9a-z]{4}\.mxf$"#, options: .regularExpression) != nil
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("replica-hde-\(UUID().uuidString)")
        card = root.appendingPathComponent("CARD")
        let reel = card.appendingPathComponent("DW0001_1I7H")
        try fm.createDirectory(at: reel, withIntermediateDirectories: true)
        try Data(repeating: 0xA1, count: 300_000).write(to: reel.appendingPathComponent("DW0001C001_251020_111956_a1I7H.mxf"))
        try Data(repeating: 0xB2, count: 123_457).write(to: reel.appendingPathComponent("DW0001C002_251020_112357_a1I7H.mxf"))
        try Data("Name\tSource File\nDW0001C001_251020_111956_a1I7H\tDW0001C001_251020_111956_a1I7H.mxf\n".utf8)
            .write(to: reel.appendingPathComponent("DW0001_1I7H_AVID.ale"))
        try Data("junk".utf8).write(to: reel.appendingPathComponent("._DW0001C001_251020_111956_a1I7H.mxf"))
        try Data("<card/>".utf8).write(to: card.appendingPathComponent("CARDINFO.XML"))
        tool = root.appendingPathComponent("arrirawhde")
        try Self.fakeTool.write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        unsetenv("FAKE_HDE_MODE")
    }

    override func tearDownWithError() throws {
        unsetenv("FAKE_HDE_MODE")
        try? fm.removeItem(at: root)
    }

    func destinations(_ n: Int) -> [URL] {
        (1...n).map { root.appendingPathComponent("DEST\($0)/PROJECT/DAY01/CAMERA/DW0001_1I7H", isDirectory: true) }
    }

    func run(_ dests: [URL]) throws -> CopyResult {
        var o = CopyOptions()
        o.algorithms = [.md5]               // the stand-in hashes with md5 -q
        return try HDEOffloadEngine(tool: tool, isARRIRAW: Self.isARRIRAW).run(CopyJobSpec(source: card, destinations: dests, options: o))
    }

    func files(_ dir: URL) -> [String] {
        var out: [String] = []
        try? FileScan.walk(root: dir, ignore: MHLIgnore([])) { rel, isDir, _ in if !isDir { out.append(rel) } }
        return out.sorted()
    }

    func testEveryDestinationGetsOnlyTheHDEVerifiedAndSealed() throws {
        let dests = destinations(2)
        let r = try run(dests)
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        for d in dests {
            let held = files(d).filter { !$0.contains("ascmhl/") }
            XCTAssertEqual(held, ["CARDINFO.XML", "DW0001_1I7H/DW0001C001_251020_111956_h1I7H.mxf",
                                  "DW0001_1I7H/DW0001C002_251020_112357_h1I7H.mxf", "DW0001_1I7H/DW0001_1I7H_AVID.ale"],
                           "only HDE clips, the ALE and the card's other file; no ARRIRAW, no system file")
            XCTAssertFalse(fm.fileExists(atPath: HDEOffloadEngine.partialFolder(for: d).path), "the partial folder took the real name")
            // Sealed at the destination's root, and the whole destination checks out against it.
            let report = try MHLVerifier.verify(root: d)
            XCTAssertTrue(report.isClean, "\(report.mismatched) \(report.missing) \(report.unrecorded)")
            XCTAssertEqual(report.verified.count, 4)
            let ale = try String(contentsOf: d.appendingPathComponent("DW0001_1I7H/DW0001_1I7H_AVID.ale"), encoding: .utf8)
            XCTAssertTrue(ale.contains("_h1I7H") && !ale.contains("_a1I7H"), "the ALE names the HDE clips")
        }
        let a = try Data(contentsOf: dests[0].appendingPathComponent("DW0001_1I7H/DW0001C001_251020_111956_h1I7H.mxf"))
        let b = try Data(contentsOf: dests[1].appendingPathComponent("DW0001_1I7H/DW0001C001_251020_111956_h1I7H.mxf"))
        XCTAssertEqual(a, b, "one encode: the same bytes everywhere")
        XCTAssertEqual(r.transcoded["DW0001_1I7H/DW0001C001_251020_111956_h1I7H.mxf"], "DW0001_1I7H/DW0001C001_251020_111956_a1I7H.mxf")
        XCTAssertEqual(r.transcoded.count, 2)
        XCTAssertEqual(r.transcoder, "arrirawhde 9.9.9")
        XCTAssertEqual(Set(r.sourceHashes.keys), Set(files(dests[0]).filter { !$0.contains("ascmhl/") }), "the certificate lists what the destinations hold")
        XCTAssertLessThan(r.byteCount, r.sourceByteCount ?? 0, "HDE is smaller")
        XCTAssertEqual(r.sourceSizes["DW0001_1I7H/DW0001C001_251020_111956_h1I7H.mxf"], 300_000, "the ARRIRAW's size, for the reports")
        XCTAssertEqual(r.sourceSizes.count, 2)
    }

    func testACorruptedCopyIsNotSealedAndKeepsNoRealName() throws {
        setenv("FAKE_HDE_MODE", "corrupt-second", 1)
        let dests = destinations(2)
        let r = try run(dests)
        XCTAssertEqual(r.destinations[0].state, .sealed)
        XCTAssertEqual(r.destinations[1].state, .failed)
        XCTAssertTrue(r.destinations[1].failures.contains { $0.kind == .mismatch && $0.path.hasSuffix("_h1I7H.mxf") }, "\(r.destinations[1].failures)")
        XCTAssertFalse(fm.fileExists(atPath: dests[1].path), "a failed destination never takes the card's name")
        XCTAssertTrue(fm.fileExists(atPath: HDEOffloadEngine.partialFolder(for: dests[1]).path), "kept for inspection")
        // The next try starts clean.
        unsetenv("FAKE_HDE_MODE")
        let again = try run([dests[1]])
        XCTAssertTrue(again.isSealed)
        XCTAssertFalse(fm.fileExists(atPath: HDEOffloadEngine.partialFolder(for: dests[1]).path))
    }

    func testNeverEncodesIntoAFolderThatHoldsFiles() throws {
        let dests = destinations(2)
        try fm.createDirectory(at: dests[1], withIntermediateDirectories: true)
        try Data("earlier".utf8).write(to: dests[1].appendingPathComponent("earlier.mxf"))
        let r = try run(dests)
        XCTAssertEqual(r.destinations[0].state, .sealed)
        XCTAssertEqual(r.destinations[1].state, .failed)
        XCTAssertEqual(r.destinations[1].failures.first?.kind, .conflict)
        XCTAssertEqual(files(dests[1]), ["earlier.mxf"], "left as it was")
    }

    func testATranscoderFailureSealsNothing() throws {
        setenv("FAKE_HDE_MODE", "fail", 1)
        let dests = destinations(2)
        let r = try run(dests)
        XCTAssertTrue(r.destinations.allSatisfy { $0.state == .failed })
        XCTAssertTrue(r.destinations[0].failures.first?.detail.contains("status 3") == true, "\(r.destinations[0].failures)")
        for d in dests { XCTAssertFalse(fm.fileExists(atPath: d.path)) }
    }

    /// The progress follows the HDE as it is written (Paul, 2026-12-17: on a real card the speed chart
    /// showed spikes of 20 GB/s and "0 of 79 files": the tool's output came in blocks, minutes apart),
    /// and counts the files done.
    func testProgressFollowsTheEncodeAndCountsFiles() throws {
        setenv("FAKE_HDE_MODE", "slow", 1)
        let dests = destinations(2)
        var o = CopyOptions()
        o.algorithms = [.md5]
        let events = Locked([CopyProgress]())
        let r = try HDEOffloadEngine(tool: tool, isARRIRAW: Self.isARRIRAW).run(CopyJobSpec(source: card, destinations: dests, options: o)) { e in
            if case .progress(let p) = e, p.phase == .copying { events.with { $0.append(p) } }
        }
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        let copying = events.get
        let first = UInt64(300_000)          // the first clip of the card
        XCTAssertTrue(copying.contains { $0.sourceBytesRead > 0 && $0.sourceBytesRead < first },
                      "no progress inside the first clip: \(copying.map(\.sourceBytesRead))")
        XCTAssertEqual(copying.map(\.sourceBytesRead), copying.map(\.sourceBytesRead).sorted(), "progress went back")
        XCTAssertTrue(copying.contains { $0.filesDone == 1 }, "the first clip done was not counted: \(copying.map(\.filesDone))")
        XCTAssertEqual(copying.last?.filesDone, copying.last?.totalFiles)
        XCTAssertEqual(copying.last?.sourceBytesRead, copying.last?.totalBytes)
    }

    func testHDEName() {
        XCTAssertEqual(HDEOffloadEngine.hdeName("A_0001_12NR/A_0001C001_240504_104800_a12NR.mxf"), "A_0001_12NR/A_0001C001_240504_104800_h12NR.mxf")
        XCTAssertEqual(HDEOffloadEngine.hdeName("x/A_0001_12NR_AVID.ale"), "x/A_0001_12NR_AVID.ale")
    }

    /// With ARRI's real transcoder and a real card folder (kept out of the repository):
    /// `ALPHAREPLICA_HDE_CARD=/Volumes/<card> swift test --filter HDEOffloadTests`.
    func testRealTranscoder() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHAREPLICA_HDE_CARD"],
              fm.isExecutableFile(atPath: "/usr/local/bin/arrirawhde") else { throw XCTSkip("needs ALPHAREPLICA_HDE_CARD and arrirawhde") }
        let dests = destinations(2)
        var o = CopyOptions()
        o.algorithms = [.xxh128, .md5]
        let events = Locked([(Date, CopyProgress)]())
        let r = try HDEOffloadEngine(tool: URL(fileURLWithPath: "/usr/local/bin/arrirawhde"), isARRIRAW: Self.isARRIRAW)
            .run(CopyJobSpec(source: URL(fileURLWithPath: path), destinations: dests, options: o)) { e in
                if case .progress(let p) = e, p.phase == .copying { events.with { $0.append((Date(), p)) } }
            }
        XCTAssertTrue(r.isSealed, "\(r.destinations.map(\.failures))")
        let copying = events.get
        XCTAssertEqual(copying.last?.1.filesDone, copying.last?.1.totalFiles)
        let t0 = copying.first?.0 ?? Date()
        for (t, p) in copying {
            print(String(format: "%6.2f s  %14llu bytes  %d/%d files  %@", t.timeIntervalSince(t0), p.sourceBytesRead, p.filesDone, p.totalFiles, p.currentFile ?? "-"))
        }
        XCTAssertFalse(r.transcoded.isEmpty)
        for d in dests { XCTAssertTrue(try MHLVerifier.verify(root: d).isClean) }
        print("HDE: \(r.sourceByteCount ?? 0) bytes of card → \(r.byteCount) bytes on each destination, \(r.transcoder ?? "")")
    }

    static let fakeTool = #"""
    #!/bin/bash
    # Stand-in for arrirawhde: -v -c m2-md5 -r report -i input -o out [-o out]...
    echo "ARRI-HDE-Transcoder"
    echo "v.9.9.9 test"
    outs=()
    while [ $# -gt 0 ]; do
      case "$1" in
        -r) report="$2"; shift 2;;
        -i) input="$2"; shift 2;;
        -o) outs+=("$2"); shift 2;;
        *) shift;;
      esac
    done
    [ "$FAKE_HDE_MODE" = "fail" ] && { echo "demux error"; exit 3; }
    clips=()
    for f in "$input"/*_a????.mxf; do [ -e "$f" ] && clips+=("$f"); done
    n=${#clips[@]}; i=0
    items=""
    for f in "${clips[@]}"; do
      i=$((i+1)); name=$(basename "$f"); hname=$(echo "$name" | sed -E 's/_a(....)\.mxf$/_h\1.mxf/')
      echo "[$input] Transcoding file ($i/$n) $f to ${outs[0]}/$hname"
      printf '50%% done100%% done'
      size=$(stat -f %z "$f")
      if [ "$FAKE_HDE_MODE" = "slow" ]; then
        # Like the real tool: the first output grows while the clip is encoded (each clip's size is chosen so that 4 × size/8 = size/2).
        [ -t 1 ] || { echo "output is not a terminal"; exit 4; }
        mkdir -p "${outs[0]}"; : > "${outs[0]}/$hname"
        for k in 1 2 3 4; do head -c $((size / 8)) "$f" >> "${outs[0]}/$hname"; sleep 0.4; done
        printf 'HDE' >> "${outs[0]}/$hname"
        for o in "${outs[@]:1}"; do mkdir -p "$o"; cp "${outs[0]}/$hname" "$o/$hname"; done
        last="${outs[${#outs[@]}-1]}/$hname"
      else
        for o in "${outs[@]}"; do mkdir -p "$o"; head -c $((size / 2)) "$f" > "$o/$hname"; printf 'HDE' >> "$o/$hname"; last="$o/$hname"; done
      fi
      [ -n "$items" ] && items="$items,"
      items="$items{\"input\":\"$f\",\"output\":\"$last\",\"status\":\"done\"}"
    done
    for o in "${outs[@]}"; do
      mkdir -p "$o"
      for f in "$input"/* "$input"/.[!.]*; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        case "$name" in *_a????.mxf) continue;; esac
        sed -E 's/_a([0-9A-Za-z]{4})/_h\1/g' "$f" > "$o/$name"
      done
      mkdir -p "$o/ascmhl"
      {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">'
        echo '<creatorinfo><creationdate>2026-12-09T17:31:06+00:00</creationdate><hostname>test</hostname><tool version="9.9.9">arrirawhde</tool></creatorinfo>'
        echo '<processinfo><process>in-place</process></processinfo><hashes>'
        for f in "$o"/*; do
          [ -f "$f" ] || continue
          echo "<hash><path size=\"$(stat -f %z "$f")\" lastmodificationdate=\"2026-12-09T17:31:06+00:00\">$(basename "$f")</path><md5 action=\"original\" hashdate=\"2026-12-09T17:31:06+00:00\">$(md5 -q "$f")</md5></hash>"
        done
        echo '</hashes></hashlist>'
      } > "$o/ascmhl/0001_out_2026-12-09_173106.mhl"
      printf '<?xml version="1.0" encoding="UTF-8"?>\n<ascmhldirectory xmlns="urn:ASC:MHL:DIRECTORY:v2.0">\n<hashlist sequencenr="1">\n<path>0001_out_2026-12-09_173106.mhl</path>\n</hashlist>\n</ascmhldirectory>\n' > "$o/ascmhl/ascmhl_chain.xml"
    done
    if [ "$FAKE_HDE_MODE" = "corrupt-second" ] && [ ${#outs[@]} -gt 1 ]; then
      f=$(ls "${outs[1]}"/*_h????.mxf | head -1); printf 'X' >> "$f"
    fi
    echo "{\"name\":\"test\",\"items\":[$items]}" > "$report"
    echo "[$input] Job done, files total/processed/errors: $n/$n/0"
    exit 0
    """#
}
