// From AlphaShared 1.6.2 (Tests/CoreTests), with the updater it tests.
import XCTest
@testable import ReplicaUpdate

/// An update never takes the app backwards (review of the H1 fix, 2026-12-01).
///
/// The signature requirement is satisfied by every release the team ever
/// notarized, so an appcast naming the genuine AlphaSUB 1.8.2 zip as "9.9.9"
/// passed it — and 1.8.2 installs whatever it is served next.
final class UpdateVersionGateTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func app(shortVersion: String?) throws -> URL {
        let app = dir.appendingPathComponent("AlphaSub-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": "com.alphasub.app"]
        if let shortVersion { plist["CFBundleShortVersionString"] = shortVersion }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    private func refusal(bundle: String?, offered: String, running: String,
                         acrossChannels: Bool = false) -> UpdateVersionGate.Refusal? {
        do {
            try UpdateVersionGate.check(bundleVersion: bundle, offered: offered, running: running,
                                        acrossChannels: acrossChannels)
            return nil
        } catch {
            return error as? UpdateVersionGate.Refusal
        }
    }

    /// The attack: the appcast says 9.9.9, the zip is the real 1.8.2.
    func testAnOldReleaseOfferedUnderANewerNumberIsRefused() throws {
        let old = try app(shortVersion: "1.8.2")
        XCTAssertEqual(UpdateVersionGate.version(ofAppAt: old), "1.8.2")
        XCTAssertEqual(refusal(bundle: UpdateVersionGate.version(ofAppAt: old),
                               offered: "9.9.9", running: "1.8.3"),
                       .olderThanOffered(bundle: "1.8.2", offered: "9.9.9"))
        // The same build again, and a prerelease of the running version.
        XCTAssertEqual(refusal(bundle: "1.8.3", offered: "1.8.3", running: "1.8.3"),
                       .notNewer(bundle: "1.8.3", running: "1.8.3"))
        XCTAssertEqual(refusal(bundle: "1.9.0b3", offered: "1.9.0b3", running: "1.9.0"),
                       .notNewer(bundle: "1.9.0b3", running: "1.9.0"))
        XCTAssertEqual(refusal(bundle: "1.9.0b3", offered: "1.9.0", running: "1.8.2"),
                       .olderThanOffered(bundle: "1.9.0b3", offered: "1.9.0"))
    }

    func testABundleWithoutAVersionIsRefused() throws {
        XCTAssertNil(UpdateVersionGate.version(ofAppAt: try app(shortVersion: nil)))
        XCTAssertNil(UpdateVersionGate.version(ofAppAt: try app(shortVersion: "  ")))
        XCTAssertNil(UpdateVersionGate.version(ofAppAt: dir.appendingPathComponent("Missing.app")))
        XCTAssertEqual(refusal(bundle: nil, offered: "1.8.3", running: "1.8.2"), .unreadableVersion)
        XCTAssertEqual(refusal(bundle: "", offered: "1.8.3", running: "1.8.2", acrossChannels: true),
                       .unreadableVersion)
    }

    /// Every release so far has shipped with the appcast's version in its
    /// Info.plist: those updates must go on installing.
    func testRealUpdatesAreAccepted() {
        for (running, offered) in [("1.8.2", "1.8.3"), ("1.8.2", "1.9.0b3"), ("1.9.0b3", "1.9.0b4"),
                                   ("1.9.0b3", "1.9.0"), ("1.7.0b19", "1.7.0"), ("1.6.1", "1.10.0"),
                                   ("0", "1.0.0")] {
            XCTAssertNil(refusal(bundle: offered, offered: offered, running: running),
                         "\(running) → \(offered)")
        }
        // A bundle newer than the appcast said (a re-cut zip) is still an update.
        XCTAssertNil(refusal(bundle: "1.8.4", offered: "1.8.3", running: "1.8.2"))
    }

    /// Switching channels installs the other channel's build even when it is
    /// not newer — but still the build that was offered, never an older one.
    func testAChannelSwitchMayGoSidewaysOrBackButNotBelowWhatWasOffered() {
        XCTAssertNil(refusal(bundle: "1.8.2", offered: "1.8.2", running: "1.9.0b3", acrossChannels: true))
        XCTAssertNil(refusal(bundle: "1.0.1b1", offered: "1.0.1b1", running: "1.0.1", acrossChannels: true))
        XCTAssertEqual(refusal(bundle: "1.8.2", offered: "1.9.0", running: "1.9.0b3", acrossChannels: true),
                       .olderThanOffered(bundle: "1.8.2", offered: "1.9.0"))
        // The same offers on a routine check are refused.
        XCTAssertEqual(refusal(bundle: "1.8.2", offered: "1.8.2", running: "1.9.0b3"),
                       .notNewer(bundle: "1.8.2", running: "1.9.0b3"))
        XCTAssertEqual(refusal(bundle: "1.0.1b1", offered: "1.0.1b1", running: "1.0.1"),
                       .notNewer(bundle: "1.0.1b1", running: "1.0.1"))
    }

    /// A channel switch is held to nothing but the version that was shown, so
    /// that version is the bundle's own, to the letter (review of the public
    /// feed, 2026-12-01). The comparison reads numbers: " 9.9.9" and "v9.9.9"
    /// count as 0, "９.1.8.2" and "99999999999999999999.1.8.2" as 1.8.2 —
    /// none "newer" than the genuine 1.8.2 zip, which was installed over
    /// 1.9.0 under a label that read as an update.
    func testAChannelSwitchInstallsExactlyTheVersionThatWasShown() {
        for label in [" 9.9.9", "v9.9.9", "９.1.8.2", "٩.٩.٩", "99999999999999999999.1.8.2",
                      "1.8.2 ", "1.8.2.0", "0", ""] {
            XCTAssertEqual(refusal(bundle: "1.8.2", offered: label, running: "1.9.0", acrossChannels: true),
                           .notAsOffered(bundle: "1.8.2", offered: label), label.debugDescription)
        }
        // A re-cut zip newer than its appcast is an update on a routine check
        // (testRealUpdatesAreAccepted), not what a channel switch named.
        XCTAssertEqual(refusal(bundle: "1.8.4", offered: "1.8.3", running: "1.9.0b3", acrossChannels: true),
                       .notAsOffered(bundle: "1.8.4", offered: "1.8.3"))
        // Routine checks never needed it: whatever the label, the bundle is
        // strictly newer than the running app or it is refused.
        for label in [" 9.9.9", "v9.9.9", "９.1.8.2"] {
            XCTAssertEqual(refusal(bundle: "1.8.2", offered: label, running: "1.9.0"),
                           .notNewer(bundle: "1.8.2", running: "1.9.0"), label.debugDescription)
        }
    }
}
