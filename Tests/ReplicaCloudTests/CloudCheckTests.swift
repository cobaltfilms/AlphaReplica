import XCTest
import Darwin
@testable import ReplicaCloud

/// The services' settings against rclone itself, and the account check's verdicts against rclone's
/// local backend and `rclone serve webdav|sftp|s3|ftp` instances this test starts on 127.0.0.1 with
/// throwaway credentials (nothing else is ever contacted). Everything is written to a temporary folder.
final class CloudCheckTests: XCTestCase {
    var root: URL!
    var exe: URL!
    let fm = FileManager.default
    /// Only the servers this test started are stopped.
    var servers: [Process] = []
    var sockets: [Int32] = []

    override func setUpWithError() throws {
        guard let e = CloudCopierTests.rcloneURL else { throw XCTSkip("rclone not found: run scripts/fetch-rclone.sh") }
        exe = e
        root = fm.temporaryDirectory.appendingPathComponent("replica-check-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("served/rushes/PEX"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for p in servers where p.isRunning { p.terminate(); p.waitUntilExit() }
        for s in sockets { close(s) }
        if let root { try? fm.removeItem(at: root) }
    }

    func accounts() throws -> CloudAccounts {
        let r = Rclone(executable: exe, config: RcloneConfig(url: root.appendingPathComponent("rclone.conf"), password: "test config password"))
        try CloudAccounts.prepare(r)
        return CloudAccounts(rclone: r)
    }

    // MARK: Every key exists in rclone

    func testEverySettingIsOneRcloneKnows() throws {
        let out = try Rclone(executable: exe, config: RcloneConfig(url: root.appendingPathComponent("none.conf"), password: nil))
            .run(["config", "providers"], json: false, timeout: 60)
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: out.stdout) as? [[String: Any]])
        var options: [String: [RcloneOption]] = [:]
        for b in list { options[b["Name"] as? String ?? ""] = (b["Options"] as? [[String: Any]] ?? []).map(RcloneOption.init(json:)) }

        for s in CloudService.all {
            let opts = try XCTUnwrap(options[s.type], "\(s.id): backend \(s.type)")
            let provider = s.fixed["provider"] ?? ""
            var keys = Set(s.fixed.keys)
            for f in s.fields {
                if !f.local { keys.insert(f.key) }
                for c in f.choices { keys.formUnion(c.sets.keys) }
            }
            if s.type == "drive" { keys.formUnion(["root_folder_id", "team_drive"]) }          // what the folder field becomes
            if s.id == "r2" { keys.insert("endpoint") }                                         // built from the Account ID
            for k in keys {
                let known = opts.filter { $0.name == k }
                XCTAssertFalse(known.isEmpty, "\(s.id): rclone's \(s.type) has no setting “\(k)”")
                // R2's acl=private: not in rclone's Cloudflare option table, but in rclone's own R2 example config (docs s3.md).
                if !provider.isEmpty && !(s.id == "r2" && k == "acl") {
                    XCTAssertTrue(known.contains { $0.applies(toProvider: provider) }, "\(s.id): “\(k)” is not for provider \(provider)")
                }
            }
            if !provider.isEmpty {
                let providers = opts.first { $0.name == "provider" }?.examples.map(\.value) ?? []
                XCTAssertTrue(providers.contains(provider), "\(s.id): provider \(provider)")
            }
            // A choice handed over as it is (WebDAV's server type) must be one rclone offers.
            for f in s.fields where !f.local && !f.choices.isEmpty {
                let offered = Set(opts.filter { $0.name == f.key }.flatMap { $0.examples.map(\.value) })
                for c in f.choices { XCTAssertTrue(offered.contains(c.value), "\(s.id): \(f.key)=\(c.value)") }
            }
        }

        // The region pickers' pairs are rclone's own (Wasabi: plus two regions from Wasabi's docs).
        let s3 = try XCTUnwrap(options["s3"])
        func examples(_ name: String, _ provider: String) -> Set<String> {
            Set(s3.filter { $0.name == name && $0.applies(toProvider: provider) }.flatMap { $0.examples.map(\.value) })
        }
        for (region, endpoint, _) in CloudService.scalewayRegions {
            XCTAssertTrue(examples("region", "Scaleway").contains(region), region)
            XCTAssertTrue(examples("endpoint", "Scaleway").contains(endpoint), endpoint)
        }
        for (region, endpoint, _) in CloudService.ovhRegions {
            XCTAssertTrue(examples("region", "OVHcloud").contains(region), region)
            XCTAssertTrue(examples("endpoint", "OVHcloud").contains(endpoint), endpoint)
        }
        let fromWasabiDocs: Set = ["s3.us-west-2.wasabisys.com", "s3.eu-west-3.wasabisys.com"]
        for (host, _) in CloudService.wasabiEndpoints where !fromWasabiDocs.contains(host) {
            XCTAssertTrue(examples("endpoint", "Wasabi").contains(host), host)
        }
        XCTAssertTrue(examples("region", "Cloudflare").contains("auto"))
    }

    // MARK: Verdicts

    func testTheTopOfAnAccountIsNeverEmptyWhenMissing() throws {
        let a = try accounts()
        let served = root.appendingPathComponent("served")
        XCTAssertNil(try a.create(name: "here", type: "alias", parameters: ["remote": served.path]))
        XCTAssertNil(try a.create(name: "gone", type: "alias", parameters: ["remote": root.appendingPathComponent("nothing").path]))

        let ok = try a.checkAccount("here", type: "alias")
        XCTAssertEqual(ok.verdict, .works, ok.message)
        XCTAssertEqual(ok.message, "Works: 1 item at the top.")

        let bad = try a.checkAccount("gone", type: "alias")
        XCTAssertEqual(bad.verdict, .fails)
        XCTAssertEqual(bad.message, RcloneErrorText.badAddress)
        XCTAssertEqual(bad.detail, "directory not found")

        // The destination's Check and the browser: the account's top missing is an error, a folder is
        // simply not created yet.
        XCTAssertThrowsError(try a.check(CloudTarget(remote: "gone", path: ""))) { e in XCTAssertEqual("\(e)", RcloneErrorText.badAddress) }
        XCTAssertThrowsError(try a.folders(in: CloudTarget(remote: "gone", path: "")))
        XCTAssertEqual(try a.check(CloudTarget(remote: "here", path: "rushes/not yet")), 0)
        XCTAssertEqual(try a.folders(in: CloudTarget(remote: "here", path: "rushes/not yet")), [])
        XCTAssertEqual(try a.folders(in: CloudTarget(remote: "here", path: "rushes")), ["PEX"])
    }

    func testWebDAVVerdictsAndAWriteTest() throws {
        let port = try serve("webdav", ["--user", "tester", "--pass", "test-pass-1"])
        let a = try accounts()
        let dav = CloudService.named("webdav")!
        func add(_ name: String, url: String, pass: String) throws {
            XCTAssertNil(try a.create(name: name, type: "webdav", parameters: dav.parameters(["url": url, "user": "tester", "pass": pass])))
        }
        try add("good", url: "http://127.0.0.1:\(port)/", pass: "test-pass-1")
        try add("wrongpass", url: "http://127.0.0.1:\(port)/", pass: "not-it")
        try add("wrongpath", url: "http://127.0.0.1:\(port)/nothing-here/", pass: "test-pass-1")
        try add("tlsonplain", url: "https://127.0.0.1:\(port)/", pass: "test-pass-1")

        let good = try a.checkAccount("good", type: "webdav")
        XCTAssertEqual(good.verdict, .works, good.message)
        let wrong = try a.checkAccount("wrongpass", type: "webdav")
        XCTAssertEqual(wrong.verdict, .fails)
        XCTAssertTrue(wrong.message.hasPrefix("Wrong user name or password"), wrong.message)
        XCTAssertTrue(wrong.detail.contains("401"), wrong.detail)
        let path = try a.checkAccount("wrongpath", type: "webdav")
        XCTAssertEqual(path.message, RcloneErrorText.badAddress, "exit 3 at the top: a wrong address, not an empty account")
        let tls = try a.checkAccount("tlsonplain", type: "webdav")
        XCTAssertTrue(tls.message.contains("does not use encryption"), tls.message)

        XCTAssertThrowsError(try a.check(CloudTarget(remote: "wrongpass", path: "rushes"))) { e in
            XCTAssertTrue("\(e)".hasPrefix("Wrong user name or password"), "\(e)")
        }
        XCTAssertThrowsError(try a.folders(in: CloudTarget(remote: "wrongpath", path: ""))) { e in XCTAssertEqual("\(e)", RcloneErrorText.badAddress) }

        let write = try a.testWrite("good", type: "webdav", folder: "")
        XCTAssertEqual(write.verdict, .works, write.message)
        XCTAssertEqual(write.message, "Writing and reading back work.")
        let left = try fm.contentsOfDirectory(atPath: root.appendingPathComponent("served").path).filter { $0.hasPrefix("alphareplica-test-") }
        XCTAssertEqual(left, [], "the test file is removed")
        let refused = try a.testWrite("wrongpass", type: "webdav", folder: "")
        XCTAssertEqual(refused.verdict, .fails)
        XCTAssertTrue(refused.message.hasPrefix("AlphaReplica could not write a file there."), refused.message)
    }

    func testAClosedPortFailsFast() throws {
        let port = try freePort()
        let a = try accounts()
        XCTAssertNil(try a.create(name: "closed", type: "webdav", parameters: ["url": "http://127.0.0.1:\(port)/", "vendor": "other"]))
        let start = Date()
        let c = try a.checkAccount("closed", type: "webdav")
        XCTAssertLessThan(Date().timeIntervalSince(start), 15, "no retries for minutes")
        XCTAssertEqual(c.verdict, .fails)
        XCTAssertTrue(c.message.contains("not answering on this port"), c.message)
    }

    func testATimeOutSaysSo() throws {
        let port = try silentListener()
        let a = try accounts()
        XCTAssertNil(try a.create(name: "silent", type: "webdav", parameters: ["url": "http://127.0.0.1:\(port)/", "vendor": "other"]))
        let start = Date()
        let c = try a.checkAccount("silent", type: "webdav", timeout: 3)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        XCTAssertEqual(c.verdict, .fails)
        XCTAssertTrue(c.message.hasPrefix("No answer within 3 s"), c.message)
    }

    func testSFTPPinsTheServerKeyOnTheFirstConnection() throws {
        let port = try serve("sftp", ["--user", "tester", "--pass", "test-pass-1"])
        let a = try accounts()
        let sftp = CloudService.named("sftp")!
        func add(_ name: String, pass: String) throws {
            let v = ["host": "127.0.0.1", "port": "\(port)", "user": "tester", "pass": pass]
            XCTAssertNil(sftp.problem(v, flags: [:]))
            XCTAssertNil(try a.create(name: name, type: "sftp", parameters: sftp.parameters(v)))
        }
        try add("server", pass: "test-pass-1")
        try add("refused", pass: "not-it")

        let first = try a.checkAccount("server", type: "sftp", pinHostKey: true)
        XCTAssertEqual(first.verdict, .works, first.message)
        let key = try XCTUnwrap(first.hostKey, "the fingerprint is shown to the operator")
        XCTAssertTrue(key.contains(" SHA256:"), key)
        let conf = try String(contentsOf: root.appendingPathComponent("rclone.conf"), encoding: .utf8)
        XCTAssertTrue(conf.hasPrefix("# Encrypted rclone configuration"), "the pinned key is written into the encrypted config")
        let shown = try a.rclone.run(["config", "show", "server"], json: false, timeout: 30)
        let text = String(decoding: shown.stdout, as: UTF8.self)
        XCTAssertTrue(text.contains("host_keys = "), text)
        XCTAssertFalse(text.contains("pin_host_key"), "the one-time flag is not kept")

        let again = try a.checkAccount("server", type: "sftp")
        XCTAssertEqual(again.verdict, .works, "the pinned key matches")
        XCTAssertNil(again.hostKey)

        let refused = try a.checkAccount("refused", type: "sftp", pinHostKey: true)
        XCTAssertEqual(refused.verdict, .fails)
        XCTAssertTrue(refused.message.contains("refused this user name, password or key"), refused.message)
        XCTAssertNil(refused.hostKey, "nothing pinned for a refused login")
    }

    func testS3BucketsAreTestedAndNeverCreated() throws {
        let port = try serve("s3", ["--auth-key", "TESTKEYID,TESTSECRET"])
        let a = try accounts()
        let s3 = CloudService.named("s3other")!
        func add(_ name: String, id: String = "TESTKEYID", secret: String = "TESTSECRET") throws {
            let v = ["access_key_id": id, "secret_access_key": secret, "endpoint": "http://127.0.0.1:\(port)"]
            XCTAssertNil(s3.problem(v, flags: [:]))
            XCTAssertNil(try a.create(name: name, type: "s3", parameters: s3.parameters(v)))
        }
        try add("store")
        try add("wrongid", id: "NOTAKEY")
        try add("wrongsecret", secret: "not-it")

        let all = try a.checkAccount("store", type: "s3")
        XCTAssertEqual(all.message, "Works: 1 bucket found.")
        let one = try a.checkAccount("store", type: "s3", bucket: "rushes")
        XCTAssertEqual(one.message, "Works: bucket “rushes” found.")
        let none = try a.checkAccount("store", type: "s3", bucket: "nope")
        XCTAssertEqual(none.verdict, .fails)
        XCTAssertTrue(none.message.hasPrefix("No bucket “nope”"), none.message)
        XCTAssertTrue(try a.checkAccount("wrongid", type: "s3").message.contains("access key ID is not known"))
        XCTAssertTrue(try a.checkAccount("wrongsecret", type: "s3").message.contains("secret access key is wrong"))

        XCTAssertEqual(try a.check(CloudTarget(remote: "store", path: "rushes/PEX/DAY09")), 0, "a folder the first copy makes")
        XCTAssertThrowsError(try a.check(CloudTarget(remote: "store", path: "nope/PEX"))) { e in
            XCTAssertTrue("\(e)".hasPrefix("There is no bucket “nope”"), "\(e)")
        }

        let write = try a.testWrite("store", type: "s3", folder: "rushes")
        XCTAssertEqual(write.verdict, .works, write.message)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("served/nope").path), "no bucket was created")
    }

    func testFTPRefusalsInPlainWords() throws {
        let port = try serve("ftp", ["--user", "tester", "--pass", "test-pass-1"])
        let a = try accounts()
        let ftp = CloudService.named("ftp")!
        for (name, v) in [("plain", ["pass": "test-pass-1"]), ("wrongpass", ["pass": "not-it"]),
                          ("implicit", ["pass": "test-pass-1", "ftp_security": "implicit"])] {
            let values = v.merging(["host": "127.0.0.1", "port": "\(port)", "user": "tester"]) { $1 }
            XCTAssertNil(try a.create(name: name, type: "ftp", parameters: ftp.parameters(values)))
        }
        XCTAssertEqual(try a.checkAccount("plain", type: "ftp").verdict, .works)
        XCTAssertEqual(try a.checkAccount("wrongpass", type: "ftp").message, "The FTP server refused the user name or password.")
        XCTAssertTrue(try a.checkAccount("implicit", type: "ftp").message.contains("not with encryption"))
    }

    // MARK: Local servers

    /// A port nothing listens on: the system's choice for port 0, released at once.
    func freePort() throws -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw XCTSkip("no socket") }
        defer { close(s) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                               sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, len) == 0 && getsockname(s, $0, &len) == 0 }
        }
        guard ok else { throw XCTSkip("no free port") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    /// Something holds the port on 127.0.0.1 (a listener): binding it fails. Instant, unlike a connect.
    func listening(_ port: Int) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(s) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: UInt16(port).bigEndian,
                               sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        return withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) != 0 }
        }
    }

    /// `rclone serve KIND` of the temporary "served" folder on 127.0.0.1, its cache and config in the
    /// temporary folder too. Returns its port once it listens.
    func serve(_ kind: String, _ extra: [String]) throws -> Int {
        let port = try freePort()
        let p = Process()
        p.executableURL = exe
        p.arguments = ["serve", kind, root.appendingPathComponent("served").path, "--addr", "127.0.0.1:\(port)",
                       "--config", root.appendingPathComponent("serve.conf").path, "--cache-dir", root.appendingPathComponent("cache").path] + extra
        p.environment = Rclone.environment(extra: [:])
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        servers.append(p)
        let deadline = Date().addingTimeInterval(15)
        while !listening(port) {
            guard Date() < deadline, p.isRunning else { throw XCTSkip("rclone serve \(kind) did not start") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return port
    }

    /// A port on 127.0.0.1 that accepts connections and never answers.
    func silentListener() throws -> Int {
        let port = try freePort()
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: UInt16(port).bigEndian,
                               sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok, listen(s, 16) == 0 else { close(s); throw XCTSkip("cannot listen") }
        sockets.append(s)
        return port
    }
}
