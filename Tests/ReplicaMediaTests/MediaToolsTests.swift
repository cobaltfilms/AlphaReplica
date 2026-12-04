import XCTest
@testable import ReplicaMedia

/// Installing vendor tools and plugins (Settings › RAW tools). Everything happens in temporary
/// folders; the real Tools and Plugins folders and the Trash are never touched.
final class MediaToolsTests: XCTestCase {
    var tmp: URL!
    var tools: URL { tmp.appendingPathComponent("Tools", isDirectory: true) }
    var plugins: URL { tmp.appendingPathComponent("Plugins", isDirectory: true) }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("media-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    let arriSigned = MediaTools.Signature(valid: true, developerID: true, teamID: "34E6756YB7",
                                          signer: "Developer ID Application: Arnold & Richter Cine Technik GmbH & Co. Betriebs KG (34E6756YB7)")
    let otherSigned = MediaTools.Signature(valid: true, developerID: true, teamID: "AAAAAAAAAA", signer: "Developer ID Application: Someone Else (AAAAAAAAAA)")

    /// art-cmd_1.1.1_macos_universal/{bin/art-cmd, lib/libX.dylib, doc/…} like ARRI's download.
    @discardableResult
    func fakeARTPackage(in dir: URL, version: String = "1.1.1", name: String = "art-cmd_1.1.1_macos_universal") throws -> URL {
        let pkg = dir.appendingPathComponent(name, isDirectory: true)
        for sub in ["bin", "lib", "doc"] { try FileManager.default.createDirectory(at: pkg.appendingPathComponent(sub), withIntermediateDirectories: true) }
        let exe = pkg.appendingPathComponent("bin/art-cmd")
        try "#!/bin/sh\necho 'artcmd: \(version)'\necho '|-> artlib: 1.1.0'\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try Data("lib".utf8).write(to: pkg.appendingPathComponent("lib/libArriImageSdk.dylib"))
        try Data("manual".utf8).write(to: pkg.appendingPathComponent("doc/manual.pdf"))
        return pkg
    }

    @discardableResult
    func install(_ source: URL, signature: @escaping (URL) -> MediaTools.Signature) throws -> MediaTools.Installed {
        try MediaTools.install(from: source, toolsFolder: tools, pluginFolder: plugins, checkSignature: signature,
                               discard: { try? FileManager.default.removeItem(at: $0) })
    }

    func message(_ block: () throws -> Any) -> String {
        do { _ = try block(); return "" } catch { return "\(error)" }
    }

    func testVersionLine() {
        XCTAssertEqual(MediaTools.parseVersion("artcmd: 1.1.1\n|-> artlib: 1.1.0\n"), "1.1.1")
        XCTAssertEqual(MediaTools.parseVersion("2.4\n"), "2.4")
        XCTAssertNil(MediaTools.parseVersion(""))
    }

    func testSignerOrganisation() {
        XCTAssertEqual(arriSigned.organisation, "Arnold & Richter Cine Technik GmbH & Co. Betriebs KG")
    }

    func testFindsTheExecutableNotALink() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        XCTAssertEqual(MediaTools.find("art-cmd", in: tmp)?.resolvingSymlinksInPath().path,
                       pkg.appendingPathComponent("bin/art-cmd").resolvingSymlinksInPath().path)
        let other = tmp.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("art-cmd"), withDestinationURL: URL(fileURLWithPath: "/bin/ls"))
        XCTAssertNil(MediaTools.find("art-cmd", in: other))
    }

    func testInstallsFromAFolder() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("Downloads"))
        let done = try install(pkg, signature: { _ in self.arriSigned })
        XCTAssertEqual(done.kind, .tool(id: "art-cmd"))
        XCTAssertEqual(done.version, "1.1.1")
        let exe = tools.appendingPathComponent("art-cmd/bin/art-cmd")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: exe.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tools.appendingPathComponent("art-cmd/lib/libArriImageSdk.dylib").path))
        XCTAssertEqual(MediaTools.installedExecutable(MediaTools.arri, in: tools)?.path, exe.path)
        // What the user downloaded stays where it was.
        XCTAssertTrue(FileManager.default.fileExists(atPath: pkg.appendingPathComponent("bin/art-cmd").path))
    }

    /// A library the tool loads that another maker signed is refused, wherever it sits in the package.
    func testRefusesALibraryFromAnotherSigner() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        let lib = pkg.appendingPathComponent("lib/libArriImageSdk.dylib")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1]).write(to: lib)
        let why = message { try self.install(pkg, signature: { $0.lastPathComponent == "libArriImageSdk.dylib" ? self.otherSigned : self.arriSigned }) }
        XCTAssertTrue(why.contains("lib/libArriImageSdk.dylib"), why)
        XCTAssertTrue(why.contains("Someone Else"), why)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tools.appendingPathComponent("art-cmd").path))
        XCTAssertNoThrow(try install(pkg, signature: { _ in self.arriSigned }))
    }

    func testRefusesALinkLeavingThePackage() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        try FileManager.default.createSymbolicLink(at: pkg.appendingPathComponent("lib/libX.dylib"), withDestinationURL: URL(fileURLWithPath: "/usr/lib/libz.dylib"))
        XCTAssertTrue(message { try self.install(pkg, signature: { _ in self.arriSigned }) }.contains("points outside"))
    }

    /// A download is quarantined; the installed copy is not, once every file passed (a quarantined
    /// library is refused at load on a Mac that cannot check it online).
    func testInstalledCopyLeavesQuarantine() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        let flag = "0081;6b127b77;Chrome;"
        for rel in ["", "bin/art-cmd", "lib/libArriImageSdk.dylib"] {
            XCTAssertEqual(setxattr(pkg.appendingPathComponent(rel).path, "com.apple.quarantine", flag, flag.utf8.count, 0, 0), 0)
        }
        try install(pkg, signature: { _ in self.arriSigned })
        for rel in ["", "bin/art-cmd", "lib/libArriImageSdk.dylib"] {
            XCTAssertLessThan(getxattr(tools.appendingPathComponent("art-cmd").appendingPathComponent(rel).path, "com.apple.quarantine", nil, 0, 0, 0), 0, rel)
        }
        // What the user downloaded keeps it.
        XCTAssertGreaterThan(getxattr(pkg.appendingPathComponent("bin/art-cmd").path, "com.apple.quarantine", nil, 0, 0, 0), 0)
    }

    func testLongErrorKeepsItsEnd() {
        let line = "dyld: Library not loaded: @rpath/lib.dylib Reason: tried: '" + String(repeating: "x", count: 500) + "' (code signature not valid for use in process: library load disallowed by system policy)"
        let short = MediaTools.lastLine(Data(line.utf8))
        XCTAssertTrue(short.hasSuffix("disallowed by system policy)"))
        XCTAssertLessThan(short.count, 420)
    }

    func testMachODetection() throws {
        let d = tmp.appendingPathComponent("m", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]).write(to: d.appendingPathComponent("fat"))
        try Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52]).write(to: d.appendingPathComponent("Java.class"))
        try Data("#!/bin/sh\n".utf8).write(to: d.appendingPathComponent("script"))
        XCTAssertEqual(MediaTools.machOFiles(in: d).map(\.lastPathComponent), ["fat"])
        XCTAssertEqual(MediaTools.machOFiles(in: URL(fileURLWithPath: "/bin")).isEmpty, false)
    }

    func testRefusesAnotherSignerAndKeepsTheInstalledCopy() throws {
        try install(try fakeARTPackage(in: tmp.appendingPathComponent("good")), signature: { _ in self.arriSigned })
        let bad = try fakeARTPackage(in: tmp.appendingPathComponent("bad"), version: "6.6.6")
        let why = message { try self.install(bad, signature: { _ in self.otherSigned }) }
        XCTAssertTrue(why.contains("not signed by ARRI"), why)
        XCTAssertTrue(why.contains("Someone Else"), why)
        let unsigned = message { try self.install(bad, signature: { _ in MediaTools.Signature() }) }
        XCTAssertTrue(unsigned.contains("missing or broken"), unsigned)
        XCTAssertEqual(MediaTools.version(of: tools.appendingPathComponent("art-cmd/bin/art-cmd")), "1.1.1")
    }

    func testTheCopyIsCheckedAgain() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        // Good where it was downloaded, not once copied: nothing is installed.
        let why = message { try self.install(pkg, signature: { $0.path.contains("/staged-") ? self.otherSigned : self.arriSigned }) }
        XCTAssertTrue(why.contains("The copy of art-cmd was not installed"), why)
        XCTAssertNil(MediaTools.installedExecutable(MediaTools.arri, in: tools))
    }

    func testAToolThatDoesNotStartIsNotInstalled() throws {
        let pkg = try fakeARTPackage(in: tmp.appendingPathComponent("dl"))
        try "#!/bin/sh\necho 'dyld: Library not loaded' >&2\nexit 6\n".write(to: pkg.appendingPathComponent("bin/art-cmd"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pkg.appendingPathComponent("bin/art-cmd").path)
        let why = message { try self.install(pkg, signature: { _ in self.arriSigned }) }
        XCTAssertTrue(why.contains("did not start on this Mac: dyld: Library not loaded"), why)
        XCTAssertNil(MediaTools.installedExecutable(MediaTools.arri, in: tools))
    }

    func testInstallsFromAZipAndATarball() throws {
        let src = tmp.appendingPathComponent("src", isDirectory: true)
        let pkg = try fakeARTPackage(in: src)
        let zip = tmp.appendingPathComponent("art-cmd.zip")
        XCTAssertEqual(MediaTools.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", pkg.path, zip.path]), 0)
        XCTAssertEqual(try install(zip, signature: { _ in self.arriSigned }).version, "1.1.1")

        try FileManager.default.removeItem(at: tools)
        let tgz = tmp.appendingPathComponent("art-cmd.tar.gz")
        XCTAssertEqual(MediaTools.run("/usr/bin/tar", ["-czf", tgz.path, "-C", src.path, pkg.lastPathComponent]), 0)
        XCTAssertEqual(try install(tgz, signature: { _ in self.arriSigned }).version, "1.1.1")
        XCTAssertNotNil(MediaTools.installedExecutable(MediaTools.arri, in: tools))
    }

    func testInstallsFromADiskImage() throws {
        let src = tmp.appendingPathComponent("src", isDirectory: true)
        try fakeARTPackage(in: src)
        let dmg = tmp.appendingPathComponent("art-cmd.dmg")
        try makeImage(of: src, at: dmg)
        XCTAssertEqual(try install(dmg, signature: { _ in self.arriSigned }).version, "1.1.1")
        XCTAssertNotNil(MediaTools.installedExecutable(MediaTools.arri, in: tools))
        XCTAssertFalse(mounted().contains("replica-install-"), "the download's disk image is ejected")
    }

    /// The download is mounted with `diskutil image` (hdiutil is deprecated) and always ejected, even
    /// when something still holds a file open on it.
    func testABusyDiskImageIsStillEjected() throws {
        let src = tmp.appendingPathComponent("busy-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: src.appendingPathComponent("held.txt"))
        let dmg = tmp.appendingPathComponent("busy.dmg"), mnt = tmp.appendingPathComponent("busy-mnt", isDirectory: true)
        try makeImage(of: src, at: dmg)
        try FileManager.default.createDirectory(at: mnt, withIntermediateDirectories: true)
        let attached = try DiskImage.attachReadOnly(dmg, at: mnt)
        XCTAssertNotNil(attached.device)
        XCTAssertTrue(mounted().contains(mnt.lastPathComponent))
        let held = try FileHandle(forReadingFrom: mnt.appendingPathComponent("held.txt"))
        DiskImage.detach(attached)
        try? held.close()
        XCTAssertFalse(mounted().contains(mnt.lastPathComponent), "a busy image is forced off")
        if let d = attached.device {
            XCTAssertNotEqual(MediaTools.run("/usr/sbin/diskutil", ["info", d]), 0, "\(d) is detached, not only unmounted")
        }
    }

    func testWholeDeviceIsReadFromAttachOutput() {
        let out = """
        some warning on stderr
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>system-entities</key><array>
        <dict><key>dev-entry</key><string>disk11s1</string></dict>
        <dict><key>dev-entry</key><string>disk11</string></dict>
        <dict><key>dev-entry</key><string>disk12s1</string><key>mount-point</key><string>/tmp/x</string></dict>
        </array></dict></plist>
        """
        XCTAssertEqual(DiskImage.wholeDevice(in: Data(out.utf8)), "disk11")
        XCTAssertNil(DiskImage.wholeDevice(in: Data("diskutil: no plist".utf8)))
    }

    func makeImage(of folder: URL, at dmg: URL) throws {
        guard MediaTools.run("/usr/sbin/diskutil", ["image", "create", "from", "--format", "UDZO", "--volumeName", "ART", folder.path, dmg.path]) == 0 else {
            throw XCTSkip("diskutil cannot create a disk image here")
        }
    }

    func mounted() -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount"); p.standardOutput = out
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func testACopyInThePluginsFolderIsFoundThenMovedOut() throws {
        let stray = try fakeARTPackage(in: plugins)
        XCTAssertEqual(MediaTools.strays(in: plugins).map(\.tool.id), ["art-cmd"])
        try install(stray, signature: { _ in self.arriSigned })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertTrue(MediaTools.strays(in: plugins).isEmpty)
        XCTAssertNotNil(MediaTools.installedExecutable(MediaTools.arri, in: tools))
    }

    func testInstallsAPlugin() throws {
        let dir = tmp.appendingPathComponent("dl/my-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{ "id": "dng", "name": "CinemaDNG", "extensions": ["dng"], "executable": "dng-replica", "protocol": 1 }"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\nexit 1\n".write(to: dir.appendingPathComponent("dng-replica"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("dng-replica").path)
        let done = try install(dir, signature: { _ in MediaTools.Signature() })
        XCTAssertEqual(done.kind, .plugin(id: "dng"))
        XCTAssertEqual(ExternalPlugin.scan(plugins).plugins.map(\.id), ["dng"])
        try MediaTools.removePlugin(id: "../Tools", from: plugins)   // not a plain name: nothing happens
        XCTAssertTrue(FileManager.default.fileExists(atPath: plugins.appendingPathComponent("dng").path))
    }

    func testRefusesABadPlugin() throws {
        let dir = tmp.appendingPathComponent("dl/bad", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{ "id": "../escape", "name": "Bad", "extensions": ["x"], "executable": "x", "protocol": 1 }"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(message { try self.install(dir, signature: { _ in MediaTools.Signature() }) }.contains("must be a plain name"))
        try #"{ "id": "linked", "name": "Linked", "extensions": ["x"], "executable": "x", "protocol": 1 }"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("x"), withDestinationURL: URL(fileURLWithPath: "/bin/ls"))
        XCTAssertTrue(message { try self.install(dir, signature: { _ in MediaTools.Signature() }) }.contains("is a link"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plugins.appendingPathComponent("linked").path))
    }

    func testSaysWhatItCannotInstall() throws {
        let pkg = tmp.appendingPathComponent("REDCINE-X PRO.pkg")
        try Data("x".utf8).write(to: pkg)
        XCTAssertTrue(message { try self.install(pkg, signature: { _ in self.arriSigned }) }.contains("is an installer"))
        let txt = tmp.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: txt)
        XCTAssertTrue(message { try self.install(txt, signature: { _ in self.arriSigned }) }.contains("none of these"))
        let empty = tmp.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertTrue(message { try self.install(empty, signature: { _ in self.arriSigned }) }.contains("Nothing AlphaReplica can install"))
    }

    /// With ALPHAREPLICA_ART_CMD_DMG set to ARRI's real download: its real signature, mounted and run.
    func testRealARRIDownload() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHAREPLICA_ART_CMD_DMG"] else {
            throw XCTSkip("set ALPHAREPLICA_ART_CMD_DMG to ARRI's art-cmd .dmg")
        }
        let done = try MediaTools.install(from: URL(fileURLWithPath: path), toolsFolder: tools, pluginFolder: plugins,
                                          discard: { try? FileManager.default.removeItem(at: $0) })
        XCTAssertEqual(done.signature.teamID, "34E6756YB7")
        XCTAssertNotNil(done.version)
        XCTAssertEqual(MediaTools.signature(of: done.location).teamID, "34E6756YB7")
    }
}

extension MediaTools {
    /// Exit status of a system tool, for building test archives.
    static func run(_ path: String, _ args: [String]) -> Int32 { Tool.run(URL(fileURLWithPath: path), args, timeout: 120).0 }
}
