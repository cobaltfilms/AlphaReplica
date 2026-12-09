import XCTest
@testable import ReplicaKit

final class CardDetectorTests: XCTestCase {
    func testSonyVenice() {
        let i = CardDetector.classify(volumeName: "A012_SXS", entries: [
            "XDROOT/", "XDROOT/Clip/", "XDROOT/Clip/A012C001_261201_R3KQ.MXF", "XDROOT/Clip/A012C002_261201_R3KQ.MXF",
            "XDROOT/MEDIAPRO.XML"])
        XCTAssertEqual(i.kind, .sony)
        XCTAssertEqual(i.media, .camera)
        XCTAssertEqual(i.clipCount, 2)
        XCTAssertEqual(i.reelName, "A012_SXS")
    }

    func testArriAlexa35ReelAndCodec() {
        let i = CardDetector.classify(volumeName: "Untitled", entries: [
            "A_0001_12NR/", "A_0001_12NR/A_0001C001_240504_104800_a12NR.mxf", "A_0001_12NR/A_0001C002_240504_105200_a12NR.mxf",
            "A_0001_12NR/A_0001_12NR.ale"])
        XCTAssertEqual(i.kind, .arri)
        XCTAssertEqual(i.formatDescription, "ARRI · MXF ARRIRAW")
        XCTAssertEqual(i.reelName, "A_0001_12NR")
        XCTAssertEqual(i.clipCount, 2)
        let hde = CardDetector.classify(volumeName: "x", entries: ["A_0001C001_240504_104800_h12NR.mxf"])
        XCTAssertEqual(hde.formatDescription, "ARRI · MXF HDE")
    }

    /// ALEXA 35/265 camera index has two characters: "A_" or, set by the camera team, "DW".
    func testArriTwoLetterCameraIndex() {
        let i = CardDetector.classify(volumeName: "Untitled", entries: [
            "DW0001_1I7H/", "DW0001_1I7H/DW0001C001_251020_111956_c1I7H.mxf", "DW0001_1I7H/DW0001C006_251020_113547_c1I7H.mxf",
            "DW0001_1I7H/DW0001_1I7H_AVID.ale"])
        XCTAssertEqual(i.kind, .arri)
        XCTAssertEqual(i.formatDescription, "ARRI · ARRICORE")
        XCTAssertEqual(i.reelName, "DW0001_1I7H")
        XCTAssertEqual(i.clipCount, 2)
        // Old-style names keep one letter and three digits; they are not mistaken for new-style ones.
        let old = CardDetector.classify(volumeName: "x", entries: ["A001C001_160101_R1AB.mxf"])
        XCTAssertEqual(old.formatDescription, "ARRI · MXF")
    }

    func testRedMagazine() {
        let i = CardDetector.classify(volumeName: "RED_MAG", entries: [
            "A001_0512XY.RDM/", "A001_0512XY.RDM/A001_C001_0512AB.RDC/", "A001_0512XY.RDM/A001_C002_0512AB.RDC/"])
        XCTAssertEqual(i.kind, .red)
        XCTAssertEqual(i.clipCount, 2)
        XCTAssertEqual(i.reelName, "RED_MAG")
        let anon = CardDetector.classify(volumeName: "Untitled", entries: ["A001_0512XY.RDM/", "A001_0512XY.RDM/A001_C001_0512AB.RDC/"])
        XCTAssertEqual(anon.reelName, "A001_0512XY")
    }

    func testSoundCardAndBraw() {
        let s = CardDetector.classify(volumeName: "F8N", entries: ["FOLDER01/", "FOLDER01/261201_001.WAV", "FOLDER01/261201_002.WAV"])
        XCTAssertEqual(s.kind, .sound)
        XCTAssertEqual(s.media, .sound)
        let b = CardDetector.classify(volumeName: "NO NAME", entries: ["A001_12011204_C001.braw"])
        XCTAssertEqual(b.kind, .blackmagic)
        XCTAssertNil(b.reelName)
    }

    func testDetectOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("replica-detect-\(UUID())/B007_C003")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("XDROOT/Clip"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("XDROOT/Clip/B007C001_261201_R3KQ.MXF"))
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let i = CardDetector.detect(root: root)
        XCTAssertEqual(i.kind, .sony)
        XCTAssertEqual(i.reelName, "B007_C003")
    }

    func testReelLike() {
        XCTAssertTrue(CardDetector.isReelLike("A012_SXS"))
        XCTAssertTrue(CardDetector.isReelLike("B007"))
        XCTAssertFalse(CardDetector.isReelLike("Untitled"))
        XCTAssertFalse(CardDetector.isReelLike("NO NAME"))
        XCTAssertFalse(CardDetector.isReelLike("EOS_DIGITAL"))
        XCTAssertFalse(CardDetector.isReelLike("Untitled 2"))
    }
}

final class FolderTemplateTests: XCTestCase {
    let date = ISO8601DateFormatter().date(from: "2026-12-01T18:00:00Z")!

    func testResolve() {
        let t = FolderTemplate("{project}/{shootday}_{date:yyMMdd}/{media}/{card}")
        let p = t.resolve(.init(project: "PEX", shootDay: "DAY04", shootDate: date, media: "CAMERA", card: "A012_SXS"))
        XCTAssertEqual(p, "PEX/DAY04_261201/CAMERA/A012_SXS")
        XCTAssertTrue(t.problems().isEmpty)
    }

    func testValuesCannotCreateFoldersOrEscape() {
        let t = FolderTemplate("{project}/{card}")
        XCTAssertEqual(t.resolve(.init(project: "Le/Film: 2", card: "A*1")), "Le-Film- 2/A-1")
        XCTAssertEqual(t.resolve(.init(project: "..", card: "A001")), "A001")
        XCTAssertEqual(FolderTemplate("../{card}").problems(), [.escapesDestination])
        XCTAssertEqual(FolderTemplate("{project}//{card}").resolve(.init(project: "", card: "A1")), "A1")
    }

    func testOtherTokensAndProblems() {
        let t = FolderTemplate("{camera}-CAM/{counter}_{source}_{dit}")
        XCTAssertEqual(t.resolve(.init(card: "b007", source: "SxS 1", dit: "JP", counter: 7)), "B-CAM/007_SxS 1_JP")
        XCTAssertEqual(FolderTemplate("{proj}/{card").problems(), [.unknownToken("{proj}"), .unclosedBrace])
        XCTAssertEqual(FolderTemplate(" ").problems(), [.empty])
    }

    func testShootDateRollover() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Brussels")!
        let lateNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 3, minute: 30))!
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 5))!
        XCTAssertEqual(cal.component(.day, from: ShootDate.date(for: lateNight, rolloverHour: 4, calendar: cal)), 1)
        XCTAssertEqual(cal.component(.day, from: ShootDate.date(for: morning, rolloverHour: 4, calendar: cal)), 2)
    }

    func testAutoLabel() {
        let anon = CardInfo(kind: .sony, media: .camera, formatDescription: "", clipCount: 3, reelName: nil)
        XCTAssertEqual(AutoLabel.label(for: anon, volumeName: "Untitled", cameraLetter: "b", nextCounter: 13), "B013")
        XCTAssertEqual(AutoLabel.label(for: anon, volumeName: "A012_SXS", cameraLetter: "B", nextCounter: 13), "A012_SXS")
        let snd = CardInfo(kind: .sound, media: .sound, formatDescription: "", clipCount: 3, reelName: nil)
        XCTAssertEqual(AutoLabel.label(for: snd, volumeName: "NO NAME", cameraLetter: "A", nextCounter: 4), "SND004")
    }

    func testPresetRoundTrip() throws {
        let p = Preset(name: "Long métrage", algorithms: [.xxh128, .md5], ejectWhenSealed: true)
        XCTAssertEqual(try Preset.decode(p.encoded()), p)
        XCTAssertEqual(p.copyOptions(authors: ["JP"]).algorithms, [.xxh128, .md5])
    }
}

final class DestinationGuessTests: XCTestCase {
    func testKinds() {
        // NAVETTE_01: APFS 4 TB external SSD that macOS reports as not ejectable.
        XCTAssertEqual(DestinationGuess.kind(name: "NAVETTE_01", isNetwork: false, isInternal: false, totalBytes: 4_000_577_273_856), .shuttle)
        XCTAssertEqual(DestinationGuess.kind(name: "T9", isNetwork: false, isInternal: false, totalBytes: 2_000_000_000_000), .shuttle)
        XCTAssertEqual(DestinationGuess.kind(name: "PROJECTS", isNetwork: true, isInternal: false, totalBytes: 292_889_590_497_280), .nas)
        XCTAssertEqual(DestinationGuess.kind(name: "RAID_A", isNetwork: false, isInternal: false, totalBytes: 48_000_000_000_000), .raid)
        XCTAssertEqual(DestinationGuess.kind(name: "Navette 3", isNetwork: false, isInternal: false, totalBytes: 20_000_000_000_000), .shuttle)
        XCTAssertEqual(DestinationGuess.kind(name: "Macintosh HD", isNetwork: false, isInternal: true, totalBytes: 1_000_000_000_000), .raid)
    }
}

final class WatchRuleTests: XCTestCase {
    let sony = CardInfo(kind: .sony, media: .camera, formatDescription: "", clipCount: 1, reelName: nil)
    let data = CardInfo(kind: .generic, media: .data, formatDescription: "", clipCount: 0, reelName: nil)

    func testVolumeNameGlob() {
        let r = WatchRule(name: "Navettes", trigger: .volumeName("NAVETTE*"), destinationIDs: [UUID()])
        XCTAssertTrue(r.matches(volumeName: "NAVETTE_01", info: data))
        XCTAssertTrue(r.matches(volumeName: "navette_03", info: data))
        XCTAssertFalse(r.matches(volumeName: "SHOOT_DRIVE", info: data))
        XCTAssertTrue(r.incremental, "shuttles are incremental by default")
        var off = r; off.enabled = false
        XCTAssertFalse(off.matches(volumeName: "NAVETTE_01", info: data))
    }

    func testAnyCard() {
        let r = WatchRule(name: "Cards", trigger: .anyCard, destinationIDs: [])
        XCTAssertTrue(r.matches(volumeName: "Untitled", info: sony))
        XCTAssertFalse(r.matches(volumeName: "Backup", info: data))
        XCTAssertFalse(r.incremental, "camera cards are copied in full")
    }

    func testCodableRoundTrip() throws {
        let r = WatchRule(name: "Exports", trigger: .folder(path: "/Volumes/RAID/EXPORTS", settleSeconds: 30), destinationIDs: [UUID()], ejectWhenSealed: false)
        let back = try JSONDecoder().decode(WatchRule.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
        XCTAssertEqual(back.folderPath, "/Volumes/RAID/EXPORTS")
    }

    func testSettleTracker() {
        var t = SettleTracker(settle: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(t.observe(["a.mov": 100], at: t0))
        XCTAssertFalse(t.observe(["a.mov": 200], at: t0.addingTimeInterval(5)), "still growing")
        XCTAssertFalse(t.observe(["a.mov": 200], at: t0.addingTimeInterval(12)))
        XCTAssertTrue(t.observe(["a.mov": 200], at: t0.addingTimeInterval(16)))
        XCTAssertFalse(t.observe(["a.mov": 200, "b.mov": 1], at: t0.addingTimeInterval(17)), "a new file restarts the wait")
        var empty = SettleTracker(settle: 1)
        XCTAssertFalse(empty.observe([:], at: t0)); XCTAssertFalse(empty.observe([:], at: t0.addingTimeInterval(5)))
    }
}

final class DriveVersusCardTests: XCTestCase {
    /// SHOOT_DRIVE: a working drive (script, rushes with video and many WAVs) is a drive, not a sound card.
    func testWorkingDriveWithManyWavsIsData() {
        var entries = ["SCENARIO/", "SCENARIO/PROJET_v12.pdf", "PROJET/", "PROJET/00_RUSHES/", "PROJET/00_RUSHES/PRJ_SON/"]
        entries += (1...40).map { "PROJET/00_RUSHES/PRJ_SON/DAY 5/MIX+ISO/T\($0).WAV" }
        entries += (1...6).map { "PROJET/00_RUSHES/PRJ_IMAGE/A00\($0)C001.MOV" }
        let i = CardDetector.classify(volumeName: "SHOOT_DRIVE", entries: entries)
        XCTAssertEqual(i.media, .data)
        XCTAssertEqual(i.formatDescription, "Drive · 6 clips, 40 WAV")
    }

    func testRecorderCardWithItsSidecarsIsStillSound() {
        let i = CardDetector.classify(volumeName: "SD_F8N", entries: ["FOLDER01/", "FOLDER01/a.WAV", "FOLDER01/b.WAV", "FOLDER01/c.WAV",
                                                                      "FOLDER01/d.WAV", "FOLDER01/.take_folder", "ZOOM.SYS"])
        XCTAssertEqual(i.media, .sound)
    }

    func testOldPresetJSONStillDecodes() throws {
        let old = #"{"algorithms":["xxh128","md5"],"dayRolloverHour":4,"ejectWhenSealed":false,"folderTemplate":{"pattern":"{project}/{card}"},"name":"Mine","rereadSource":false,"verification":"readback","writeCertificate":true}"#
        let p = try Preset.decode(Data(old.utf8))
        XCTAssertEqual(p.folderTemplate.pattern, "{project}/{card}")
        XCTAssertEqual(p.algorithms, [.xxh128, .md5])
        XCTAssertEqual(p.dataTemplate.pattern, "{card}")
    }
}

/// Security review H2/L5: server addresses are https, except this Mac itself.
final class SecureURLTests: XCTestCase {
    func testPolicy() throws {
        XCTAssertNil(try SecureURL.parse("  "))
        XCTAssertEqual(try SecureURL.parse("https://cockpit.example.org")?.host, "cockpit.example.org")
        XCTAssertEqual(try SecureURL.parse("ntfy.sh", defaultScheme: "https")?.absoluteString, "https://ntfy.sh")
        for local in ["http://localhost:3000", "http://127.0.0.1:8080/api", "http://[::1]:8080"] {
            XCTAssertNotNil(try SecureURL.parse(local), local)
        }
        for refused in ["http://cockpit.local", "http://192.0.2.10:3000", "http://127.0.0.1.example.com", "ftp://x.org", "file:///etc/passwd", "https://", "not a url"] {
            XCTAssertThrowsError(try SecureURL.parse(refused), refused)
            XCTAssertNil(SecureURL.acceptable(refused), refused)
            XCTAssertNotNil(SecureURL.problem(refused), refused)
        }
        XCTAssertNil(SecureURL.problem(""))
    }
}

/// Security review L4: the label fallback used when a template resolves to nothing.
final class SafeComponentTests: XCTestCase {
    func testLabelNeverClimbsOut() {
        XCTAssertEqual(FolderTemplate.safeComponent(".."), "Untitled")
        XCTAssertEqual(FolderTemplate.safeComponent(" . "), "Untitled")
        XCTAssertEqual(FolderTemplate.safeComponent(""), "Untitled")
        XCTAssertEqual(FolderTemplate.safeComponent("../../Library"), "..-..-Library")
        XCTAssertEqual(FolderTemplate.safeComponent("A012"), "A012")
        // The template itself drops "..": the fallback is what used to bring it back.
        XCTAssertEqual(FolderTemplate("{card}").resolve(.init(card: "..")), "")
    }
}

/// Security review L5: no password kept in an smb:// address.
final class SMBAddressTests: XCTestCase {
    func testSplitAndRedact() {
        let a = SMBAddress.split("smb://dit:s3cr%40t@192.0.2.10/SHOOT_DRIVE")
        XCTAssertEqual(a.url, "smb://192.0.2.10/SHOOT_DRIVE")
        XCTAssertEqual(a.user, "dit")
        XCTAssertEqual(a.password, "s3cr@t")
        XCTAssertEqual(SMBAddress.split("smb://192.0.2.10/SHOOT_DRIVE").url, "smb://192.0.2.10/SHOOT_DRIVE")
        XCTAssertNil(SMBAddress.split("smb://192.0.2.10/SHOOT_DRIVE").password)
        XCTAssertEqual(SMBAddress.split("smb://dit@192.0.2.10/S").user, "dit")
        XCTAssertEqual(SMBAddress.redacted("smb://dit:s3cret@192.0.2.10/S"), "smb://dit@192.0.2.10/S")
        XCTAssertFalse(SMBAddress.redacted("smb://dit:s3cret@192.0.2.10/S").contains("s3cret"))
    }
}

/// The DAY chip in OFFLOAD's top bar: click for the next day, Shift-click for the previous one.
final class ShootDayTests: XCTestCase {
    func day(_ s: String, _ d: Int) -> String { ProjectInfo.shootDay(s, adding: d) }

    func testNextAndPrevious() {
        XCTAssertEqual(day("DAY01", 1), "DAY02")
        XCTAssertEqual(day("DAY09", 1), "DAY10")
        XCTAssertEqual(day("DAY99", 1), "DAY100")
        XCTAssertEqual(day("DAY10", -1), "DAY09")
        XCTAssertEqual(day("DAY01", -1), "DAY00")
        XCTAssertEqual(day("DAY00", -1), "DAY00", "never below 0")
        XCTAssertEqual(day("J3", 1), "J4")
        XCTAssertEqual(day("Day 7", 1), "Day 8")
        XCTAssertEqual(day("DAY3B", 1), "DAY4B", "the last number moves, the text after it stays")
        XCTAssertEqual(day("2027_DAY05", 1), "2027_DAY06")
        XCTAssertEqual(day(" DAY05 ", 1), "DAY06")
    }

    func testDaysWithoutANumber() {
        XCTAssertEqual(day("", 1), "DAY01")
        XCTAssertEqual(day("", -1), "")
        XCTAssertEqual(day("PREP", 1), "PREP02")
        XCTAssertEqual(day("PREP", -1), "PREP")
        XCTAssertEqual(day("DAY99999999999999999999", 1), "DAY99999999999999999999", "too long to count: left alone")
    }
}

/// Where the copy of each card's report goes on the destinations.
final class DayFolderTests: XCTestCase {
    let ctx = FolderTemplate.Context(project: "PEX", shootDay: "DAY04", shootDate: Date(timeIntervalSince1970: 1_796_342_400),   // 2026-12-04
                                     media: "CAMERA", card: "A012_SXS")

    func testDefaultTemplate() {
        let t = FolderTemplate("{project}/{shootday}_{date:yyMMdd}/{media}/{card}")
        XCTAssertEqual(t.dayFolder(ctx), "PEX/DAY04_" + FolderTemplate.format(ctx.shootDate, "yyMMdd"))
        XCTAssertTrue(t.resolve(ctx).hasPrefix(t.dayFolder(ctx)! + "/"))
    }

    func testOtherTemplates() {
        XCTAssertEqual(FolderTemplate("{shootday}/{card}").dayFolder(ctx), "DAY04")
        XCTAssertEqual(FolderTemplate("{project}/{date:yyyy-MM-dd}/{card}").dayFolder(ctx), "PEX/" + FolderTemplate.format(ctx.shootDate, "yyyy-MM-dd"),
                       "without {shootday}, the date level")
        XCTAssertEqual(FolderTemplate("{project}/{date:yy/MM}/{shootday}/{card}").dayFolder(ctx), "PEX/" + FolderTemplate.format(ctx.shootDate, "yy-MM") + "/DAY04",
                       "a slash inside a token is not a level")
        XCTAssertEqual(FolderTemplate("RUSHES/{shootday}/{media}/{card}").dayFolder(ctx), "RUSHES/DAY04")
    }

    func testNoDayFolder() {
        XCTAssertNil(FolderTemplate("{project}/{card}").dayFolder(ctx), "no day level")
        XCTAssertNil(FolderTemplate("{project}/{shootday}_{card}").dayFolder(ctx), "the day level is the card's own folder")
        var noDay = ctx; noDay.shootDay = ""
        XCTAssertNil(FolderTemplate("{shootday}/{card}").dayFolder(noDay), "an empty day resolves to nothing")
    }
}

/// Failing cards are remembered, so one put back in service by mistake is recognised.
final class FailingCardsTests: XCTestCase {
    let card = CardIdentity.SD(manufacturer: 0x6F, oem: 0x0303, product: "SDABC", serial: 0xAB12CD34, made: "2010-02")

    func testTheSlotReportsTheSerialSignExtended() {
        let c: [String: Any] = ["Manufacturer ID": NSNumber(value: 111), "Application ID": NSNumber(value: 771), "Product Name": "SDABC",
                                "Serial Number": NSNumber(value: UInt64(18446744072284720436)), "Manufacturing Date": "2010-02"]
        XCTAssertEqual(CardIdentity.sd(from: c), card)
        XCTAssertEqual(CardIdentity(sd: card).description, "SD card SDABC, serial AB12CD34 (maker 0x6F, 2010-02)")
    }

    func testMatching() {
        let slot = CardIdentity(sd: card, volumeUUID: "AAAA", capacity: 31_268_536_320)
        XCTAssertTrue(slot.sameCard(as: CardIdentity(sd: card, volumeUUID: "BBBB")), "formatted again: the CID still matches")
        var other = card; other.serial = 1
        XCTAssertFalse(slot.sameCard(as: CardIdentity(sd: other, volumeUUID: "AAAA")), "the CID decides when both have one")
        XCTAssertTrue(CardIdentity(volumeUUID: "AAAA", capacity: 5).sameCard(as: CardIdentity(sd: card, volumeUUID: "AAAA", capacity: 5)),
                      "a USB reader gives only the volume")
        XCTAssertFalse(CardIdentity(volumeUUID: "AAAA", capacity: 5).sameCard(as: CardIdentity(volumeUUID: "AAAA", capacity: 6)))
        XCTAssertFalse(CardIdentity().sameCard(as: CardIdentity()))
    }

    func testRecordKeepsTheWorstVerdictAndSaves() throws {
        var list = FailingCards()
        list.record(.init(label: "664 SD", identity: CardIdentity(sd: card), verdict: .unreliable, findings: ["different data"]))
        list.record(.init(label: "664 SD", identity: CardIdentity(sd: card, volumeUUID: "NEW"), verdict: .suspect, findings: ["slow"]))
        list.record(.init(label: "nothing", identity: CardIdentity(), verdict: .unreliable, findings: []))
        XCTAssertEqual(list.entries.count, 1, "the same card, and a card with no identity is not recorded")
        XCTAssertEqual(list.entries[0].verdict, .unreliable)
        XCTAssertEqual(list.entries[0].findings, ["different data", "slow"])
        XCTAssertNotNil(list.match(CardIdentity(sd: card)))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("failing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        list.save(to: folder)
        XCTAssertEqual(FailingCards.load(from: folder), list)
        try Data("not json".utf8).write(to: folder.appendingPathComponent(FailingCards.fileName))
        XCTAssertEqual(FailingCards.load(from: folder), FailingCards())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("failing-cards.unreadable-") },
                      "an unreadable file is set aside, not overwritten")
    }

    /// With a card in the Mac's SD slot: ALPHAREPLICA_SD_DISK=disk11.
    func testRealCardInTheSlot() throws {
        guard let disk = ProcessInfo.processInfo.environment["ALPHAREPLICA_SD_DISK"] else { throw XCTSkip("set ALPHAREPLICA_SD_DISK to the slot's disk") }
        let sd = try XCTUnwrap(CardIdentity.sdCard(bsdName: disk))
        print("card in the slot:", CardIdentity(sd: sd))
        XCTAssertNil(CardIdentity.sdCard(bsdName: "disk0"), "the internal SSD is not an SD card")
    }
}
