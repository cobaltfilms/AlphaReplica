import XCTest
@testable import ReplicaTape

final class MacFUSEInstallerTests: XCTestCase {
    var tmp: URL!
    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fuse-\(UUID())")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("release"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// Security review M5 (and its review): a matching checksum is not enough. An unsigned image is
    /// neither kept nor opened, whatever its checksum.
    func testUnsignedImageIsRefusedAndNotKept() async throws {
        let dmg = tmp.appendingPathComponent("release/macfuse-9.9.9.dmg")
        try Data("not really a disk image".utf8).write(to: dmg)
        let sum = try MacFUSEInstaller.sha256(of: dmg)
        try Data("\(sum)  macfuse-9.9.9.dmg\n".utf8).write(to: tmp.appendingPathComponent("release/macfuse-9.9.9.sha256"))
        do {
            let d = try await MacFUSEInstaller.download(dmg: dmg, to: tmp.appendingPathComponent("Downloads"))
            XCTFail("an unsigned image was accepted: \(d.summary)")
        } catch {
            XCTAssertTrue("\(error)".contains("not opened"), "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("Downloads/macfuse-9.9.9.dmg").path))
    }

    /// The kept image is quarantined, so Gatekeeper assesses it when it is opened.
    func testQuarantineIsSet() throws {
        let f = tmp.appendingPathComponent("Downloads/x.dmg")
        try Data("x".utf8).write(to: f)
        try MacFUSEInstaller.quarantine(f, from: URL(string: "https://github.com/macfuse/macfuse/releases/download/x/x.dmg")!)
        let q = try f.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(q?[kLSQuarantineAgentNameKey as String] as? String, "AlphaReplica")
    }

    func testWrongChecksumIsNotKeptAndForeignURLsAreRefused() async throws {
        let dmg = tmp.appendingPathComponent("release/macfuse-9.9.9.dmg")
        try Data("tampered".utf8).write(to: dmg)
        try Data("\(String(repeating: "0", count: 64))  macfuse-9.9.9.dmg\n".utf8).write(to: tmp.appendingPathComponent("release/macfuse-9.9.9.sha256"))
        do { _ = try await MacFUSEInstaller.download(dmg: dmg, to: tmp.appendingPathComponent("Downloads")); XCTFail("kept a bad file") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("Downloads/macfuse-9.9.9.dmg").path))
        do { _ = try await MacFUSEInstaller.download(dmg: URL(string: "https://example.com/macfuse-9.9.9.dmg")!, to: tmp); XCTFail("foreign host") } catch {}
    }

    func testTeamIdentifierParsing() {
        let out = "Identifier=macfuse-5\nAuthority=Developer ID Application: Benjamin Fleischer (3T5GSNBU6W)\nTeamIdentifier=3T5GSNBU6W\n"
        XCTAssertEqual(MacFUSEInstaller.teamID(fromCodesignDisplay: out), "3T5GSNBU6W")
        XCTAssertNil(MacFUSEInstaller.teamID(fromCodesignDisplay: "TeamIdentifier=not set\n"))
        XCTAssertNil(MacFUSEInstaller.teamID(fromCodesignDisplay: "Signature=adhoc\n"))
    }

    /// A real signed image of another developer is refused (any Apple-signed file will do: wrong team).
    func testImageSignedBySomeoneElseIsRefused() throws {
        let other = URL(fileURLWithPath: "/usr/bin/true")
        XCTAssertThrowsError(try MacFUSEInstaller.checkSignature(other))
    }

    /// With a downloaded macFUSE image at hand (ALPHAREPLICA_MACFUSE_DMG=/path/macfuse-x.y.z.dmg): its signature is checked and pinned.
    func testRealImageSignature() throws {
        guard let p = ProcessInfo.processInfo.environment["ALPHAREPLICA_MACFUSE_DMG"] else { throw XCTSkip("set ALPHAREPLICA_MACFUSE_DMG") }
        XCTAssertEqual(try MacFUSEInstaller.checkSignature(URL(fileURLWithPath: p)), .verified(team: MacFUSEInstaller.teamID))
        XCTAssertThrowsError(try MacFUSEInstaller.checkSignature(URL(fileURLWithPath: p), expectedTeam: "ABCDE12345"))
    }
}

/// Network test: downloads the real macFUSE release and checks it against its published SHA-256 and signature.
/// Runs only when ALPHAREPLICA_NETWORK_TESTS is set.
final class MacFUSEDownloadTests: XCTestCase {
    func testVerifiedDownload() async throws {
        guard ProcessInfo.processInfo.environment["ALPHAREPLICA_NETWORK_TESTS"] != nil else { throw XCTSkip("set ALPHAREPLICA_NETWORK_TESTS=1") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fuse-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let latest = await Components.latest()
        let dmg = try XCTUnwrap(latest.macFUSEDownload)
        let d = try await MacFUSEInstaller.download(dmg: dmg, to: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.dmg.path))
        XCTAssertEqual(d.sha256.count, 64)
        XCTAssertEqual(d.signature, .verified(team: MacFUSEInstaller.teamID))
        // A wrong file under the right name is refused.
        let bogus = URL(string: "https://github.com/macfuse/macfuse/releases/download/macfuse-5.5.0/macfuse-5.5.0.sha256")!
        do { _ = try await MacFUSEInstaller.download(dmg: bogus.deletingPathExtension().appendingPathExtension("dmg").deletingLastPathComponent()
                                                         .appendingPathComponent("macfuse-5.5.0-debug.tbz"), to: folder); XCTFail("should refuse") } catch {}
    }
}
