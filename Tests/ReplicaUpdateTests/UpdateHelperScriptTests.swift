// From AlphaShared 1.6.2 (Tests/CoreTests/UpdateHelperScriptTests.swift) and AlphaNote's update
// tests (security branch 2026-12-01), with the helper they test.
import XCTest
@testable import ReplicaUpdate

/// The bundle-swap helper takes paths as arguments, logs privately (security review 2026-12-01, L7),
/// re-checks the installed copy's signature, and relaunches an app whatever happens. Run end to end
/// here: the opener is a recorder, so nothing is launched.
final class UpdateHelperScriptTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("update-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let dir {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testScriptIsConstantAndPrivate() throws {
        XCTAssertFalse(UpdateHelperScript.text.contains("/tmp/"))
        XCTAssertTrue(UpdateHelperScript.text.contains(#"pid="$1"; dest="$2"; new="$3"; log="$4"; requirement="$5"; launch="${6:-/usr/bin/open}""#))
        let (script, log) = try UpdateHelperScript.prepare(in: dir)
        XCTAssertEqual(try mode(script), 0o700)
        XCTAssertEqual(try mode(log), 0o600)
        XCTAssertNotEqual(script.lastPathComponent, try UpdateHelperScript.prepare(in: dir).script.lastPathComponent)

        let syntax = Process()
        syntax.executableURL = URL(fileURLWithPath: "/bin/bash")
        syntax.arguments = ["-n", script.path]
        try syntax.run()
        syntax.waitUntilExit()
        XCTAssertEqual(syntax.terminationStatus, 0)

        let args = UpdateHelperScript.launchArguments(
            script: script, pid: 42, installed: URL(fileURLWithPath: "/Applications/A.app"),
            replacement: dir.appendingPathComponent("B.app"), log: log, requirement: #"identifier "x""#)
        XCTAssertEqual(Array(args.prefix(3)), ["-c", #"(/bin/bash "$0" "$@" </dev/null >/dev/null 2>&1 &)"#, script.path])
        XCTAssertEqual(Array(args.dropFirst(3)),
                       ["42", "/Applications/A.app", dir.appendingPathComponent("B.app").path, log.path,
                        #"identifier "x""#, "/usr/bin/open"])
    }

    func testHelperInstallsTheVerifiedBundleAndRelaunchesIt() throws {
        let (installed, update) = try makeInstalledAndUpdate(signUpdate: true)
        let run = try runHelper(installed: installed, update: update)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.opened, ["-n " + installed.path])
        XCTAssertEqual(try marker(of: installed), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path + ".old"))
        XCTAssertTrue(try String(contentsOf: run.log, encoding: .utf8).contains("done"))
    }

    func testHelperRelaunchesTheInstalledAppWhenItCannotBeMoved() throws {
        let (installed, update) = try makeInstalledAndUpdate(signUpdate: true)
        let folder = installed.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let run = try runHelper(installed: installed, update: update)
        XCTAssertNotEqual(run.status, 0)
        XCTAssertEqual(run.opened, ["-n " + installed.path], "the installed app is relaunched")
        XCTAssertEqual(try marker(of: installed), "old")
    }

    func testHelperRestoresAndRelaunchesTheOldAppWhenTheCopyFailsItsSignatureCheck() throws {
        let (installed, update) = try makeInstalledAndUpdate(signUpdate: false)
        let run = try runHelper(installed: installed, update: update)
        XCTAssertNotEqual(run.status, 0)
        XCTAssertEqual(run.opened, ["-n " + installed.path])
        XCTAssertEqual(try marker(of: installed), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path + ".old"))
    }

    func testAnInvalidPIDStillRelaunchesTheInstalledApp() throws {
        let (installed, update) = try makeInstalledAndUpdate(signUpdate: true)
        let run = try runHelper(installed: installed, update: update, pid: "12; touch PWNED")
        XCTAssertNotEqual(run.status, 0)
        XCTAssertEqual(run.opened, ["-n " + installed.path])
        XCTAssertEqual(try marker(of: installed), "old")
    }

    /// Paths that were shell syntax to the old script are just paths.
    func testHostilePathsAreJustPaths() throws {
        let installed = try makeBundle(in: dir.appendingPathComponent(#"Old"$(touch PWNED)""#), marker: "old")
        let update = try makeBundle(in: dir.appendingPathComponent("New $(touch PWNED2) `touch PWNED3`"), marker: "new")
        try codesignAdHoc(installed)
        try codesignAdHoc(update)
        let run = try runHelper(installed: installed, update: update)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(try marker(of: installed), "new")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("PWNED") }, "\(names)")
    }

    // MARK: - Install location

    func testInstallLocationAcceptsAWritableApplicationsFolder() {
        XCTAssertNil(UpdateInstallLocation.problem(bundlePath: "/Applications/AlphaReplica.app", isWritable: { _ in true }))
    }

    func testTranslocatedReadOnlyOrNonBundleLocationsFallBackToManualInstall() {
        XCTAssertEqual(UpdateInstallLocation.problem(
            bundlePath: "/private/var/folders/ab/xyz/T/AppTranslocation/1234-ABCD/d/AlphaReplica.app", isWritable: { _ in true }),
            .translocated)
        XCTAssertEqual(UpdateInstallLocation.problem(
            bundlePath: "/Applications/AlphaReplica.app", isWritable: { $0 != "/Applications" }),
            .notWritable(folder: "/Applications"))
        XCTAssertEqual(UpdateInstallLocation.problem(
            bundlePath: "/Applications/AlphaReplica.app", isWritable: { $0 != "/Applications/AlphaReplica.app" }),
            .notWritable(folder: "/Applications"))
        XCTAssertEqual(UpdateInstallLocation.problem(bundlePath: "/Users/x/dev/.build/debug", isWritable: { _ in true }), .notAnAppBundle)
        XCTAssertFalse(UpdateInstallLocation.Problem.translocated.message.isEmpty)
    }

    // MARK: - Helpers

    private static let identifier = "be.cobaltfilms.alphareplica"

    /// Two ad hoc AlphaReplica.app bundles, marked "old" (installed) and "new".
    private func makeInstalledAndUpdate(signUpdate: Bool) throws -> (URL, URL) {
        let installed = try makeBundle(in: dir.appendingPathComponent("Applications"), marker: "old")
        let update = try makeBundle(in: dir.appendingPathComponent("Download"), marker: "new")
        try codesignAdHoc(installed)
        if signUpdate { try codesignAdHoc(update) }
        return (installed, update)
    }

    /// AlphaReplica.app, minimal (Info.plist + a Mach-O executable), unsigned.
    private func makeBundle(in folder: URL, marker: String) throws -> URL {
        let app = folder.appendingPathComponent("AlphaReplica.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": Self.identifier, "CFBundleExecutable": "AlphaReplica",
                                    "CFBundleName": "AlphaReplica", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "9.9.9"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let executable = macOS.appendingPathComponent("AlphaReplica")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        let strip = Process()
        strip.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        strip.arguments = ["--remove-signature", executable.path]
        try strip.run()
        strip.waitUntilExit()
        try marker.write(to: resources.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        return app
    }

    /// Ad hoc ("-"): no key, no keychain.
    private func codesignAdHoc(_ bundle: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--force", "--sign", "-", bundle.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    private func marker(of bundle: URL) throws -> String {
        try String(contentsOf: bundle.appendingPathComponent("Contents/Resources/marker"), encoding: .utf8)
    }

    /// The real script (not detached), with a PID that has already exited and a recorder for `open`.
    private func runHelper(installed: URL, update: URL, pid: String? = nil) throws -> (status: Int32, opened: [String], log: URL) {
        let work = dir.appendingPathComponent("helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let (script, log) = try UpdateHelperScript.prepare(in: work)
        let record = work.appendingPathComponent("opened.txt")
        let opener = work.appendingPathComponent("opener.sh")
        try "#!/bin/bash\nprintf '%s\\n' \"$*\" >> \"$(dirname \"$0\")/opened.txt\"\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)

        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/bash")
        helper.arguments = [script.path, pid ?? String(finished.processIdentifier), installed.path, update.path, log.path,
                            "identifier \"\(Self.identifier)\"", opener.path]
        helper.currentDirectoryURL = dir
        try helper.run()
        helper.waitUntilExit()
        let opened = (try? String(contentsOf: record, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (helper.terminationStatus, opened, log)
    }
}
