import XCTest
@testable import ReplicaMHL
import ReplicaHash

/// The fixture is a folder hashed by the ASC reference tool (ascmhl 1.2,
/// `ascmhl create -h xxh128`). Matching its file, directory and root hashes
/// is what makes our MHLs readable by every other ASC MHL tool.
final class MHLTests: XCTestCase {
    var fixture: URL { Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.appendingPathComponent("ascmhl-reference-card") }

    func testReadsReferenceHistory() throws {
        let h = try MHLHistory.load(root: fixture)
        XCTAssertEqual(h.generations.count, 1)
        let g = h.generations[0].list
        XCTAssertEqual(g.creator.toolName, "ascmhl")
        XCTAssertEqual(g.process, .inPlace)
        XCTAssertEqual(g.files.map(\.path).sorted(), ["B.wav", "Clips/A.mov"])
        XCTAssertEqual(g.files.first { $0.path == "Clips/A.mov" }?.hash(.xxh128), "b5e9c1ad071b3e7fc779cfaa5e523818")
        XCTAssertEqual(g.files.first { $0.path == "Clips/A.mov" }?.size, 5)
        XCTAssertEqual(g.files.first?.hashes.first?.action, .original)
        XCTAssertEqual(g.directories.first?.path, "Clips")
        XCTAssertEqual(g.rootContent.first?.value, "e88e0a903d35ad38826292b304c620bc")
        XCTAssertTrue(h.chainProblems().isEmpty, "\(h.chainProblems())")
    }

    func testDirectoryAndRootHashesMatchReference() throws {
        let ref = try MHLHistory.load(root: fixture).generations[0].list
        let out = MHLDirectoryHasher.compute(files: ref.files, directories: ["Clips": nil], hashDate: Date())
        XCTAssertEqual(out.rootContent.first?.value, "e88e0a903d35ad38826292b304c620bc")
        XCTAssertEqual(out.rootStructure.first?.value, "563731adc050df2022404938cda69d1b")
        let clips = out.directories.first { $0.path == "Clips" }
        XCTAssertEqual(clips?.content.first?.value, "f91fa2c012147a5094b7d1a3eb7f796d")
        XCTAssertEqual(clips?.structure.first?.value, "05299bc09685201312f63a2f653167a5")
    }

    func testVerifierPassesReferenceAndCatchesTampering() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("replica-mhl-\(UUID())")
        try FileManager.default.copyItem(at: fixture, to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var r = try MHLVerifier.verify(root: tmp)
        XCTAssertTrue(r.isClean)
        XCTAssertEqual(r.verified.sorted(), ["B.wav", "Clips/A.mov"])

        try Data("hellO".utf8).write(to: tmp.appendingPathComponent("Clips/A.mov"))
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("B.wav"))
        try Data("x".utf8).write(to: tmp.appendingPathComponent("new.txt"))
        r = try MHLVerifier.verify(root: tmp)
        XCTAssertEqual(r.mismatched.map(\.path), ["Clips/A.mov"])
        XCTAssertEqual(r.missing, ["B.wav"])
        XCTAssertEqual(r.unrecorded, ["new.txt"])
        XCTAssertFalse(r.isClean)
    }

    func testChainDetectsAlteredGeneration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("replica-mhl-\(UUID())")
        try FileManager.default.copyItem(at: fixture, to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let h = try MHLHistory.load(root: tmp)
        let gen = h.folder.appendingPathComponent(h.generations[0].fileName)
        var s = try String(contentsOf: gen, encoding: .utf8)
        s = s.replacingOccurrences(of: "b5e9c1ad071b3e7fc779cfaa5e523818", with: "00000000000000000000000000000000")
        try s.write(to: gen, atomically: true, encoding: .utf8)
        XCTAssertEqual(try MHLHistory.load(root: tmp).chainProblems().count, 1)
    }

    func testWriteReadRoundTripAndAppend() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("replica-mhl-\(UUID())/A001 & <card>")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }
        let now = Date(timeIntervalSince1970: 1_764_590_000)
        let files = [MHLFileEntry(path: "Clip & \"1\".mov", size: 12, creationDate: now, lastModificationDate: now,
                                  hashes: [MHLHash(algorithm: .xxh128, value: "71ca0415f22a1a06bb3fc537ef69de9a", action: .original, hashDate: now),
                                           MHLHash(algorithm: .md5, value: "55fceef4376d46ed539f802185e9fe9b", action: .original, hashDate: now)])]
        let dirs = MHLDirectoryHasher.compute(files: files, directories: [:], hashDate: now)
        let list = MHLHashList(creator: MHLCreatorInfo(creationDate: now, hostName: "host", authors: [MHLAuthor(name: "A. Dupont", role: "DIT")]),
                               process: .transfer, rootContent: dirs.rootContent, rootStructure: dirs.rootStructure, files: files)
        let h = try MHLHistory.load(root: tmp)
        let url1 = try h.append(list)
        XCTAssertTrue(url1.lastPathComponent.hasPrefix("0001_A001 & <card>_"))
        try h.append(list)

        let back = try MHLHistory.load(root: tmp)
        XCTAssertEqual(back.generations.map(\.sequence), [1, 2])
        XCTAssertTrue(back.chainProblems().isEmpty)
        let g = back.generations[0].list
        XCTAssertEqual(g.files.first?.path, "Clip & \"1\".mov")
        XCTAssertEqual(g.files.first?.hash(.md5), "55fceef4376d46ed539f802185e9fe9b")
        XCTAssertEqual(g.creator.authors.first?.role, "DIT")
        XCTAssertEqual(g.process, .transfer)
        XCTAssertEqual(g.files.first?.lastModificationDate, now)
    }

    func testDatesUseNumericOffsetNeverZ() {
        let s = MHLDate.string(Date(timeIntervalSince1970: 0))
        XCTAssertFalse(s.hasSuffix("Z"))
        XCTAssertTrue(s.range(of: #"[+-]\d\d:\d\d$"#, options: .regularExpression) != nil, s)
        XCTAssertEqual(MHLDate.parse("2026-12-01T13:11:21.862411+01:00")?.timeIntervalSince1970 ?? 0, 1_796_127_081.862411, accuracy: 0.001)
        XCTAssertEqual(MHLDate.generationStamp(Date(timeIntervalSince1970: 1_796_127_081)), "2026-12-01_121121Z")
    }

    func testIgnorePatterns() {
        let i = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + ["Proxies/"])
        XCTAssertTrue(i.isIgnored(relativePath: "Clip/.DS_Store", isDirectory: false))
        XCTAssertTrue(i.isIgnored(relativePath: "ascmhl", isDirectory: true))
        XCTAssertTrue(i.isIgnored(relativePath: "Clip/._A001.mov", isDirectory: false))
        XCTAssertTrue(i.isIgnored(relativePath: "A001.mov.replica-partial", isDirectory: false))
        XCTAssertTrue(i.isIgnored(relativePath: "Proxies", isDirectory: true))
        XCTAssertFalse(i.isIgnored(relativePath: "Proxies", isDirectory: false))
        XCTAssertFalse(i.isIgnored(relativePath: "Clip/A001.mov", isDirectory: false))
    }
}

/// Security review L1: a card's ascmhl/ is outside input.
final class CraftedHistoryTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-crafted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("CARD/ascmhl"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    let empty = "<?xml version=\"1.0\"?><hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\"><hashes/></hashlist>"
    func chain(_ seq: String, _ path: String) throws {
        let x = "<?xml version=\"1.0\"?><ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\"><hashlist sequencenr=\"\(seq)\"><path>\(path)</path><c4>c4x</c4></hashlist></ascmhldirectory>"
        try Data(x.utf8).write(to: root.appendingPathComponent("CARD/ascmhl/ascmhl_chain.xml"))
    }

    func testGenerationOutsideTheFolderIsRefused() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        try Data(empty.utf8).write(to: root.appendingPathComponent("elsewhere/other.mhl"))
        for p in ["../../elsewhere/other.mhl", "../ascmhl/0001_x.mhl", "/etc/hosts", "sub/0001.mhl", "0001_x.txt", ".hidden.mhl", "a&#10;b.mhl"] {
            try chain("1", p)
            XCTAssertThrowsError(try MHLHistory.load(root: root.appendingPathComponent("CARD")), p)
        }
    }

    func testSequenceNumbersOutOfRangeAreRefused() throws {
        try Data(empty.utf8).write(to: root.appendingPathComponent("CARD/ascmhl/0001_x.mhl"))
        for seq in ["9223372036854775807", "0", "-1", "100000", "x"] {
            try chain(seq, "0001_x.mhl")
            XCTAssertThrowsError(try MHLHistory.load(root: root.appendingPathComponent("CARD")), seq)
        }
        try chain("99999", "0001_x.mhl")
        let h = try MHLHistory.load(root: root.appendingPathComponent("CARD"))
        XCTAssertThrowsError(try h.append(MHLHashList(creator: MHLCreatorInfo(), process: .transfer)), "no number left: an error, not a crash")
        try chain("1", "0001_x.mhl")
        XCTAssertEqual(try MHLHistory.load(root: root.appendingPathComponent("CARD")).generations.count, 1)
    }

    /// A generation, the chain or ascmhl/ itself can be a symbolic link on an APFS or HFS+ drive:
    /// a plain name inside ascmhl/ that still leads to a file elsewhere on this Mac. Never followed.
    func testLinkedGenerationChainOrFolderIsRefused() throws {
        let fm = FileManager.default
        let card = root.appendingPathComponent("CARD"), elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data(empty.utf8).write(to: elsewhere.appendingPathComponent("other.mhl"))

        // 1. The generation is a link out of the card.
        try chain("1", "0001_x.mhl")
        try fm.createSymbolicLink(at: card.appendingPathComponent("ascmhl/0001_x.mhl"), withDestinationURL: elsewhere.appendingPathComponent("other.mhl"))
        XCTAssertThrowsError(try MHLHistory.load(root: card), "generation is a link")

        // 2. The same history with a real file loads.
        try fm.removeItem(at: card.appendingPathComponent("ascmhl/0001_x.mhl"))
        try Data(empty.utf8).write(to: card.appendingPathComponent("ascmhl/0001_x.mhl"))
        XCTAssertEqual(try MHLHistory.load(root: card).generations.count, 1)

        // 3. The chain is a link.
        try fm.moveItem(at: card.appendingPathComponent("ascmhl/ascmhl_chain.xml"), to: elsewhere.appendingPathComponent("ascmhl_chain.xml"))
        try fm.createSymbolicLink(at: card.appendingPathComponent("ascmhl/ascmhl_chain.xml"), withDestinationURL: elsewhere.appendingPathComponent("ascmhl_chain.xml"))
        XCTAssertThrowsError(try MHLHistory.load(root: card), "chain is a link")

        // 4. ascmhl/ itself is a link to a complete, valid history somewhere else.
        try fm.removeItem(at: card.appendingPathComponent("ascmhl"))
        try Data(empty.utf8).write(to: elsewhere.appendingPathComponent("0001_x.mhl"))
        try fm.createSymbolicLink(at: card.appendingPathComponent("ascmhl"), withDestinationURL: elsewhere)
        XCTAssertThrowsError(try MHLHistory.load(root: card), "ascmhl/ is a link")

        // A link that leads nowhere is no history at all, as before.
        try fm.removeItem(at: card.appendingPathComponent("ascmhl"))
        try fm.createSymbolicLink(at: card.appendingPathComponent("ascmhl"), withDestinationURL: root.appendingPathComponent("gone"))
        XCTAssertTrue(try MHLHistory.load(root: card).isEmpty)
    }

    func testOversizedHashListIsNotRead() throws {
        let saved = MHLReader.maxFileBytes
        defer { MHLReader.maxFileBytes = saved }
        try Data(empty.utf8).write(to: root.appendingPathComponent("CARD/ascmhl/0001_x.mhl"))
        try chain("1", "0001_x.mhl")
        MHLReader.maxFileBytes = 64
        XCTAssertThrowsError(try MHLHistory.load(root: root.appendingPathComponent("CARD")))
    }
}
