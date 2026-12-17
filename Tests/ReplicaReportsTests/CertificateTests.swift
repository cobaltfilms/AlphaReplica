import XCTest
import PDFKit
@testable import ReplicaReports
import ReplicaEngine
import ReplicaKit
import ReplicaMHL

final class CertificateTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-cert-\(UUID().uuidString)")
        let card = root.appendingPathComponent("A012_SXS/XDROOT/Clip")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        // Enough files to need a second page.
        for i in 1...140 { try Data(repeating: UInt8(i), count: 1000 + i).write(to: card.appendingPathComponent(String(format: "A012C%03d_261201_R3KQ.MXF", i))) }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func runJob() throws -> (CopyResult, CopyOptions) {
        var o = CopyOptions(); o.algorithms = [.xxh128, .md5]
        let spec = CopyJobSpec(source: root.appendingPathComponent("A012_SXS"),
                               destinations: [root.appendingPathComponent("RAID/A012_SXS"), root.appendingPathComponent("NAS/A012_SXS")], options: o)
        return (try CopyEngine(journal: nil).run(spec), o)
    }

    func testWritesPDFCSVAndJSON() throws {
        let (r, o) = try runJob()
        XCTAssertTrue(r.isSealed)
        let info = CardInfo(kind: .sony, media: .camera, formatDescription: "Sony · XAVC / X-OCN", clipCount: 140, reelName: "A012_SXS")
        let cert = Certificate(result: r, options: o, project: ProjectInfo(name: "Projet Exemple", shootDay: "DAY04", operatorName: "A. Dupont"),
                               card: "A012_SXS", info: info, reportNumber: "0012")
        let w = try cert.write(to: root.appendingPathComponent("Reports"))

        let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(w.pdf)))
        XCTAssertGreaterThanOrEqual(pdf.pageCount, 2)
        let text = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
        XCTAssertTrue(text.contains("VERIFIED"))
        XCTAssertTrue(text.contains("Projet Exemple"))
        XCTAssertTrue(text.contains("Page 1 of \(pdf.pageCount)"))
        let someHash = try XCTUnwrap(r.sourceHashes["XDROOT/Clip/A012C140_261201_R3KQ.MXF"]?[.xxh128])
        XCTAssertTrue(text.contains(someHash), "every file's checksum is in the PDF")
        XCTAssertTrue(text.contains(try XCTUnwrap(cert.destinations[0].mhlSHA256)))

        let csv = try String(contentsOf: w.csv, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(csv.first, "path,size,xxh128,md5,destination_1,destination_2")
        XCTAssertEqual(csv.count, 141)
        XCTAssertTrue(csv[1].hasSuffix(",verified,verified"))

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: w.json)) as! [String: Any]
        XCTAssertEqual(json["sealed"] as? Bool, true)
        XCTAssertEqual((json["files"] as? [Any])?.count, 140)
        XCTAssertEqual(cert.files.first?.size, 1001)
    }

    /// « Source » names the one folder of a plain job, every folder of a merged tape item (`CopyResult.sources`).
    func testAMergedResultNamesEveryFolder() throws {
        let (r, o) = try runJob()
        XCTAssertEqual(Certificate(result: r, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "1").source,
                       root.appendingPathComponent("A012_SXS").path)
        let more = root.appendingPathComponent("B012_SXS")
        try FileManager.default.createDirectory(at: more, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 500).write(to: more.appendingPathComponent("extra.mov"))
        let m = try CopyEngine(journal: nil).run(CopyJobSpec(source: root.appendingPathComponent("A012_SXS"), destinations: [root.appendingPathComponent("TAPE/A012_SXS")],
                                                             options: o, mergedSources: [more]))
        XCTAssertTrue(m.isSealed)
        XCTAssertEqual(Certificate(result: m, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "2").source,
                       "\(root.appendingPathComponent("A012_SXS").path) + \(more.path)")
    }

    /// An HDE offload's report gives each clip's size on the card, before compression (Paul, 2026-12-17).
    func testHDEReportShowsTheSourceSize() throws {
        let (r0, o) = try runJob()
        var r = r0
        let clip = "XDROOT/Clip/A012C001_261201_R3KQ.MXF"
        r.transcoded = [clip: "XDROOT/Clip/A012C001_261201_a3KQ.mxf"]
        r.sourceSizes = [clip: 7_654_321_000]
        r.transcoder = "arrirawhde 9.9.9"
        r.sourceByteCount = 9_000_000_000
        let cert = Certificate(result: r, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "0003")
        let f = try XCTUnwrap(cert.files.first { $0.path == clip })
        XCTAssertEqual(f.size, 1001, "the HDE's own size is kept")
        XCTAssertEqual(f.shownSize, 7_654_321_000)
        XCTAssertEqual(cert.files.first { $0.path != clip }?.shownSize, cert.files.first { $0.path != clip }?.size, "a file copied as it is: its size")
        let w = try cert.write(to: root.appendingPathComponent("Reports"))
        let text = (0..<(PDFDocument(url: try XCTUnwrap(w.pdf))?.pageCount ?? 0)).compactMap { PDFDocument(url: w.pdf!)?.page(at: $0)?.string }.joined(separator: "\n")
        XCTAssertTrue(text.lowercased().contains("source size"), "the column says what it shows")
        XCTAssertTrue(text.contains(ByteCount.format(7_654_321_000)))
        let csv = try String(contentsOf: w.csv, encoding: .utf8).split(separator: "\n")
        XCTAssertTrue(csv[0].hasSuffix(",encoded_from,source_size"))
        XCTAssertTrue(try XCTUnwrap(csv.first { $0.hasPrefix(clip + ",") }).hasSuffix(",7654321000"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: w.json)) as! [String: Any]
        let files = try XCTUnwrap(json["files"] as? [[String: Any]])
        XCTAssertEqual((files.first { $0["path"] as? String == clip })?["sourceSize"] as? Int, 7_654_321_000)
    }

    /// "source re-read" only when the source was read again, whatever the option said.
    func testSourceReReadIsWhatWasDone() throws {
        let (r0, o0) = try runJob()
        var o = o0; o.rereadSource = true
        var r = r0; r.sourceHealth.fullyReread = false          // asked, not done (an HDE offload)
        XCTAssertFalse(Certificate(result: r, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "1").rereadSource)
        r.sourceHealth.fullyReread = true
        XCTAssertTrue(Certificate(result: r, options: o0, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "2").rereadSource)
    }

    func testUnsealedCertificateSaysSo() throws {
        let (r0, o) = try runJob()
        var r = r0
        r.destinations[1].state = .failed
        r.destinations[1].failures = [FileFailure(path: "XDROOT/Clip/A012C001_261201_R3KQ.MXF", kind: .mismatch, detail: "test")]
        let cert = Certificate(result: r, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "0001")
        let w = try cert.write(to: root.appendingPathComponent("Reports"))
        let text = PDFDocument(url: w.pdf!)!.page(at: 0)!.string!
        XCTAssertTrue(text.contains("NOT SEALED"))
        XCTAssertTrue(text.contains("mismatch"))
        XCTAssertTrue(try String(contentsOf: w.csv, encoding: .utf8).contains(",verified,failed"))
    }

    /// A failing card is said first, in red, under the verdict; a worn one in amber; a healthy one not at all.
    func testCardHealthIsOnTheCertificate() throws {
        let (r0, o) = try runJob()
        XCTAssertEqual(r0.sourceHealth.verdict, .good)
        func page(_ r: CopyResult, _ name: String) throws -> String {
            let w = try Certificate(result: r, options: o, project: ProjectInfo(), card: name, info: nil, reportNumber: "0001")
                .write(to: root.appendingPathComponent("Reports-\(name)"))
            if let keep = ProcessInfo.processInfo.environment["ALPHAREPLICA_KEEP_PDF"] {
                try? FileManager.default.copyItem(at: w.pdf!, to: URL(fileURLWithPath: keep).appendingPathComponent("\(name).pdf"))
            }
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: w.json)) as! [String: Any]
            XCTAssertNotNil(json["sourceHealth"], "the JSON carries the card's health")
            return PDFDocument(url: w.pdf!)!.page(at: 0)!.string!
        }
        let healthy = try page(r0, "good")
        XCTAssertFalse(healthy.contains("FAILING CARD") || healthy.contains("WORN CARD"))

        var worn = r0
        worn.sourceHealth.slowReads = 3
        worn.sourceHealth.slowestRead = 31
        XCTAssertTrue(try page(worn, "worn").contains("WORN CARD"))

        var failing = r0
        failing.sourceHealth.filesReadDifferently = ["XDROOT/Clip/A012C001_261201_R3KQ.MXF"]
        failing.sourceHealth.fullyReread = true
        let text = try page(failing, "failing")
        XCTAssertTrue(text.contains("FAILING CARD"))
        XCTAssertTrue(text.contains("Do not format or reuse this card"))
    }

    /// Security review L3: a file name from a card must not become a spreadsheet formula.
    func testCSVNeverStartsACellWithAFormula() throws {
        let card = root.appendingPathComponent("A012_SXS")
        for name in ["=HYPERLINK(\"http-x\",\"open\").mov", "+1+cmd.mov", "-2.mov", "@SUM(A1).mov"] {
            try Data("x".utf8).write(to: card.appendingPathComponent(name))
        }
        let (r, o) = try runJob()
        let cert = Certificate(result: r, options: o, project: ProjectInfo(), card: "A012", info: nil, reportNumber: "0002")
        let lines = cert.csvText().split(separator: "\n").map(String.init)
        for l in lines.dropFirst() {
            XCTAssertFalse(["=", "+", "-", "@"].contains(l.first.map(String.init) ?? ""), l)
            XCTAssertFalse(l.hasPrefix("\"=") || l.hasPrefix("\"+") || l.hasPrefix("\"-") || l.hasPrefix("\"@"), l)
        }
        XCTAssertTrue(lines.contains { $0.hasPrefix("\"'=HYPERLINK(\"\"http-x\"\",\"\"open\"\").mov\",") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("'@SUM(A1).mov,") })
        XCTAssertEqual(TextSafety.csvCell("\tx"), "'\tx")
        XCTAssertEqual(TextSafety.csvCell("A012C001.MXF"), "A012C001.MXF")
    }

    /// Security review L3: names printed by the CLI cannot drive the terminal.
    func testTerminalTextShowsControlCharacters() {
        let s = TextSafety.terminal("clip\u{1B}]0;owned\u{07}\u{1B}[2J\rX\u{202E}vom.exe\u{9B}")
        XCTAssertFalse(s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E || $0.value == 0x9B })
        XCTAssertTrue(s.hasPrefix("clip\\u{1B}]0;owned\\u{7}"))
        XCTAssertEqual(TextSafety.terminal("A012/Café.mov"), "A012/Café.mov")
    }
}

/// The copy of a card's report in a destination's shoot-day folder.
final class ReportCopyTests: XCTestCase {
    var root: URL!
    let fm = FileManager.default
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("replica-reportcopy-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("Reports"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("RAID/PEX/DAY04_261204"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func report(_ text: String) throws -> URL {
        let u = root.appendingPathComponent("Reports/A012_SXS_0007.pdf")
        try Data(text.utf8).write(to: u)
        return u
    }

    func testCopiedThenRecognisedThenNeverReplaced() throws {
        let day = root.appendingPathComponent("RAID/PEX/DAY04_261204")
        let first = try ReportCopy.place(try report("one"), in: day)
        XCTAssertEqual(first, .written(day.appendingPathComponent("A012_SXS_0007.pdf")))
        XCTAssertEqual(try ReportCopy.place(try report("one"), in: day), .alreadyThere(day.appendingPathComponent("A012_SXS_0007.pdf")))
        XCTAssertEqual(try ReportCopy.place(try report("two"), in: day), .written(day.appendingPathComponent("A012_SXS_0007 2.pdf")),
                       "a different report with the same name is put beside it")
        XCTAssertEqual(try String(contentsOf: day.appendingPathComponent("A012_SXS_0007.pdf"), encoding: .utf8), "one")
    }

    func testAMissingDayFolderIsNotCreated() throws {
        let gone = root.appendingPathComponent("OFFLINE/PEX/DAY04_261204")
        XCTAssertThrowsError(try ReportCopy.place(try report("one"), in: gone))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("OFFLINE").path), "an unmounted drive is not re-created")
    }
}
