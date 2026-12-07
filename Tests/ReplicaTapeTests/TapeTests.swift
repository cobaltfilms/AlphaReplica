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

    func testBusyDriveMountedByAlphaReplica() {
        // AlphaReplica runs Canister's ltfs binary: the mount point says who owns the drive.
        let ps = " 80032 /usr/local/canister/bin/ltfs /Users/x/Library/Application Support/AlphaReplica/Mounts/LTFS_0 -o devname=0 -o sync_type=time@5 -o daemon_timeout=600 -f"
        let b = LTFSDriver.busy(drive: "0", processList: ps)
        XCTAssertEqual(b?.owner, "AlphaReplica")
        XCTAssertEqual(b?.mountPoint, "/Users/x/Library/Application Support/AlphaReplica/Mounts/LTFS_0")
    }

    /// A fake ltfs/mkltfs that prints far more than a pipe holds (ltfs blocked on a full pipe on the archive Mac).
    func fakeTool(_ dir: URL, exit code: Int32, lastLine: String) throws -> URL {
        let u = dir.appendingPathComponent("ltfs")
        try """
        #!/bin/sh
        i=0; while [ $i -lt 3000 ]; do echo "103 LTFS11330I Loading cartridge, message number $i of a chatty tool."; i=$((i+1)); done
        echo "\(lastLine)" >&2
        exit \(code)
        """.write(to: u, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
        return u
    }

    func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("replica-ltfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testChattyToolDoesNotBlock() throws {
        let d = try tempDir()
        let tool = try fakeTool(d, exit: 0, lastLine: "done")
        let drv = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        let start = Date()
        let out = try drv.run(tool, ["-o", "device_list"], timeout: 30)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertGreaterThan(out.utf8.count, 100_000)
        XCTAssertTrue(out.hasSuffix("done\n"))
    }

    func testFailedMountReportsLTFSError() throws {
        let d = try tempDir()
        let tool = try fakeTool(d, exit: 1, lastLine: "103 LTFS17168E Cannot mount the volume: medium is not partitioned")
        let drv = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        XCTAssertThrowsError(try drv.mount(drive: "0", readOnly: true, timeout: 30)) { e in
            XCTAssertTrue("\(e)".contains("LTFS17168E"), "\(e)")
        }
        let log = try String(contentsOf: d.appendingPathComponent("Logs/ltfs-drive0.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("message number 2999"), "ltfs's messages go to the log file, not a pipe")
        XCTAssertNil(LTFSDriver.mountState(d.appendingPathComponent("Mounts/LTFS_0")))
    }

    func testFormatArgumentsMatchCanister() {
        var f = TapeFormat(name: "ARCLTO8_122", serial: "261204")
        XCTAssertEqual(f.mkltfsArguments(drive: "1"),
                       ["--device=1", "--volume-name=ARCLTO8_122", "--tape-serial=261204", "--rules=size=1M/name=metadata.xml"])
        f.netflix = true; f.discovery = false; f.erase = true; f.current = "ARCLTO8_121"
        XCTAssertEqual(f.mkltfsArguments(drive: "0"),
                       ["--device=0", "--volume-name=ARCLTO8_122", "--tape-serial=261204", "--no-compression", "--force"])
        XCTAssertTrue(f.problems.isEmpty)
    }

    /// LTFS's own index every 30 minutes, not Canister's 5: each one stops the drive for half a minute.
    func testMountWritesTheIndexLessOftenThanCanister() {
        XCTAssertEqual(LTFSDriver.mountArguments(mountPoint: "/m/LTFS_1", drive: "1", readOnly: false),
                       ["/m/LTFS_1", "-o", "devname=1", "-o", "sync_type=time@30", "-o", "daemon_timeout=600", "-f"])
        XCTAssertEqual(LTFSDriver.mountArguments(mountPoint: "/m/LTFS_0", drive: "0", readOnly: true),
                       ["/m/LTFS_0", "-o", "devname=0", "-o", "sync_type=time@30", "-o", "daemon_timeout=600", "-o", "ro", "-f"])
    }

    func testFullSpeedHoldStartsAndStops() throws {
        try XCTSkipUnless(FullSpeedHold.isSupported, "no Metal device, or not Apple silicon")
        let hold = FullSpeedHold()
        XCTAssertTrue(hold.start())
        XCTAssertFalse(hold.start(), "one hold at a time")
        XCTAssertTrue(hold.isRunning)
        Thread.sleep(forTimeInterval: 0.2)
        hold.stop()
        XCTAssertFalse(hold.isRunning)
        hold.stop()   // twice is harmless
        XCTAssertTrue(hold.start(), "and it starts again")
        hold.stop()
    }

    func testFormatRefusals() {
        XCTAssertFalse(TapeFormat(name: "", serial: "261204").problems.isEmpty)
        XCTAssertFalse(TapeFormat(name: "A/B", serial: "261204").problems.isEmpty)
        for bad in ["26120", "2612045", "26120a", "2612 4", "26120É"] {
            XCTAssertFalse(TapeFormat.isValidSerial(bad), bad)
        }
        XCTAssertTrue(TapeFormat.isValidSerial("ABC123"))
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 4; c.hour = 12
        XCTAssertEqual(TapeFormat.defaultSerial(Calendar(identifier: .gregorian).date(from: c)!), "261204")
    }

    /// A fake ltfs that answers like LTFS 2.4.8 on the archive Mac and exits.
    func fakeLTFS(_ d: URL, lines: [String]) throws -> LTFSDriver {
        let tool = d.appendingPathComponent("ltfs")
        try ("#!/bin/sh\n" + lines.map { "echo '\($0)'" }.joined(separator: "\n") + "\nexit 1\n").write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
    }

    func testBlankTapeIsNotAnError() throws {
        let drv = try fakeLTFS(try tempDir(), lines: ["103 LTFS11332I Load successful.",
                                                       "103 LTFS17168E Cannot read volume: medium is not partitioned.",
                                                       "103 LTFS14013E Cannot mount the volume."])
        XCTAssertNil(try drv.loadedTape(in: "1"))
    }

    func testEmptyDrive() throws {
        let drv = try fakeLTFS(try tempDir(), lines: ["103 LTFS12016E No medium present.",
                                                       "103 LTFS11331E Failed to load the cartridge (ltfs_load_tape)."])
        XCTAssertThrowsError(try drv.loadedTape(in: "0")) { XCTAssertEqual("\($0)", "No tape in drive 0.") }
    }

    func testFormatRefusesBadInputBeforeRunningMkltfs() throws {
        let d = try tempDir()
        let marker = d.appendingPathComponent("ran")
        let mk = d.appendingPathComponent("mkltfs")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: mk, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mk.path)
        let drv = LTFSDriver(ltfs: mk, mkltfs: mk, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        XCTAssertThrowsError(try drv.format(drive: "1", TapeFormat(name: "ARCLTO8_122", serial: "12")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testFormatPassesCanisterArguments() throws {
        let d = try tempDir()
        let args = d.appendingPathComponent("args")
        let mk = d.appendingPathComponent("mkltfs")
        try "#!/bin/sh\nfor a in \"$@\"; do echo \"$a\" >> '\(args.path)'; done\n".write(to: mk, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mk.path)
        // The tape is read again just before formatting: a blank one, as ltfs says.
        let ltfs = try fakeTool(d, exit: 1, lastLine: "103 LTFS17168E Cannot mount the volume: medium is not partitioned")
        let drv = LTFSDriver(ltfs: ltfs, mkltfs: mk, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        try drv.format(drive: "1", TapeFormat(name: "ARCLTO8_122", serial: "261204", netflix: true))
        XCTAssertEqual(try String(contentsOf: args, encoding: .utf8).split(separator: "\n"),
                       ["--device=1", "--volume-name=ARCLTO8_122", "--tape-serial=261204", "--rules=size=1M/name=metadata.xml", "--no-compression"])
    }

    func testErrorSummary() {
        XCTAssertEqual(LTFSDriver.errorSummary("103 LTFS11330I Loading\n103 LTFS17168E Bad tape\n103 LTFS14000I x\n"), "103 LTFS17168E Bad tape")
        XCTAssertEqual(LTFSDriver.errorSummary("  plain failure \n"), "plain failure")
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

    func testDeviceListFromLTFS248() {
        // Canister's LTFS 2.4.8.2 on the archive Mac: "Vendor", padded product, trailing dot; exit status 1.
        let text = """
        103 LTFS17085I Plugin: Loading "iokit" tape backend.
        Tape Device list:.
        Device Name = 0, Vendor ID = QUANTUM, Product ID = ULTRIUM-HH8    , Serial Number = 10WT000001, Product Name =[ULTRIUM-HH8].
        Device Name = 1, Vendor ID = QUANTUM, Product ID = ULTRIUM-HH8    , Serial Number = 10WT000002, Product Name =[ULTRIUM-HH8].
        """
        let d = LTFSDriver.parseDeviceList(text)
        XCTAssertEqual(d.map(\.id), ["0", "1"])
        XCTAssertEqual(d[0].model, "QUANTUM ULTRIUM-HH8")
        XCTAssertEqual(d[1].serial, "10WT000002")
    }

    func testDevicesListedDespiteExitStatus() throws {
        let d = try tempDir()
        let tool = d.appendingPathComponent("ltfs")
        try "#!/bin/sh\necho 'Device Name = 0, Vendor ID = QUANTUM, Product ID = ULTRIUM-HH8 , Serial Number = 10WT000001, Product Name =[ULTRIUM-HH8].'\nexit 1\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let drv = LTFSDriver(ltfs: tool, mkltfs: nil, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        XCTAssertEqual(try drv.drives().map(\.serial), ["10WT000001"])
    }

    // MARK: AlphaReplica's own LTFS

    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testOwnLTFSConfigMatchesTheReferenceFile() throws {
        let template = Self.repo.appendingPathComponent("build/ltfs/etc/ltfs.conf.template")
        guard let ref = try? String(contentsOf: template, encoding: .utf8) else {
            throw XCTSkip("scripts/build-ltfs.sh has not been run")
        }
        func lines(_ s: String) -> [String] {
            s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("include ") }   // left out on purpose
        }
        XCTAssertEqual(lines(LTFSDriver.configText(plugins: "@LIB@")), lines(ref),
                       "LTFS's ltfs.conf changed: update LTFSDriver.configText")
    }

    func testOwnVersionIsTheOneTheScriptBuilds() throws {
        let script = try String(contentsOf: Self.repo.appendingPathComponent("scripts/build-ltfs.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("\nVERSION=\(LTFSDriver.ownVersion)\n"))
        if let built = try? String(contentsOf: Self.repo.appendingPathComponent("build/ltfs/VERSION"), encoding: .utf8) {
            XCTAssertEqual(built.trimmingCharacters(in: .whitespacesAndNewlines), LTFSDriver.ownVersion, "build/ltfs is stale: run scripts/build-ltfs.sh")
        }
    }

    func testOwnLTFSIsFoundInsideTheAppOrWhereAsked() throws {
        let d = try tempDir()
        let fm = FileManager.default
        func install(_ root: URL) throws {
            try fm.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try fm.createDirectory(at: root.appendingPathComponent("lib/ltfs"), withIntermediateDirectories: true)
            fm.createFile(atPath: root.appendingPathComponent("bin/ltfs").path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
            fm.createFile(atPath: root.appendingPathComponent("lib/ltfs/libtape-iokit.so").path, contents: Data())
        }
        let app = d.appendingPathComponent("Some Folder/AlphaReplica.app/Contents")
        try fm.createDirectory(at: app.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let exe = app.appendingPathComponent("MacOS/replica")
        XCTAssertNil(LTFSDriver.ownLTFS(environment: [:], executableURL: exe))
        try install(app.appendingPathComponent("Helpers/LTFS"))
        XCTAssertEqual(LTFSDriver.ownLTFS(environment: [:], executableURL: exe)?.standardizedFileURL.path,
                       app.appendingPathComponent("Helpers/LTFS").standardizedFileURL.path)
        // Asked for another one: that one or none, never the app's.
        let other = d.appendingPathComponent("other")
        XCTAssertNil(LTFSDriver.ownLTFS(environment: ["ALPHAREPLICA_LTFS": other.path], executableURL: exe))
        try install(other)
        XCTAssertEqual(LTFSDriver.ownLTFS(environment: ["ALPHAREPLICA_LTFS": other.path], executableURL: exe)?.path, other.path)
    }

    func testOwnConfigFollowsTheApp() throws {
        let d = try tempDir().appendingPathComponent("Application Support/AlphaReplica/LTFS")
        let conf = try LTFSDriver.writeConfig(plugins: URL(fileURLWithPath: "/Applications/AlphaReplica.app/Contents/Helpers/LTFS/lib/ltfs"), folder: d)
        var text = try String(contentsOf: conf, encoding: .utf8)
        XCTAssertTrue(text.contains("plugin tape iokit /Applications/AlphaReplica.app/Contents/Helpers/LTFS/lib/ltfs/libtape-iokit.so\n"))
        // LTFS cuts an include at the first space (archive Mac, 2026-12-07): none in a file under Application Support.
        XCTAssertFalse(text.contains("include"))
        _ = try LTFSDriver.writeConfig(plugins: URL(fileURLWithPath: "/Volumes/Other Disk/AlphaReplica.app/Contents/Helpers/LTFS/lib/ltfs"), folder: d)
        text = try String(contentsOf: conf, encoding: .utf8)
        XCTAssertTrue(text.contains("plugin tape iokit /Volumes/Other Disk/AlphaReplica.app/Contents/Helpers/LTFS/lib/ltfs/libtape-iokit.so\n"))
        XCTAssertFalse(text.contains("/Applications/"))
    }

    func testOwnLTFSGetsItsConfigurationOnEveryCall() throws {
        let d = try tempDir()
        let record = d.appendingPathComponent("args")
        let tool = d.appendingPathComponent("tool")
        try "#!/bin/sh\necho \"$(basename \"$0\")\" >> '\(record.path)'\nfor a in \"$@\"; do echo \"$a\" >> '\(record.path)'; done\nexit 1\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let conf = d.appendingPathComponent("Application Support/ltfs.conf")
        let drv = LTFSDriver(ltfs: tool, mkltfs: tool, config: conf, mounts: d.appendingPathComponent("Mounts"), logs: d.appendingPathComponent("Logs"))
        _ = try drv.drives()
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8).split(separator: "\n").dropFirst(),
                       ["-o", "device_list", "-o", "config_file=\(conf.path)"])
        try FileManager.default.removeItem(at: record)
        XCTAssertThrowsError(try drv.format(drive: "1", TapeFormat(name: "TEST_01", serial: "261207")))   // the fake fails
        // ltfs (reading the tape again) and mkltfs both get the configuration.
        let calls = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertTrue(calls.contains("config_file=\(conf.path)"), "\(calls)")
        XCTAssertTrue(calls.contains("--config=\(conf.path)"), "\(calls)")
        XCTAssertEqual(drv.version, LTFSDriver.ownVersion)
        XCTAssertEqual(drv.preflight().first?.detail, tool.path + " (AlphaReplica's own)")
        XCTAssertEqual(LTFSDriver.mountArguments(mountPoint: "/m", drive: "0", readOnly: true).last, "-f")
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

    /// The index of a session goes to the tape once, when everything is written and before anything is read back.
    func testSessionWritesTheIndexBeforeReadingBack() throws {
        final class Recorder: TapeDriver {
            let inner: FolderTapeDriver
            var syncs = 0
            init(_ d: FolderTapeDriver) { inner = d }
            var name: String { inner.name }
            func drives() throws -> [TapeDrive] { try inner.drives() }
            func loadedTape(in drive: String) throws -> String? { try inner.loadedTape(in: drive) }
            func format(drive: String, _ format: TapeFormat) throws { try inner.format(drive: drive, format) }
            func mount(drive: String) throws -> URL { try inner.mount(drive: drive) }
            func unmount(drive: String) throws { try inner.unmount(drive: drive) }
            func syncIndex(drive: String) throws { syncs += 1 }
            func preflight() -> [PreflightCheck] { inner.preflight() }
        }
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let folder = FolderTapeDriver(library: root.appendingPathComponent("library"))
        folder.load(nil)
        let driver = Recorder(folder)
        let units = [TapeSession.Unit(name: "A", source: try makeFilm("A", files: 2), pathOnTape: "A", bytes: 100_001),
                     TapeSession.Unit(name: "B", source: try makeFilm("B", files: 2), pathOnTape: "B", bytes: 100_001)]
        var o = CopyOptions(); o.bufferSize = 1 << 16
        let lock = NSLock()
        var log: [String] = []
        let session = TapeSession(driver: driver, catalog: cat)
        session.holdFullSpeed = false
        let r = try session.write(units: units, to: "ARCLTO8_200", drive: "0", generation: 8, formatIfBlank: true, options: o) { e in
            if case .status(let s) = e { lock.lock(); log.append(s); lock.unlock() }
        }
        XCTAssertTrue(r.isComplete, "\(r.failedUnits)")
        XCTAssertEqual(driver.syncs, 1)
        let index = try XCTUnwrap(log.firstIndex(of: "Writing the LTFS index"))
        XCTAssertGreaterThan(index, try XCTUnwrap(log.lastIndex { $0.hasPrefix("Writing B") }))
        XCTAssertLessThan(index, try XCTUnwrap(log.firstIndex { $0.hasPrefix("Reading back") }))
        XCTAssertFalse(log.contains { $0.hasPrefix("Keeping the Mac") }, "no hold when the session is told not to")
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
        try driver.format(drive: "0", name: "ARCLTO8_116", serial: "ARC116")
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

/// 0.2.8: a format destroys only what the operator confirmed, read from the drive just before.
final class FormatSafetyTests: XCTestCase {
    func library() throws -> FolderTapeDriver {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fmt-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FolderTapeDriver(library: root)
    }

    func testEraseNeedsTheConfirmedName() {
        XCTAssertFalse(TapeFormat(name: "ARCLTO8_118", serial: "ABC123", erase: true).problems.isEmpty)
        XCTAssertTrue(TapeFormat(name: "ARCLTO8_118", serial: "ABC123", erase: true, current: "ARCLTO8_117").problems.isEmpty)
    }

    func testEraseRefusesAnotherTapeThanTheConfirmedOne() throws {
        let d = try library()
        d.load(nil); try d.format(drive: "0", TapeFormat(name: "ARCLTO8_117", serial: "ABC117"))
        d.load(nil); try d.format(drive: "0", TapeFormat(name: "ARCLTO8_090", serial: "ABC090"))
        // The screen still says ARCLTO8_117, but ARCLTO8_090 is in the drive.
        d.load("ARCLTO8_090")
        XCTAssertThrowsError(try d.format(drive: "0", TapeFormat(name: "ARCLTO8_118", serial: "ABC118", erase: true, current: "ARCLTO8_117")))
        XCTAssertEqual(try d.loadedTape(in: "0"), "ARCLTO8_090", "nothing was erased")
        // The confirmed tape is erased.
        d.load("ARCLTO8_117")
        try d.format(drive: "0", TapeFormat(name: "ARCLTO8_118", serial: "ABC118", erase: true, current: "ARCLTO8_117"))
        XCTAssertEqual(try d.loadedTape(in: "0"), "ARCLTO8_118")
    }

    func testPlainFormatRefusesATapeThatHoldsAVolume() throws {
        let d = try library()
        d.load(nil); try d.format(drive: "0", TapeFormat(name: "ARCLTO8_117", serial: "ABC117"))
        d.load("ARCLTO8_117")
        XCTAssertThrowsError(try d.format(drive: "0", TapeFormat(name: "ARCLTO8_118", serial: "ABC118")))
        XCTAssertEqual(try d.loadedTape(in: "0"), "ARCLTO8_117")
    }

    func testEraseOfABlankTapeIsRefused() throws {
        let d = try library()
        d.load(nil)
        XCTAssertThrowsError(try d.format(drive: "0", TapeFormat(name: "ARCLTO8_118", serial: "ABC118", erase: true, current: "ARCLTO8_117")))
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

/// 0.2.8: who holds a drive, from the process list (`ps -o pid=,ppid=,command=`). A tape another
/// running AlphaReplica session mounted is never touched; one left by this process or by an
/// AlphaReplica that is gone (its ltfs adopted by launchd) is unmounted, as 0.2.7 did.
final class MountOwnerTests: XCTestCase {
    func testBusyReadsTheParentProcess() {
        let mp = "/Users/x/Library/Application Support/AlphaReplica/Mounts/LTFS_0"
        func line(_ ppid: Int32) -> String { " 80032  \(ppid) /Applications/AlphaReplica.app/Contents/Helpers/LTFS/bin/ltfs \(mp) -o devname=0 -o sync_type=time@30 -f" }
        let orphan = LTFSDriver.busy(drive: "0", processList: line(1))
        XCTAssertEqual(orphan?.ppid, 1)
        XCTAssertEqual(orphan?.pid, 80032)
        XCTAssertEqual(orphan?.mountPoint, mp)
        XCTAssertEqual(orphan?.isLeftover(), true, "its AlphaReplica is gone")
        XCTAssertEqual(LTFSDriver.busy(drive: "0", processList: line(getpid()))?.isLeftover(), true, "this process's own")
        let cli = LTFSDriver.busy(drive: "0", processList: line(4242))
        XCTAssertEqual(cli?.isLeftover(), false, "another running AlphaReplica (the CLI)")
        XCTAssertEqual(cli?.sessionPID, 4242)
        // A list without parents (older callers): never a leftover.
        let old = LTFSDriver.busy(drive: "0", processList: " 80032 /x/ltfs \(mp) -o devname=0 -f")
        XCTAssertNil(old?.ppid)
        XCTAssertEqual(old?.mountPoint, mp)
        XCTAssertEqual(old?.isLeftover(), false)
        // Canister's mount is never AlphaReplica's leftover, whatever its parent.
        XCTAssertEqual(LTFSDriver.busy(drive: "0", processList: " 68942 1 /usr/local/canister/bin/ltfs /Users/x/Library/Application Support/Canister/.MountIndexData/1 -o devname=0 -f")?.isLeftover(), false)
    }

    /// A fake drive: `mounted` (a file) says whether the tape is mounted on our mount point; ps lists an
    /// ltfs for it with parent `ppid` while `listed()`; umount removes the file; ltfs says "blank";
    /// mkltfs leaves a marker.
    struct Fake {
        let drv: LTFSDriver, mounted: URL, ranMkltfs: URL, ranUmount: URL
        var mp: String { drv.mountPoint("1").path }
    }

    func fake(ppid: Int32, mounted: Bool, listed: ((URL) -> Bool)? = nil, mountPoint: String? = nil) throws -> Fake {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        func tool(_ name: String, _ body: String) throws -> URL {
            let u = d.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: u, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
            return u
        }
        let flag = d.appendingPathComponent("mounted"), mk = d.appendingPathComponent("ran-mkltfs"), um = d.appendingPathComponent("ran-umount")
        if mounted { FileManager.default.createFile(atPath: flag.path, contents: nil) }
        let ltfs = try tool("ltfs", "echo '103 LTFS17168E Cannot read volume: medium is not partitioned.' >&2\nexit 1")
        let mkltfs = try tool("mkltfs", "touch '\(mk.path)'")
        let drv = LTFSDriver(ltfs: ltfs, mkltfs: mkltfs, mounts: d.appendingPathComponent("Application Support/AlphaReplica/Mounts"), logs: d.appendingPathComponent("Logs"))
        drv.umountTool = try tool("umount", "touch '\(um.path)'; rm -f '\(flag.path)'")
        drv.mountStateOverride = { _ in FileManager.default.fileExists(atPath: flag.path) ? false : nil }
        let mp = mountPoint ?? drv.mountPoint("1").path
        let isListed = listed ?? { FileManager.default.fileExists(atPath: $0.path) }
        drv.processList = { isListed(flag) ? "  555 \(ppid) \(ltfs.path) \(mp) -o devname=1 -o sync_type=time@30 -o daemon_timeout=600 -f\n" : "  1 0 /sbin/launchd\n" }
        return Fake(drv: drv, mounted: flag, ranMkltfs: mk, ranUmount: um)
    }

    func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    func testCheckLeavesAnotherSessionsTapeAlone() throws {
        let f = try fake(ppid: 4242, mounted: true)
        XCTAssertFalse(try f.drv.releaseLeftover(drive: "1"))
        XCTAssertThrowsError(try f.drv.loadedTape(in: "1")) {
            XCTAssertTrue("\($0)".contains("in use by another AlphaReplica session (pid 4242)"), "\($0)")
        }
        XCTAssertFalse(exists(f.ranUmount))
        XCTAssertTrue(exists(f.mounted))
    }

    func testCheckReleasesALeftover() throws {
        for parent in [Int32(1), getpid()] {
            let f = try fake(ppid: parent, mounted: true)
            XCTAssertTrue(try f.drv.releaseLeftover(drive: "1"), "parent \(parent)")
            XCTAssertTrue(exists(f.ranUmount))
            XCTAssertFalse(exists(f.mounted))
            XCTAssertNil(try f.drv.loadedTape(in: "1"), "then the tape is read: blank")
            XCTAssertFalse(try f.drv.releaseLeftover(drive: "1"), "nothing left")
        }
    }

    func testFormatRefusesAnotherSessionsMount() throws {
        let f = try fake(ppid: 4242, mounted: true)
        XCTAssertThrowsError(try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118"))) {
            XCTAssertTrue("\($0)".contains("another AlphaReplica session (pid 4242)"), "\($0)")
            XCTAssertTrue("\($0)".contains("umount \"\(f.mp)\""), "names the last-resort command: \($0)")
        }
        XCTAssertFalse(exists(f.ranUmount))
        XCTAssertFalse(exists(f.ranMkltfs))
    }

    func testFormatUnmountsALeftoverThenFormats() throws {
        let f = try fake(ppid: 1, mounted: true)
        try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118"))
        XCTAssertTrue(exists(f.ranUmount))
        XCTAssertTrue(exists(f.ranMkltfs))
    }

    func testAnLTFSStillMountingIsRefused() throws {
        // ltfs runs for our mount point but nothing is mounted yet.
        let f = try fake(ppid: 4242, mounted: false, listed: { _ in true })
        XCTAssertThrowsError(try f.drv.loadedTape(in: "1")) { XCTAssertTrue("\($0)".contains("being mounted by another AlphaReplica"), "\($0)") }
        XCTAssertThrowsError(try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118"))) {
            XCTAssertTrue("\($0)".contains("being mounted by another AlphaReplica"), "\($0)")
        }
        // Even one this process started (or an orphan): it is not a mounted leftover yet.
        let own = try fake(ppid: getpid(), mounted: false, listed: { _ in true })
        XCTAssertThrowsError(try own.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118")))
        XCTAssertFalse(exists(f.ranMkltfs) || exists(own.ranMkltfs))
    }

    func testFormatRefusesAnotherProgramsMount() throws {
        let f = try fake(ppid: 1, mounted: false, listed: { _ in true }, mountPoint: "/Users/x/Library/Application Support/Canister/.MountIndexData/1")
        XCTAssertThrowsError(try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118")))
        XCTAssertFalse(exists(f.ranMkltfs))
        XCTAssertFalse(exists(f.ranUmount))
    }

    func testFormatRefusesAMountNobodyOwns() throws {
        // Mounted, but no ltfs in the process list: who holds it is unknown.
        let f = try fake(ppid: 1, mounted: true, listed: { _ in false })
        XCTAssertThrowsError(try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118"))) {
            XCTAssertTrue("\($0)".contains("umount \"\(f.mp)\""), "\($0)")
        }
        XCTAssertFalse(exists(f.ranMkltfs))
    }

    /// Erasing needs the volume confirmed in the drive; a tape that reads blank has none.
    func testEraseOfATapeThatReadsBlankIsRefused() throws {
        let f = try fake(ppid: 1, mounted: false)
        XCTAssertThrowsError(try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118", erase: true, current: "ARCLTO8_117"))) {
            XCTAssertTrue("\($0)".contains("not “ARCLTO8_117”"), "\($0)")
        }
        XCTAssertFalse(exists(f.ranMkltfs))
        // The same tape formats without erasing.
        try f.drv.format(drive: "1", TapeFormat(name: "ARCLTO8_118", serial: "ABC118"))
        XCTAssertTrue(exists(f.ranMkltfs))
    }
}

/// 0.2.8: a session notices its tape's mount going away and seals nothing after that.
extension TapeSessionTests {
    func session(_ driver: TapeDriver, _ cat: TapeCatalog, units: [TapeSession.Unit],
                 onStatus: @escaping (String) -> Void) throws -> TapeSession.Result {
        var o = CopyOptions(); o.bufferSize = 1 << 16
        let s = TapeSession(driver: driver, catalog: cat)
        s.holdFullSpeed = false
        let lock = NSLock()
        return try s.write(units: units, to: "ARCLTO8_117", drive: "0", generation: 8, formatIfBlank: true, options: o) { e in
            if case .status(let t) = e { lock.lock(); onStatus(t); lock.unlock() }
        }
    }

    func threeUnits() throws -> [TapeSession.Unit] {
        try ["A", "B", "C"].map { TapeSession.Unit(name: $0, source: try makeFilm($0, files: 2), pathOnTape: $0, bytes: 100_001) }
    }

    func testMountLostBetweenTwoUnitsStopsTheSession() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        var statuses: [String] = []
        XCTAssertThrowsError(try session(driver, cat, units: try threeUnits()) { s in
            statuses.append(s)
            if s.hasPrefix("Writing B") { driver.mountLost = true }   // B was checked; C will not be
        }) { e in
            XCTAssertTrue(e is TapeSession.MountLost, "\(e)")
            XCTAssertTrue("\(e)".contains("before writing C"), "\(e)")
            XCTAssertTrue("\(e)".contains("Nothing was sealed"), "\(e)")
        }
        XCTAssertFalse(statuses.contains { $0.hasPrefix("Writing C") || $0.hasPrefix("Reading back") || $0 == "Writing the LTFS index" }, "\(statuses)")
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_117").count, 0, "nothing catalogued")
    }

    func testMountLostDuringReadBackKeepsOnlyWhatWasSealedBefore() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        XCTAssertThrowsError(try session(driver, cat, units: try threeUnits()) { s in
            if s.hasPrefix("Reading back B") { driver.mountLost = true }   // B is read back, then the check before cataloguing fails
        }) { e in
            XCTAssertTrue("\(e)".contains("before cataloguing B"), "\(e)")
            XCTAssertTrue("\(e)".contains("Sealed before that, and catalogued: A."), "\(e)")
        }
        let files = try cat.files(onTape: "ARCLTO8_117")
        XCTAssertEqual(Set(files.map { String($0.path.prefix(1)) }), ["A"], "only A, sealed before the mount was lost")
    }

    func testAFailedIndexSyncStopsBeforeReadingBack() throws {
        final class NoSync: TapeDriver {
            let inner: FolderTapeDriver
            init(_ d: FolderTapeDriver) { inner = d }
            var name: String { inner.name }
            func drives() throws -> [TapeDrive] { try inner.drives() }
            func loadedTape(in drive: String) throws -> String? { try inner.loadedTape(in: drive) }
            func format(drive: String, _ format: TapeFormat) throws { try inner.format(drive: drive, format) }
            func mount(drive: String) throws -> URL { try inner.mount(drive: drive) }
            func unmount(drive: String) throws { try inner.unmount(drive: drive) }
            func syncIndex(drive: String) throws { throw TapeError("Drive 0 is not mounted for writing.") }
            func preflight() -> [PreflightCheck] { inner.preflight() }
        }
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let folder = FolderTapeDriver(library: root.appendingPathComponent("library"))
        folder.load(nil)
        var statuses: [String] = []
        XCTAssertThrowsError(try session(NoSync(folder), cat, units: try threeUnits()) { statuses.append($0) }) {
            XCTAssertTrue("\($0)".contains("LTFS did not write the index"), "\($0)")
        }
        XCTAssertFalse(statuses.contains { $0.hasPrefix("Reading back") })
        XCTAssertEqual(try cat.files(onTape: "ARCLTO8_117").count, 0)
    }

    func testRestoreNoticesALostMount() throws {
        let cat = try TapeCatalog(url: root.appendingPathComponent("tapes.sqlite"))
        let driver = FolderTapeDriver(library: root.appendingPathComponent("library"))
        driver.load(nil)
        let units = [TapeSession.Unit(name: "A", source: try makeFilm("A", files: 2), pathOnTape: "A", bytes: 100_001)]
        XCTAssertTrue(try session(driver, cat, units: units) { _ in }.isComplete)
        XCTAssertThrowsError(try TapeRestore.restore(paths: ["A"], tape: "ARCLTO8_117", drive: "0", driver: driver, catalog: cat,
                                                     destination: root.appendingPathComponent("RESTORE")) { _ in driver.mountLost = true }) {
            XCTAssertTrue("\($0)".contains("no longer mounted"), "\($0)")
        }
    }
}
