import XCTest
import Foundation
@testable import ReplicaTape
import ReplicaHash
import ReplicaMHL

/// A tape nobody catalogued here, inserted and read (TAPE › Drive › Read its contents, `replica tape
/// index`): its list, the hashes its own lists give, then a restore verified against them.
final class TapeReadContentsTests: XCTestCase {
    var root: URL!
    var library: URL { root.appendingPathComponent("library") }
    var tape: URL { library.appendingPathComponent("ARCLTO8_050") }
    static let card = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ReplicaMHLTests/Fixtures/ascmhl-reference-card")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-read-contents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tape, withIntermediateDirectories: true)
        // A card with its ASC MHL history, as Hedge or AlphaReplica leave it.
        try FileManager.default.createDirectory(at: tape.appendingPathComponent("FILM"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.card, to: tape.appendingPathComponent("FILM/CARD_A"))
        for junk in ["FILM/CARD_A/.DS_Store", "FILM/CARD_A/Clips/.DS_Store"] { try? FileManager.default.removeItem(at: tape.appendingPathComponent(junk)) }
        // Sound with a legacy MHL beside it (paths from the list's own folder), and a file nothing hashes.
        let wav = tape.appendingPathComponent("FILM/SOUND/x.wav")
        try FileManager.default.createDirectory(at: wav.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<5000).map { UInt8($0 % 13) }).write(to: wav)
        let h = try FileHasher.hash(url: wav, algorithms: [.xxh64])[.xxh64]!
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.1"><creatorinfo><tool>ShotPut</tool></creatorinfo>
        <hash><file>SOUND/x.wav</file><size>5000</size><lastmodificationdate>2026-01-01T00:00:00Z</lastmodificationdate><xxhash64be>\(h)</xxhash64be></hash>
        </hashlist>
        """.write(to: tape.appendingPathComponent("FILM/sound.mhl"), atomically: true, encoding: .utf8)
        try Data(repeating: 7, count: 300).write(to: tape.appendingPathComponent("FILM/notes.bin"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func catalogue() throws -> TapeCatalog { try TapeCatalog(url: root.appendingPathComponent("cat/tapes.sqlite")) }
    func driver() -> FolderTapeDriver { let d = FolderTapeDriver(library: library); d.load("ARCLTO8_050"); return d }

    func testReadsTheListAndTheHashesTheTapeCarries() throws {
        let cat = try catalogue(), d = driver()
        let r = try TapeIndexer.readTape(drive: "0", tape: "ARCLTO8_050", driver: d, catalog: cat, hash: false)
        XCTAssertEqual(r.hashed, 0, "no file is read for its hash")
        XCTAssertEqual(r.fromLists, 3, "A.mov and B.wav from the ASC MHL, x.wav from the legacy list")
        XCTAssertTrue(r.unreadable.isEmpty, "\(r.unreadable)")
        let rows = Dictionary(try cat.files(onTape: "ARCLTO8_050").map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(rows["FILM/CARD_A/Clips/A.mov"]?.xxh128, "b5e9c1ad071b3e7fc779cfaa5e523818")
        XCTAssertEqual(rows["FILM/CARD_A/B.wav"]?.xxh128, "2dd14c58de375af4baef15e081834146")
        XCTAssertNotNil(rows["FILM/SOUND/x.wav"]?.xxh64)
        XCTAssertNil(rows["FILM/notes.bin"]?.xxh64)
        XCTAssertEqual(try cat.tape("ARCLTO8_050")?.origin, "replica")
        XCTAssertTrue(d.mountLog.allSatisfy { $0.readOnly }, "read-only only")
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: tape.appendingPathComponent("FILM").path), "unmounted after: the simulated read-only mount gives the write permission back")
    }

    func testRestoreOfATapeReadHereIsVerifiedAgainstItsLists() throws {
        let cat = try catalogue(), d = driver()
        _ = try TapeIndexer.readTape(drive: "0", tape: "ARCLTO8_050", driver: d, catalog: cat, hash: false)
        let dest = root.appendingPathComponent("RESTORE")
        let r = try TapeRestore.restore(paths: ["FILM"], tape: "ARCLTO8_050", drive: "0", driver: d, catalog: cat, destination: dest)
        XCTAssertTrue(r.isVerified, "\(r.catalogMismatches) \(r.notInCatalogue) \(r.notRestored)")
        XCTAssertGreaterThan(r.withoutHash, 0, "notes.bin and the lists themselves: checked against the tape only")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("FILM/CARD_A/Clips/A.mov").path))

        // A clip that changed on the tape since its MHL was written is caught.
        try Data("HELLO".utf8).write(to: tape.appendingPathComponent("FILM/CARD_A/Clips/A.mov"))
        let r2 = try TapeRestore.restore(paths: ["FILM/CARD_A"], tape: "ARCLTO8_050", drive: "0", driver: d, catalog: cat,
                                         destination: root.appendingPathComponent("RESTORE2"))
        XCTAssertEqual(r2.catalogMismatches, ["FILM/CARD_A/Clips/A.mov"])
        XCTAssertFalse(r2.isVerified)
    }

    func testHashReadsEveryFile() throws {
        let cat = try catalogue(), d = driver()
        let r = try TapeIndexer.readTape(drive: "0", tape: "ARCLTO8_050", driver: d, catalog: cat, hash: true)
        XCTAssertEqual(r.hashed, r.files)
        XCTAssertTrue(try cat.files(onTape: "ARCLTO8_050").allSatisfy { $0.xxh64 != nil && $0.xxh128 != nil })
    }

    func testAnotherTapeInTheDriveIsNotRead() throws {
        let cat = try catalogue(), d = driver()
        XCTAssertThrowsError(try TapeIndexer.readTape(drive: "0", tape: "ARCLTO8_051", driver: d, catalog: cat, hash: false))
        XCTAssertNil(try cat.tape("ARCLTO8_051"))
        XCTAssertNil(try cat.tape("ARCLTO8_050"))
    }

    func testAListThatCannotBeReadIsNamedAndTheRestKept() throws {
        try "not xml at all".write(to: tape.appendingPathComponent("FILM/CARD_A/ascmhl/ascmhl_chain.xml"), atomically: true, encoding: .utf8)
        let cat = try catalogue()
        let r = try TapeIndexer.readTape(drive: "0", tape: "ARCLTO8_050", driver: driver(), catalog: cat, hash: false)
        XCTAssertEqual(r.unreadable.map(\.path), ["FILM/CARD_A/ascmhl"])
        XCTAssertEqual(r.fromLists, 1, "the legacy list still gives x.wav")
        XCTAssertEqual(r.files, try cat.files(onTape: "ARCLTO8_050").count)
    }
}
