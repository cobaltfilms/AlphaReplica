import XCTest
@testable import ReplicaUpdate

/// The check, against appcasts in local files (no network): what is offered, what is not, and that
/// an automatic check stays silent when there is nothing to say.
@MainActor
final class UpdateManagerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("update-manager-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { if let dir { try? FileManager.default.removeItem(at: dir) } }

    private func feed(stable: String = "appcast.json") -> UpdateFeed {
        UpdateFeed(product: "AlphaReplica", stableAppcast: dir.appendingPathComponent(stable),
                   betaAppcast: dir.appendingPathComponent("appcast-beta.json"), releaseNotesRepository: nil,
                   releaseTagPrefixes: ["v"], downloadPrefix: URL(string: "https://github.com/cobaltfilms/AlphaReplica/releases/download/")!)
    }

    private func write(_ json: String, _ name: String = "appcast.json") throws {
        try Data(json.utf8).write(to: dir.appendingPathComponent(name))
    }

    private func settle(_ m: UpdateManager) async {
        for _ in 0..<200 {
            if m.phase != .checking { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testANewerVersionIsOfferedAndShown() async throws {
        try write(###"{"version":"0.2.0","build":"0.2.0","notes":"## AlphaReplica 0.2.0\n- Cloud","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.2.0/AlphaReplica-0.2.0.zip","minimumSystemVersion":"14.0"}"###)
        let m = UpdateManager(feed: feed(), currentVersion: "0.1.0", defaults: nil)
        m.check(userInitiated: false)
        await settle(m)
        guard case .available(let info) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertEqual(info.version, "0.2.0")
        XCTAssertTrue(m.showingSheet, "an update found by the automatic check is shown")
        XCTAssertNotNil(m.lastChecked)
    }

    func testTheSameVersionIsUpToDateAndSilent() async throws {
        try write(#"{"version":"0.2.0","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.2.0/AlphaReplica-0.2.0.zip"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.2.0", defaults: nil)
        m.check(userInitiated: false)
        await settle(m)
        XCTAssertEqual(m.phase, .upToDate)
        XCTAssertFalse(m.showingSheet)
    }

    func testABuildForANewerMacOSIsNotOffered() async throws {
        try write(#"{"version":"9.0.0","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v9.0.0/AlphaReplica-9.0.0.zip","minimumSystemVersion":"99.0"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.1.0", defaults: nil)
        m.check(userInitiated: false)
        await settle(m)
        XCTAssertEqual(m.phase, .upToDate)
        m.check(userInitiated: true)
        await settle(m)
        guard case .failed(let why) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertTrue(why.contains("macOS 99.0"), why)
    }

    func testAnAutomaticCheckThatFailsSaysNothing() async throws {
        let m = UpdateManager(feed: feed(stable: "missing.json"), currentVersion: "0.1.0", defaults: nil)
        m.check(userInitiated: false)
        await settle(m)
        XCTAssertEqual(m.phase, .idle)
        XCTAssertFalse(m.showingSheet)
        m.check(userInitiated: true)
        await settle(m)
        guard case .failed = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertTrue(m.showingSheet)
    }

    func testTheBetaChannelReadsItsOwnAppcast() async throws {
        try write(#"{"version":"0.2.0","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.2.0/AlphaReplica-0.2.0.zip"}"#)
        try write(#"{"version":"0.3.0b1","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.3.0b1/AlphaReplica-0.3.0b1.zip"}"#, "appcast-beta.json")
        let m = UpdateManager(feed: feed(), currentVersion: "0.2.0", defaults: nil)
        m.switchChannel(to: .beta)
        await settle(m)
        guard case .available(let info) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertEqual(info.version, "0.3.0b1")
    }

    func testAnUpdateIsNeverInstalledWhileCopiesRun() async throws {
        let m = UpdateManager(feed: feed(), currentVersion: "0.1.0", defaults: nil)
        m.installBlocker = { "Copies are running" }
        m.downloadAndInstall(UpdateInfo(version: "0.2.0", url: "https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.2.0/AlphaReplica-0.2.0.zip"))
        XCTAssertEqual(m.phase, .failed("Copies are running"))
    }

    func testAnUpdateHostedElsewhereIsNotDownloaded() {
        let m = UpdateManager(feed: feed(), currentVersion: "0.1.0", defaults: nil)
        m.downloadAndInstall(UpdateInfo(version: "0.2.0", url: "https://example.com/AlphaReplica-0.2.0.zip"))
        guard case .failed(let why) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertTrue(why.contains("not hosted"), why)
    }
}
