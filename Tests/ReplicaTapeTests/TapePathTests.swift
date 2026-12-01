import XCTest
@testable import ReplicaTape
import ReplicaEngine

/// Security review H2: a planning tool (Cockpit) decides where files land on the tape and
/// which folder is read. Neither may reach outside the tape or the allowed folders.
final class TapePathTests: XCTestCase {
    var tmp: URL!
    let fm = FileManager.default
    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("replica-tapepath-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: tmp) }

    /// The reviewer's probe: pathOnTape "../../outside/LaunchAgents" wrote outside the tape mount
    /// (on a real Mac, ~/Library/LaunchAgents: code that runs at login).
    func testPathOnTapeCannotEscapeTheTape() throws {
        let src = tmp.appendingPathComponent("planner-chosen-folder")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: src.appendingPathComponent("evil.plist"))
        let driver = FolderTapeDriver(library: tmp.appendingPathComponent("library"))
        try driver.format(drive: "0", name: "TAPE_001", serial: "000001")
        let cat = try TapeCatalog(url: tmp.appendingPathComponent("cat.sqlite"))
        var events: [String] = []
        for evil in ["../../outside/LaunchAgents", "/tmp/abs", "a/../../x", "a//b", "./x", "x/", "", "ok\n/x"] {
            let unit = TapeSession.Unit(name: "Composition item", source: src, pathOnTape: evil, bytes: 7)
            let r = try TapeSession(driver: driver, catalog: cat).write(units: [unit], to: "TAPE_001", drive: "0", generation: 8,
                                                                        formatIfBlank: false, options: CopyOptions()) { e in
                if case .status(let s) = e { events.append(s) }
            }
            XCTAssertTrue(r.sealedUnits.isEmpty, evil)
            XCTAssertEqual(r.failedUnits.map(\.unit), ["Composition item"], evil)
        }
        XCTAssertFalse(fm.fileExists(atPath: tmp.appendingPathComponent("outside/LaunchAgents/evil.plist").path), "landed outside the tape")
        XCTAssertFalse(fm.fileExists(atPath: tmp.appendingPathComponent("outside").path))
        XCTAssertTrue(events.contains { $0.hasPrefix("Refused") })
    }

    func testValidation() throws {
        for ok in ["Film", "Film/MASTER", "Le film 2026", "ARCLTO8_117 copy/A"] { XCTAssertNoThrow(try TapePath.validate(ok), ok) }
        for bad in ["", "/abs", "..", "../x", "a/..", "a/./b", "a//b", "a/", "tab\there", "nul\u{0}x", "del\u{7F}"] {
            XCTAssertThrowsError(try TapePath.validate(bad), bad)
        }
        XCTAssertThrowsError(try TapePath.source("relative/folder"))
        XCTAssertThrowsError(try TapePath.source("/Volumes/RAID/../../etc"))
        XCTAssertEqual(try TapePath.source("/Volumes/RAID/Film").path, "/Volumes/RAID/Film")
    }

    /// A folder already on the tape that is a link to somewhere else is not followed out of the tape.
    func testLinkOnTheTapeIsNotFollowedOutside() throws {
        let tape = tmp.appendingPathComponent("tape"), outside = tmp.appendingPathComponent("outside")
        try fm.createDirectory(at: tape, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: tape.appendingPathComponent("Film"), withDestinationURL: outside)
        XCTAssertThrowsError(try TapePath.destination(for: "Film/MASTER", root: tape))
        XCTAssertEqual(try TapePath.destination(for: "Other/MASTER", root: tape).path, tape.appendingPathComponent("Other/MASTER").standardizedFileURL.path)
    }

    func testAllowedSourceRoots() throws {
        let raid = tmp.appendingPathComponent("RAID"), other = tmp.appendingPathComponent("RAIDX")
        let film = raid.appendingPathComponent("Film")
        for d in [film, other] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        XCTAssertTrue(TapePath.isAllowed(source: other, roots: []), "an empty list allows everything (today's behaviour)")
        XCTAssertTrue(TapePath.isAllowed(source: film, roots: [raid.path]))
        XCTAssertTrue(TapePath.isAllowed(source: raid, roots: [raid.path + "/"]))
        XCTAssertFalse(TapePath.isAllowed(source: other, roots: [raid.path]), "a sibling with the same prefix is not inside")
        XCTAssertFalse(TapePath.isAllowed(source: URL(fileURLWithPath: "/Users"), roots: [raid.path]))
        // A link inside an allowed root that points elsewhere does not count as inside.
        try fm.createSymbolicLink(at: raid.appendingPathComponent("escape"), withDestinationURL: other)
        XCTAssertFalse(TapePath.isAllowed(source: raid.appendingPathComponent("escape"), roots: [raid.path]))

        // The session refuses a unit outside the list before touching the drive.
        let driver = FolderTapeDriver(library: tmp.appendingPathComponent("library"))
        driver.load(nil)
        let cat = try TapeCatalog(url: tmp.appendingPathComponent("cat.sqlite"))
        try Data("x".utf8).write(to: other.appendingPathComponent("a.mov"))
        let r = try TapeSession(driver: driver, catalog: cat).write(units: [.init(name: "Other", source: other, pathOnTape: "Other", bytes: 1)],
                                                                    to: "TAPE_002", drive: "0", generation: 8, formatIfBlank: true,
                                                                    options: CopyOptions(), allowedSourceRoots: [raid.path])
        XCTAssertEqual(r.failedUnits.map(\.unit), ["Other"])
        XCTAssertNil(try driver.loadedTape(in: "0"), "the blank tape was not formatted for a refused unit")
    }
}

/// Security review L4: tape names come from tapes, catalogues and Cockpit; they are never paths.
final class TapeNameSafetyTests: XCTestCase {
    func testNames() {
        for ok in ["ARCLTO8_117", "ARCLTO7_029(ltfs)", "LTO 7 client"] { XCTAssertTrue(TapeName.isSafe(ok), ok) }
        for bad in ["", "..", ".hidden", "../../x", "a/b", "a\\b", "a:b", "tab\tx", " lead"] { XCTAssertFalse(TapeName.isSafe(bad), bad) }
        XCTAssertEqual(TapeName.safeFileName("../../LaunchAgents/x"), "-..-LaunchAgents-x")
        XCTAssertEqual(TapeName.safeFileName(".."), "Untitled")
        XCTAssertEqual(TapeName.safeFileName("ARCLTO8_117"), "ARCLTO8_117")
    }

    func testExportAndSessionKeepNamesInsideTheirFolder() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("replica-tapename-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let cat = try TapeCatalog(url: tmp.appendingPathComponent("cat.sqlite"))
        try cat.upsertTape("../../evil", generation: 8, capacity: 0, origin: "canister")
        try cat.addFiles([TapeCatalog.FileRow(tape: "../../evil", path: "a.mov", size: 1, modified: nil, xxh64: nil, xxh128: nil)])
        let export = tmp.appendingPathComponent("deep/Export")
        XCTAssertEqual(try CatalogExport.exportAll(catalog: cat, to: export), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("evil.jsonl").path), "written outside the export folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.appendingPathComponent("tapes").path), ["-..-evil.jsonl"])

        let driver = FolderTapeDriver(library: tmp.appendingPathComponent("library"))
        driver.load(nil)
        XCTAssertThrowsError(try driver.format(drive: "0", name: "../victim", serial: "1"))
        XCTAssertThrowsError(try TapeSession(driver: driver, catalog: cat).write(units: [], to: "../victim", drive: "0", generation: 8,
                                                                                  formatIfBlank: true, options: CopyOptions()))
    }
}
