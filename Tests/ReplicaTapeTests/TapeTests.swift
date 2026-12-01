import XCTest
@testable import ReplicaTape
import ReplicaEngine
import ReplicaMHL
import ReplicaHash

final class TapeNameTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(TapeName.normalize("ARCLTO8_116 (260913)"), "ARCLTO8_116")
        XCTAssertEqual(TapeName.normalize("ARCLTO7_29(ltfs)", padDigits: 3), "ARCLTO7_029(ltfs)")
        XCTAssertEqual(TapeName.normalize("ARCLTO8_75", padDigits: 3), "ARCLTO8_075")
        XCTAssertEqual(TapeName.normalize("ARCLTO8_116", padDigits: 3), "ARCLTO8_116")
        XCTAssertEqual(TapeName.normalize("ARCLTO7_29"), "ARCLTO7_29", "no padding unless asked")
        XCTAssertEqual(TapeName.generation("ARCLTO8_116"), 8)
        XCTAssertEqual(TapeName.generation("LTO 7 client"), 7)
        XCTAssertNil(TapeName.generation("ARCHIVE_12"))
    }
}

final class PlannerTests: XCTestCase {
    let TB: UInt64 = 1_000_000_000_000

    func testKnapsackBeatsLargestFirst() {
        // Three 4 TB films fill a 12 TB tape; the 11 TB one waits for the next.
        let units = [TapePlanner.Unit(id: "big", bytes: 11 * TB / 2 * 2 - TB / 2),   // 10.5 TB
                     .init(id: "a", bytes: 4 * TB - 1), .init(id: "b", bytes: 4 * TB - 1), .init(id: "c", bytes: 4 * TB - 1)]
        XCTAssertEqual(Set(TapePlanner.fill(units, room: 12 * TB)), ["a", "b", "c"])
    }

    func testPlanFillsExistingThenNewAndNeverSplits() {
        let units = [TapePlanner.Unit(id: "PEX", bytes: 6_800_000_000_000), .init(id: "Second", bytes: 2_400_000_000_000),
                     .init(id: "Court", bytes: 1_500_000_000_000), .init(id: "Huge", bytes: 30 * TB)]
        let plan = TapePlanner.plan(units: units, tapes: [.init(name: "ARCLTO8_117", free: 9_400_000_000_000)],
                                    newTapeCapacity: LTOGeneration.usable(8), newTapeName: { "ARCLTO8_\(118 + $0)" })
        XCTAssertEqual(plan.assignments.first?.tape, "ARCLTO8_117")
        XCTAssertEqual(Set(plan.assignments.first!.units), ["PEX", "Second"])
        XCTAssertEqual(plan.assignments.last?.tape, "ARCLTO8_118")
        XCTAssertEqual(plan.assignments.last?.units, ["Court"])
        XCTAssertTrue(plan.assignments.last!.isNew)
        XCTAssertEqual(plan.tooBig, ["Huge"])
        XCTAssertEqual(LTOGeneration.usable(8), 11_400_000_000_000)
    }

    func testSizesRoundUpSoATapeNeverOverflows() {
        // 2 units of 5.004 TB with a 10 GB step take 501 cells each: 1002 cells > 1000 → only one fits in 10 TB.
        let u = [TapePlanner.Unit(id: "x", bytes: 5_004_000_000_000), .init(id: "y", bytes: 5_004_000_000_000)]
        XCTAssertEqual(TapePlanner.fill(u, room: 10 * TB).count, 1)
    }
}

final class LegacyAndCanisterTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-tape-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    static let canisterMHL = """
    <?xml version="1.0" encoding="UTF-8"?>
    <hashlist version="1.1">
      <creatorinfo><name>archive-mac</name><tool>Canister 26.2</tool><startdate>2026-09-13T09:56:11Z</startdate></creatorinfo>
      <tapeinfo><name>ARCLTO8_116</name><serial>260913</serial></tapeinfo>
      <hash><file>FilmA/STILLS/image.tif</file><size>123456</size><lastmodificationdate>2026-09-01T10:00:00Z</lastmodificationdate><xxhash64be>00ab12cd34ef5678</xxhash64be><hashdate>2026-09-13T10:00:00Z</hashdate></hash>
      <hash><file>ClientB/LOGOS/_LOGO_NL_V2%3AFINAL/logo.ai</file><size>42</size><xxhash64be>0000000000000042</xxhash64be></hash>
      <hash><file>FilmA/MASTER &amp; DCP/movie.mov</file><size>9876543210</size><lastmodificationdate>2026-09-02T10:00:00Z</lastmodificationdate><xxhash64be>ffee000011112222</xxhash64be></hash>
    </hashlist>
    """

    func testLegacyMHL() throws {
        let m = try LegacyMHL.read(data: Data(Self.canisterMHL.utf8))
        XCTAssertEqual(m.tapeName, "ARCLTO8_116")
        XCTAssertEqual(m.entries.count, 3)
        XCTAssertEqual(m.entries[1].path, "ClientB/LOGOS/_LOGO_NL_V2:FINAL/logo.ai", "LTFS percent-encoding is decoded")
        XCTAssertEqual(m.entries[2].path, "FilmA/MASTER & DCP/movie.mov")
        XCTAssertEqual(m.entries[0].hashes[.xxh64], "00ab12cd34ef5678")
        XCTAssertEqual(m.entries[2].size, 9_876_543_210)
    }

    func testFastScannerMatchesTheXMLParser() throws {
        let u = root.appendingPathComponent("list.mhl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(Self.canisterMHL.utf8).write(to: u)
        var scanned: [String: LegacyMHL.Weight] = [:]
        try LegacyMHL.scan(url: u) { scanned[$0] = $1 }
        let parsed = try LegacyMHL.read(url: u)
        XCTAssertEqual(LegacyMHL.tapeName(url: u), "ARCLTO8_116")
        XCTAssertEqual(scanned.count, parsed.entries.count)
        for e in parsed.entries {
            let w = try XCTUnwrap(scanned[e.path], e.path)
            XCTAssertEqual(w.size, e.size)
            XCTAssertEqual(w.xxh64, e.hashes[.xxh64])
            XCTAssertEqual(w.modified, e.modified)
        }
        XCTAssertNotNil(scanned["FilmA/MASTER & DCP/movie.mov"], "entities decoded")
        XCTAssertEqual(scanned["ClientB/LOGOS/_LOGO_NL_V2:FINAL/logo.ai"]?.size, 42, "percent-encoding decoded")
        XCTAssertEqual(CanisterImport.key("ARCLTO7_29(ltfs)"), CanisterImport.key("ARCLTO7_029"))
        XCTAssertEqual(CanisterImport.tapesMentioned(in: "Canister Media Hash List - 2026-09-13 at 09.56.11 - 5 folders - ARCLTO8_116.mhl",
                                                     keys: [CanisterImport.key("ARCLTO8_116")]), [CanisterImport.key("ARCLTO8_116")])
        XCTAssertEqual(CanisterImport.tapesMentioned(in: "Canister Media Hash List - 2026-09-14 at 10.00.00 - ARCLTO8_060 - PROJECTS.mhl",
                                                     keys: [CanisterImport.key("ARCLTO8_060")]).count, 1)
    }

    func testImportsCanisterCataloguesWithWeights() throws {
        let fm = FileManager.default
        let canister = root.appendingPathComponent("Canister")
        // An older and a newer catalogue of the same tape; the newer one wins.
        for (folder, files) in [("ARCLTO8_116 (260801)", ["Old/x.mov"]),
                                ("ARCLTO8_116 (260913)", ["FilmA/STILLS/image.tif", "FilmA/MASTER & DCP/movie.mov", "FilmA/.DS_Store"]),
                                ("ARCLTO7_29(ltfs)", ["Client/a.mxf"]),
                                ("ARCLTO8_116 (260913).history", ["junk"])] {
            for f in files {
                let u = canister.appendingPathComponent("Catalogs/\(folder)/\(f)")
                try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: u)   // Canister's stubs are empty files
            }
        }
        let lists = canister.appendingPathComponent("Media Hash Lists")
        try fm.createDirectory(at: lists, withIntermediateDirectories: true)
        try Data(Self.canisterMHL.utf8).write(to: lists.appendingPathComponent("Canister Media Hash List - 2026-09-13 at 09.56.11 - 5 folders - ARCLTO8_116.mhl"))

        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let s = try CanisterImport.run(canisterFolder: canister, into: cat, padDigits: 3)
        XCTAssertEqual(s.tapes, ["ARCLTO7_029(ltfs)", "ARCLTO8_116"])
        XCTAssertEqual(s.hashLists, 1)
        let files = try cat.files(onTape: "ARCLTO8_116")
        XCTAssertEqual(files.map(\.path), ["FilmA/MASTER & DCP/movie.mov", "FilmA/STILLS/image.tif"])
        XCTAssertEqual(files.first?.size, 9_876_543_210)
        XCTAssertEqual(files.first?.xxh64, "ffee000011112222")
        let tapes = try cat.tapes()
        XCTAssertEqual(tapes.first { $0.name == "ARCLTO8_116" }?.generation, 8)
        XCTAssertEqual(tapes.first { $0.name == "ARCLTO8_116" }?.origin, "canister")
        XCTAssertEqual(try cat.search("movie").map(\.tape), ["ARCLTO8_116"])
        XCTAssertEqual(try cat.search("dcp/MOVIE").count, 1, "search is case-insensitive")
        XCTAssertEqual(try cat.search("%").count, 0, "LIKE wildcards are escaped")
        XCTAssertEqual(try cat.topFolders(onTape: "ARCLTO8_116").first?.name, "FilmA")
    }

    func testBusyDriveFromProcessList() {
        let ps = """
          7900 /Applications/Canister.app/Contents/Frameworks/SFHLTOKit.framework/Resources/catalogfs -f -r -ovolname=LTO Archive /x /y
         68942 /usr/local/canister/bin/ltfs /Users/archive/Library/Application Support/Canister/.MountIndexData/48840563 -o devname=0 -o volicon=/Applications/Canister.app/Contents/Resources/LTOTapeIcon.icns -o sync_type=time@5 -o volname=ARCLTO8_114 -o daemon_timeout=600 -f
        """
        let b = LTFSDriver.busy(drive: "0", processList: ps)
        XCTAssertEqual(b?.owner, "Canister")
        XCTAssertEqual(b?.tape, "ARCLTO8_114")
        XCTAssertEqual(b?.pid, 68942)
        XCTAssertEqual(b?.mountPoint, "/Users/archive/Library/Application Support/Canister/.MountIndexData/48840563")
        XCTAssertNil(LTFSDriver.busy(drive: "1", processList: ps))
    }

    func testDeviceListParsing() {
        let text = """
        LTFS15041I Launched by "ltfs -o device_list".
        Tape Device list:.
        Device Name = 0, Vender ID = IBM, Product ID = ULTRIUM-HH8, Serial Number = 10WT012345, Product Name = [ULTRIUM-HH8]
        Device Name = 1, Vender ID = HP, Product ID = Ultrium 9-SCSI, Serial Number = HU1234ABCD, Product Name = [Ultrium 9-SCSI]
        """
        let d = LTFSDriver.parseDeviceList(text)
        XCTAssertEqual(d.map(\.id), ["0", "1"])
        XCTAssertEqual(d[0].model, "IBM ULTRIUM-HH8")
        XCTAssertEqual(d[1].serial, "HU1234ABCD")
    }
}

final class TapeSessionTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-session-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func makeFilm(_ name: String, files: Int) throws -> URL {
        let u = root.appendingPathComponent("RAID/\(name)")
        try FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<files { try Data((0..<(50_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* (i + 3)) }).write(to: u.appendingPathComponent("MASTER/reel\(i).mov")) }
        return u
    }

    func testWriteVerifyCatalogueRestore() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)   // a blank tape
        let pex = try makeFilm("ProjetExemple", files: 3), second = try makeFilm("SecondProjet", files: 2)
        let units = [TapeSession.Unit(name: "Projet Exemple", source: pex, pathOnTape: "ProjetExemple", bytes: 150_003),
                     TapeSession.Unit(name: "Second Projet", source: second, pathOnTape: "SecondProjet", bytes: 100_001)]
        var o = CopyOptions(); o.bufferSize = 1 << 16
        let session = TapeSession(driver: driver, catalog: cat)

        // Wrong tape in the drive is refused before anything is written.
        driver.load("ARCLTO8_116")
        try driver.format(drive: "0", name: "ARCLTO8_116", serial: "116")
        XCTAssertThrowsError(try session.write(units: units, to: "ARCLTO8_117", drive: "0", generation: 8, formatIfBlank: true, options: o))

        driver.load(nil)
        let r = try session.write(units: units, to: "ARCLTO8_117", drive: "0", generation: 8, formatIfBlank: true, options: o)
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
        XCTAssertEqual(r.sealedUnits, ["Projet Exemple", "Second Projet"])
        let onTape = driver.library.appendingPathComponent("ARCLTO8_117")
        XCTAssertTrue(try MHLVerifier.verify(root: onTape.appendingPathComponent("ProjetExemple")).isClean)
        XCTAssertTrue(FileManager.default.fileExists(atPath: onTape.appendingPathComponent("AlphaReplica/ARCLTO8_117.jsonl").path))

        let files = try cat.files(onTape: "ARCLTO8_117")
        XCTAssertEqual(files.count, 5)
        XCTAssertNotNil(files.first?.xxh128)
        XCTAssertNotNil(files.first?.xxh64, "xxh64 is recorded too, for Cockpit and Canister-era tools")
        XCTAssertEqual(try cat.tape("ARCLTO8_117")?.origin, "replica")

        // Restore one folder and one file from the catalogue, verified against it.
        let back = root.appendingPathComponent("RESTORE")
        let res = try TapeRestore.restore(paths: ["SecondProjet", "ProjetExemple/MASTER/reel1.mov"], tape: "ARCLTO8_117", drive: "0",
                                          driver: driver, catalog: cat, destination: back)
        XCTAssertTrue(res.isVerified, "\(res.catalogMismatches) \(res.copy.destinations.map(\.failures))")
        XCTAssertEqual(res.copy.fileCount, 3)
        XCTAssertEqual(try Data(contentsOf: back.appendingPathComponent("ProjetExemple/MASTER/reel1.mov")),
                       try Data(contentsOf: pex.appendingPathComponent("MASTER/reel1.mov")))

        // A file altered on tape after archiving is caught against the catalogue.
        let tampered = onTape.appendingPathComponent("SecondProjet/MASTER/reel0.mov")
        var d = try Data(contentsOf: tampered); d[10] ^= 0xFF; try d.write(to: tampered)
        let bad = try TapeRestore.restore(paths: ["SecondProjet"], tape: "ARCLTO8_117", drive: "0", driver: driver, catalog: cat,
                                          destination: root.appendingPathComponent("RESTORE2"))
        XCTAssertEqual(bad.catalogMismatches, ["SecondProjet/MASTER/reel0.mov"])
        XCTAssertFalse(bad.isVerified)

        // Export for other tools.
        let n = try CatalogExport.exportAll(catalog: cat, to: root.appendingPathComponent("Export"))
        XCTAssertEqual(n, 1, "the refused tape never entered the catalogue")
        let lines = try String(contentsOf: root.appendingPathComponent("Export/tapes/ARCLTO8_117.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        let first = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        XCTAssertEqual(first["tape"] as? String, "ARCLTO8_117")
        XCTAssertNotNil(first["xxh64"])
    }
}

final class CanisterRobustnessTests: XCTestCase {
    /// the archive Mac's real import crashed on a size no file can have; it must be stored as unknown.
    func testAbsurdSizesDoNotCrash() throws {
        let xml = """
        <hashlist version="1.1"><tapeinfo><name>ARCLTO8_001</name></tapeinfo>
        <hash><file>a.mov</file><size>18446744073709551615</size><xxhash64be>00</xxhash64be></hash>
        <hash><file>b.mov</file><size>-1</size></hash>
        <hash><file>c.mov</file><size>9223372036854775808</size></hash>
        </hashlist>
        """
        let m = try LegacyMHL.read(data: Data(xml.utf8))
        XCTAssertEqual(m.entries.map(\.size), [0, 0, 0])
        let cat = try TapeCatalog(url: FileManager.default.temporaryDirectory.appendingPathComponent("abs-\(UUID()).sqlite"))
        try cat.addFiles([TapeCatalog.FileRow(tape: "T", path: "x", size: UInt64.max, modified: nil, xxh64: nil, xxh128: nil)])
        XCTAssertEqual(try cat.files(onTape: "T").count, 1)
    }
}
