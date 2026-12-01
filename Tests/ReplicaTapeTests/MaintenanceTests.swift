import XCTest
@testable import ReplicaTape

final class MaintenanceTests: XCTestCase {
    /// `system_profiler SPSASDataType -xml` captured on the archive Mac (2026-12-01).
    var archiveMacXML: Data {
        get throws {
            let u = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent("archive-mac-SPSASDataType.xml")
            return try Data(contentsOf: u)
        }
    }

    func testInventoryFindsTheTapeDriveOnly() throws {
        let drives = TapeHardware.parse(systemProfilerXML: try archiveMacXML)
        XCTAssertEqual(drives.count, 2, "the archive Mac has two LTO-8 drives; the LaCie RAID and the ATTO virtual SES are not tape drives")
        XCTAssertEqual(Set(drives.compactMap(\.sasAddress)).count, 2)
        let d = try XCTUnwrap(drives.first)
        XCTAssertEqual(d.vendor, "QUANTUM")
        XCTAssertEqual(d.model, "ULTRIUM-HH8")
        XCTAssertEqual(d.firmware, "S2T5")
        XCTAssertEqual(d.generation, 8)
        XCTAssertTrue(d.isHalfHeight)
        XCTAssertEqual(d.adapter, "ATTO Technology, Inc. ATTO ExpressSAS H1280 GT")
    }

    func testFirmwareStatus() {
        let c = FirmwareCatalog.builtIn
        let hh8 = TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH8", firmware: "S2T5")
        XCTAssertEqual(c.status(of: hh8), .upToDate("S2T5"))
        var old = hh8; old.firmware = "S2T4"
        XCTAssertEqual(c.status(of: old), .updateAvailable(current: "S2T4", latest: "S2T5"))
        var newer = hh8; newer.firmware = "S2T6"
        XCTAssertEqual(c.status(of: newer), .newerThanCatalogue(current: "S2T6", latest: "S2T5"))
        if case .unknown = c.status(of: TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH8", firmware: "Q2V4")) {} else { XCTFail("other family") }
        if case .vendorLocked = c.status(of: TapeHardware(vendor: "HP", model: "Ultrium 8-SCSI", firmware: "J4DB")) {} else { XCTFail("HPE") }
        XCTAssertEqual(c.status(of: TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH9", firmware: "T3Q0")), .updateAvailable(current: "T3Q0", latest: "T3Q1"))
        XCTAssertEqual(TapeHardware(vendor: "HP", model: "Ultrium 9-SCSI", firmware: "").generation, 9)
    }

    func testCatalogueOverrideFile() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fw-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: u) }
        var c = FirmwareCatalog.builtIn
        c.entries[1].latest = "S2T6"
        try JSONEncoder().encode(c).write(to: u)
        XCTAssertEqual(FirmwareCatalog.current(overrideURL: u).status(of: TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH8", firmware: "S2T5")),
                       .updateAvailable(current: "S2T5", latest: "S2T6"))
    }

    func testFirmwarePreflightRefusesEverythingRisky() throws {
        let hh8 = TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH8", firmware: "S2T4")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("LTO8_S2T5.sas_hh.fmrz"); try Data([1]).write(to: good)
        let wrongGen = dir.appendingPathComponent("LTO9_T3Q1.sas_hh.fmrz"); try Data([1]).write(to: wrongGen)
        let tool = URL(fileURLWithPath: "/bin/echo")
        let idle = "  1 /sbin/launchd\n"
        let one = ITDTTool.Device(name: "tape0", model: "ULTRIUM-HH8", firmware: "S2T4", serial: "SN0001")
        XCTAssertEqual(ITDTTool.preflight(drive: hh8, file: good, confirmation: "sn0001", tool: tool, processList: idle, target: one, scanned: [one]), [])
        XCTAssertTrue(ITDTTool.preflight(drive: hh8, file: good, confirmation: "", tool: tool, processList: idle, target: one, scanned: [one])
            .contains(.notConfirmed("SN0001")))
        XCTAssertTrue(ITDTTool.preflight(drive: hh8, file: wrongGen, confirmation: "SN0001", tool: tool, processList: idle, target: one, scanned: [one])
            .contains(.wrongFile("LTO9_T3Q1.sas_hh.fmrz is not for an LTO-8 drive.")))
        XCTAssertTrue(ITDTTool.preflight(drive: hh8, file: good, confirmation: "SN0001", tool: nil, processList: idle, target: one, scanned: [one]).contains(.noITDT))
        let canister = """
         8848 /Applications/Canister.app/Contents/MacOS/Canister
        68942 /usr/local/canister/bin/ltfs /Users/x/Library/Application Support/Canister/.MountIndexData/1 -o devname=0 -o volname=ARCLTO8_114 -f
        """
        let r = ITDTTool.preflight(drive: hh8, file: good, confirmation: "ULTRIUM-HH8", tool: tool, processList: canister)
        XCTAssertTrue(r.contains(.ltoAppRunning("Canister")))
        XCTAssertTrue(r.contains { if case .driveBusy = $0 { return true }; return false })
        XCTAssertTrue(ITDTTool.preflight(drive: TapeHardware(vendor: "HP", model: "Ultrium 8-SCSI", firmware: "J4DB"), file: good,
                                         confirmation: "Ultrium 8-SCSI", tool: tool, processList: idle).contains(.hpeDrive))
    }

    func testUpdateFirmwareDrivesITDTScriptingMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("itdt-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("itdt")
        try """
        #!/bin/bash
        echo "cwd=$(pwd)"
        echo "args=$*"
        echo "Firmware download ... PASSED"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let fw = dir.appendingPathComponent("input/LTO8_S2T5.sas_hh.fmrz")
        var lines: [String] = []
        let r = ITDTTool.updateFirmware(tool: fake, device: "tape1", file: fw) { lines.append($0) }
        XCTAssertTrue(r.passed, r.output)
        XCTAssertTrue(r.output.contains("args=-f tape1 ucode \(fw.path)"), "the chosen device, never a default")
        XCTAssertTrue(r.output.contains("cwd=") && r.output.contains(dir.lastPathComponent), "runs from ITDT's folder: \(r.output)")
        XCTAssertTrue(lines.contains { $0.contains("PASSED") })
        try "#!/bin/bash\necho 'Firmware download ... FAILED'\nexit 0\n".write(to: fake, atomically: true, encoding: .utf8)
        XCTAssertFalse(ITDTTool.updateFirmware(tool: fake, device: "tape1", file: fw).passed)
    }
}

final class ToolOrderTests: XCTestCase {
    /// Security review L2: firmware is flashed with the installed ITDT before a copy in the home folder.
    func testITDTPrefersTheApplicationsCopy() {
        let c = ITDTTool.candidates(home: "/Users/someone")
        XCTAssertEqual(c.first, "/Applications/ITDT/itdt")
        XCTAssertLessThan(c.firstIndex(of: "/Applications/ITDT/itdt")!, c.firstIndex(of: "/Users/someone/ITDT/itdt")!)
        XCTAssertTrue(Components.userCanReplace(FileManager.default.temporaryDirectory.appendingPathComponent("x").path))
        XCTAssertFalse(Components.userCanReplace("/usr/bin/true"))
    }
}

/// Security review L6 (and its review): firmware goes only to the drive the operator picked by serial
/// number from ITDT's own list, two identical drives included; never to a default "tape0".
final class FirmwareSafetyTests: XCTestCase {
    let hh8 = TapeHardware(vendor: "QUANTUM", model: "ULTRIUM-HH8", firmware: "S2T4")
    let tool = URL(fileURLWithPath: "/bin/echo"), idle = "  1 /sbin/launchd\n"
    var dir: URL!
    var file: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("LTO8_S2T5.sas_hh.fmrz"); try Data([1, 2, 3]).write(to: file)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testScanParsing() {
        let out = """
        Scanning SCSI Bus ...
        #0 tape0 - [ULTRIUM-HH8]-[S2T5] S/N:HU1111AAAA H0-B0-T0-L0 (Generic-Device)
        #1 /dev/IBMtape1 - [ULTRIUM-HH8]-[S2T5] S/N:HU2222BBBB H0-B0-T1-L0 (Generic-Device)
        #2 something without a serial
        Exit with code: 0
        """
        XCTAssertEqual(ITDTTool.parseScan(out), [.init(name: "tape0", model: "ULTRIUM-HH8", firmware: "S2T5", serial: "HU1111AAAA"),
                                                 .init(name: "/dev/IBMtape1", model: "ULTRIUM-HH8", firmware: "S2T5", serial: "HU2222BBBB")])
    }

    func testTwoIdenticalDrivesTheChosenOneOnly() {
        let a = ITDTTool.Device(name: "tape0", model: "ULTRIUM-HH8", firmware: "S2T4", serial: "HU1111AAAA")
        let b = ITDTTool.Device(name: "tape1", model: "ULTRIUM-HH8", firmware: "S2T4", serial: "HU2222BBBB")
        func check(_ target: ITDTTool.Device?, _ scanned: [ITDTTool.Device], _ confirm: String) -> [ITDTTool.Refusal] {
            ITDTTool.preflight(drive: hh8, file: file, confirmation: confirm, tool: tool, processList: idle, target: target, scanned: scanned)
        }
        XCTAssertEqual(check(b, [a, b], "HU2222BBBB"), [], "two identical drives: fine once one is chosen by serial")
        XCTAssertEqual(check(nil, [a, b], ""), [.noTarget], "no default device")
        XCTAssertEqual(check(b, [a, b], "HU1111AAAA"), [.notConfirmed("HU2222BBBB")], "the serial typed must be the chosen drive's")
        XCTAssertEqual(check(b, [a, b], "ULTRIUM-HH8"), [.notConfirmed("HU2222BBBB")], "the model no longer confirms anything")
        let dup = ITDTTool.Device(name: "tape2", model: "ULTRIUM-HH8", firmware: "S2T4", serial: "HU2222BBBB")
        XCTAssertTrue(check(b, [a, b, dup], "HU2222BBBB").contains { if case .ambiguousTarget = $0 { return true }; return false })
        XCTAssertTrue(check(b, [a], "HU2222BBBB").contains { if case .ambiguousTarget = $0 { return true }; return false }, "not in ITDT's list")
        let lto9 = ITDTTool.Device(name: "tape3", model: "ULTRIUM-HH9", firmware: "T3Q0", serial: "HU3333CCCC")
        XCTAssertTrue(check(lto9, [a, lto9], "HU3333CCCC").contains { if case .ambiguousTarget = $0 { return true }; return false }, "other model")
    }

    func testPublishedChecksum() throws {
        let one = ITDTTool.Device(name: "tape0", model: "ULTRIUM-HH8", firmware: "S2T4", serial: "SN1")
        let sha = try MacFUSEInstaller.sha256(of: file)
        var c = FirmwareCatalog.builtIn
        c.entries[1].sha256 = String(repeating: "a", count: 64)
        XCTAssertTrue(ITDTTool.preflight(drive: hh8, file: file, confirmation: "SN1", tool: tool, processList: idle, target: one, scanned: [one],
                                         fileSHA256: sha, catalog: c).contains { if case .wrongFile = $0 { return true }; return false })
        c.entries[1].sha256 = sha
        XCTAssertEqual(ITDTTool.preflight(drive: hh8, file: file, confirmation: "SN1", tool: tool, processList: idle, target: one, scanned: [one],
                                          fileSHA256: sha, catalog: c), [])
        // An older firmware.json without checksums still decodes.
        let old = #"{"updated":"2026-12-01","entries":[{"vendor":"QUANTUM","model":"ULTRIUM-HH8","latest":"S2T5","downloadPage":"x","checked":"2026-12-01"}]}"#
        XCTAssertNil(try JSONDecoder().decode(FirmwareCatalog.self, from: Data(old.utf8)).entries.first?.sha256)
    }
}
