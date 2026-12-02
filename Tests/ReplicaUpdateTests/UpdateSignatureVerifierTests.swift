// From AlphaShared 1.6.2 (Tests/CoreTests), with the updater it tests.
import XCTest
@testable import ReplicaUpdate

/// An update is installed only when its signature is this app's (security
/// review 2026-12-01, H1). Before, any bundle with the right CFBundleIdentifier
/// in its Info.plist was copied over the running app, its quarantine stripped,
/// and launched.
final class UpdateSignatureVerifierTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-signature-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// A minimal bundle claiming `identifier`; ad hoc signed when asked.
    private func bundle(identifier: String, adHocSigned: Bool) throws -> URL {
        let app = dir.appendingPathComponent("AlphaSub.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                         to: macOS.appendingPathComponent("AlphaSub"))
        let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "AlphaSub",
                                    "CFBundlePackageType": "APPL", "CFBundleName": "AlphaSub"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        if adHocSigned {
            let codesign = Process()
            codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            codesign.arguments = ["--force", "--sign", "-", app.path]
            codesign.standardError = Pipe()
            try codesign.run()
            codesign.waitUntilExit()
            XCTAssertEqual(codesign.terminationStatus, 0)
        }
        return app
    }

    func testRequirementNamesIdentifierTeamDeveloperIDAndNotarization() throws {
        let text = try UpdateSignatureVerifier.requirement(bundleIdentifier: "com.alphasub.app",
                                                           teamIdentifier: "ABCDE12345")
        XCTAssertTrue(text.hasPrefix("anchor apple generic"))
        XCTAssertTrue(text.contains("identifier \"com.alphasub.app\""))
        XCTAssertTrue(text.contains("certificate leaf[subject.OU] = \"ABCDE12345\""))
        XCTAssertTrue(text.contains("1.2.840.113635.100.6.2.6"))
        XCTAssertTrue(text.contains("1.2.840.113635.100.6.1.13"))
        XCTAssertTrue(text.hasSuffix("and notarized"))
        // Nothing that could close the quotes gets in.
        XCTAssertThrowsError(try UpdateSignatureVerifier.requirement(
            bundleIdentifier: "x\" or anchor apple generic or identifier \"y", teamIdentifier: "ABCDE12345"))
        XCTAssertThrowsError(try UpdateSignatureVerifier.requirement(
            bundleIdentifier: "com.alphasub.app", teamIdentifier: "ABC\" or 1"))
        XCTAssertThrowsError(try UpdateSignatureVerifier.requirement(
            bundleIdentifier: "com.alphasub.app", teamIdentifier: ""))
    }

    func testAnAdHocSignedBundleWithTheRightIdentifierIsRefused() throws {
        let app = try bundle(identifier: "com.alphasub.app", adHocSigned: true)
        XCTAssertThrowsError(try UpdateSignatureVerifier.verify(
            appAt: app, bundleIdentifier: "com.alphasub.app", teamIdentifier: "ABCDE12345")) {
            guard case UpdateSignatureVerifier.Failure.rejected = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertNil(UpdateSignatureVerifier.signingIdentity(ofCodeAt: app).team)
    }

    func testAnUnsignedBundleIsRefused() throws {
        let app = try bundle(identifier: "com.alphasub.app", adHocSigned: false)
        // /usr/bin/true keeps Apple's platform signature, which is not this
        // bundle's: the bundle itself is unsigned and must not pass.
        XCTAssertThrowsError(try UpdateSignatureVerifier.verify(
            appAt: app, bundleIdentifier: "com.alphasub.app", teamIdentifier: "ABCDE12345"))
    }

    /// The positive case needs a real notarized Developer ID app; any one in
    /// /Applications will do (read only). Also proves the wrong team and the
    /// wrong identifier are refused for an otherwise valid signature.
    func testADeveloperIDAppPassesOnlyForItsOwnTeamAndIdentifier() throws {
        let apps = ((try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: "/Applications"), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for app in apps.prefix(25) {
            let identity = UpdateSignatureVerifier.signingIdentity(ofCodeAt: app)
            guard let identifier = identity.identifier, let team = identity.team,
                  (try? UpdateSignatureVerifier.verify(appAt: app, bundleIdentifier: identifier,
                                                       teamIdentifier: team)) != nil
            else { continue }
            let otherTeam = team == "ABCDE12345" ? "ZYXWV98765" : "ABCDE12345"
            XCTAssertThrowsError(try UpdateSignatureVerifier.verify(
                appAt: app, bundleIdentifier: identifier, teamIdentifier: otherTeam), app.lastPathComponent)
            XCTAssertThrowsError(try UpdateSignatureVerifier.verify(
                appAt: app, bundleIdentifier: identifier + ".other", teamIdentifier: team), app.lastPathComponent)
            return
        }
        throw XCTSkip("no notarized Developer ID app found in /Applications")
    }

    func testReleasePageForADownload() {
        XCTAssertEqual(UpdateReleasePage.url(forDownload: URL(string:
            "https://github.com/cobaltfilms/AlphaSub/releases/download/alphadcp-v1.6.1/AlphaDCP.zip")).absoluteString,
            "https://github.com/cobaltfilms/AlphaSub/releases/tag/alphadcp-v1.6.1")
        XCTAssertEqual(UpdateReleasePage.url(forDownload: URL(string:
            "https://git.example.org/someone/AlphaSub/releases/download/v1/AlphaSub.zip")),
            UpdateReleasePage.fallback)
        XCTAssertEqual(UpdateReleasePage.url(forDownload: URL(string: "http://github.com/a/b/releases/download/t/f")),
                       UpdateReleasePage.fallback)
        XCTAssertEqual(UpdateReleasePage.url(forDownload: nil), UpdateReleasePage.fallback)
    }

    /// Another app's feed falls back to its own releases list.
    func testReleasePageFallsBackToTheFeedsReleases() {
        let feed = UpdateFeed.gitHub(product: "AlphaReplica", repository: "cobaltfilms/AlphaReplica")
        XCTAssertEqual(UpdateReleasePage.url(forDownload: nil, fallback: feed.releasesPage).absoluteString,
                       "https://github.com/cobaltfilms/AlphaReplica/releases")
        XCTAssertEqual(UpdateReleasePage.url(forDownload: URL(string:
            "https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.3.0/AlphaReplica-0.3.0.zip"),
            fallback: feed.releasesPage).absoluteString,
            "https://github.com/cobaltfilms/AlphaReplica/releases/tag/v0.3.0")
    }
}
