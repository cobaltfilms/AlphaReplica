import XCTest
@testable import ReplicaCloud

/// Account management against a throwaway encrypted rclone config (no network: the backends used
/// here are only written to the config, never contacted).
final class CloudAccountsTests: XCTestCase {
    var root: URL!
    var exe: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        guard let e = CloudCopierTests.rcloneURL else { throw XCTSkip("rclone not found: run scripts/fetch-rclone.sh") }
        exe = e
        root = fm.temporaryDirectory.appendingPathComponent("replica-accounts-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    func accounts(password: String? = "correct horse battery staple") throws -> CloudAccounts {
        let r = Rclone(executable: exe, config: RcloneConfig(url: root.appendingPathComponent("rclone.conf"), password: password))
        try CloudAccounts.prepare(r)
        return CloudAccounts(rclone: r)
    }

    func testANewConfigIsEncryptedAndPrivate() throws {
        let a = try accounts()
        let url = root.appendingPathComponent("rclone.conf")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("# Encrypted rclone configuration"))
        XCTAssertEqual((try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try a.remotes(), [])
    }

    func testCreateListAndDeleteAccounts() throws {
        let a = try accounts()
        let nc = CloudService.named("nextcloud")!
        let values = ["url": "https://cloud.example.com/remote.php/dav/files/paul/", "user": "paul", "pass": "app-password-123"]
        XCTAssertEqual(nc.missing(values), [])
        XCTAssertNil(try a.create(name: "nextcloud-cobalt", type: nc.type, parameters: nc.parameters(values)))
        XCTAssertNil(try a.create(name: "archive.sftp", type: "sftp", parameters: ["host": "server.example.com", "user": "dit"]))
        XCTAssertEqual(try a.remotes().map(\.name), ["archive.sftp", "nextcloud-cobalt"])
        XCTAssertEqual(try a.remotes().first { $0.name == "nextcloud-cobalt" }?.type, "webdav")
        // The secret is in the config only encrypted.
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("rclone.conf"), encoding: .utf8).contains("app-password-123"))

        XCTAssertThrowsError(try a.create(name: "archive.sftp", type: "sftp", parameters: ["host": "x"]), "a name already used")
        XCTAssertThrowsError(try a.create(name: ":sftp,host=evil", type: "sftp", parameters: [:]))
        try a.delete("archive.sftp")
        XCTAssertEqual(try a.remotes().map(\.name), ["nextcloud-cobalt"])
    }

    func testBrowserSignInIsAQuestion() throws {
        let a = try accounts()
        let q = try XCTUnwrap(try a.create(name: "onedrive-cobalt", type: "onedrive", parameters: [:]))
        XCTAssertTrue(q.isBrowserSignIn)
        XCTAssertEqual(q.option.examples.map(\.value), ["true", "false"])
        // Abandoned half-way: rclone already wrote the remote; deleting it leaves nothing behind.
        try a.delete("onedrive-cobalt")
        XCTAssertEqual(try a.remotes(), [])
    }

    func testAConfigThatDoesNotOpenIsLeftAlone() throws {
        _ = try accounts()
        let url = root.appendingPathComponent("rclone.conf")
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try accounts(password: "wrong")) { e in
            XCTAssertTrue("\(e)".contains("keychain"), "\(e)")
        }
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testBackendsListOffersTheUsualServices() throws {
        let names = Set(try accounts(password: nil).backends().map(\.name))
        for n in ["s3", "drive", "onedrive", "dropbox", "webdav", "sftp", "ftp", "iclouddrive", "b2", "box"] {
            XCTAssertTrue(names.contains(n), n)
        }
        XCTAssertFalse(names.contains("crypt"), "wrappers are not destinations of their own")
        for s in CloudService.all { XCTAssertTrue(names.contains(s.type), "\(s.id): \(s.type)") }
    }

    func testCheckReachesAFolder() throws {
        let a = try accounts(password: nil)
        let folder = root.appendingPathComponent("bucket/PEX")
        XCTAssertEqual(try a.check(CloudTarget(remote: "", path: folder.path)), 0, "not created yet")
        try fm.createDirectory(at: folder.appendingPathComponent("DAY01"), withIntermediateDirectories: true)
        XCTAssertEqual(try a.check(CloudTarget(remote: "", path: folder.path)), 1)
        XCTAssertThrowsError(try a.check(CloudTarget(remote: "nope", path: "x")), "an account that does not exist")
    }

    func testFoldersForTheBrowser() throws {
        let a = try accounts(password: nil)
        let top = root.appendingPathComponent("drive")
        for d in ["Rushes/PEX/DAY01", "Rushes/Short film", "Admin"] {
            try fm.createDirectory(at: top.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: top.appendingPathComponent("Rushes/notes.txt"))
        XCTAssertEqual(try a.folders(in: CloudTarget(remote: "", path: top.path)), ["Admin", "Rushes"])
        XCTAssertEqual(try a.folders(in: CloudTarget(remote: "", path: top.appendingPathComponent("Rushes").path)), ["PEX", "Short film"],
                       "folders only, not files")
        XCTAssertEqual(try a.folders(in: CloudTarget(remote: "", path: top.appendingPathComponent("not yet").path)), [], "not created yet")
        XCTAssertThrowsError(try a.folders(in: CloudTarget(remote: "nope", path: "")), "an account that does not exist")
        XCTAssertThrowsError(try a.folders(in: CloudTarget(remote: "s3", path: "bucket/../other")))
    }

    func testS3OptionsFilterByProvider() throws {
        let s3 = try XCTUnwrap(try accounts(password: nil).backends().first { $0.name == "s3" })
        let region = s3.options.filter { $0.name == "region" }
        XCTAssertTrue(region.contains { $0.applies(toProvider: "AWS") })
    }
}
