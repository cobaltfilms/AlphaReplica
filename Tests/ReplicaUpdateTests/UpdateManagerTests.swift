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

    // MARK: Release notes (a releases-API answer and appcasts in local files; no network)

    private func useReleasesFixture(_ m: UpdateManager) throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "releases", withExtension: "json", subdirectory: "Fixtures"))
        let copy = dir.appendingPathComponent("releases.json")
        try FileManager.default.copyItem(at: fixture, to: copy)
        m.releasesAPI = copy
    }

    private func settleNotes(_ m: UpdateManager) async {
        for _ in 0..<300 {
            if m.offeredNotes != nil { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testRequestsArePlainAndAnonymous() {
        let m = UpdateManager(feed: .alphaReplica, currentVersion: "0.2.7", defaults: nil)
        XCTAssertEqual(m.releasesAPI?.absoluteString, "https://api.github.com/repos/cobaltfilms/AlphaReplica/releases?per_page=100")
        let req = m.plainRequest(m.releasesAPI!, timeout: 15)
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertNil(req.httpBody)
        XCTAssertEqual(req.timeoutInterval, 15)
        XCTAssertEqual(req.allHTTPHeaderFields, ["User-Agent": "AlphaReplica/0.2.7"], "nothing but a generic User-Agent")
        XCTAssertNil(req.url?.user)
    }

    func testAllReleaseNotesFromGitHubAndTheAppcast() async throws {
        try write(#"{"version":"0.10.1","notes":"- not on GitHub yet","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.10.1/AlphaReplica-0.10.1.zip"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.9.1", defaults: nil)
        try useReleasesFixture(m)
        let load = await m.fetchAllReleaseNotes()
        XCTAssertTrue(load.fromGitHub)
        XCTAssertEqual(load.notes.map(\.version), ["0.10.1", "0.10.0", "0.9.1", "0.9.0", "0.8.0"])
    }

    func testAllReleaseNotesOnTheBetaChannel() async throws {
        try write(#"{"version":"0.11.0b1","notes":"- beta","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.11.0b1/AlphaReplica-0.11.0b1.zip"}"#, "appcast-beta.json")
        let m = UpdateManager(feed: feed(), currentVersion: "0.9.1", defaults: nil)
        m.channel = .beta
        try useReleasesFixture(m)
        let load = await m.fetchAllReleaseNotes()
        XCTAssertEqual(load.notes.map(\.version), ["0.11.0b1", "0.10.0", "0.10.0b1", "0.9.1", "0.9.1b2", "0.9.0", "0.8.0"])
    }

    func testUnreachableGitHubFallsBackToTheAppcast() async throws {
        try write(#"{"version":"0.10.0","notes":"- from the feed","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.10.0/AlphaReplica-0.10.0.zip"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.9.1", defaults: nil)
        m.releasesAPI = dir.appendingPathComponent("missing.json")
        let load = await m.fetchAllReleaseNotes()
        XCTAssertFalse(load.fromGitHub)
        XCTAssertEqual(load.notes.map(\.body), ["- from the feed"])
        // Not a list (GitHub's rate-limit answer): the same.
        try write(#"{"message":"API rate limit exceeded"}"#, "limited.json")
        m.releasesAPI = dir.appendingPathComponent("limited.json")
        let limited = await m.fetchAllReleaseNotes()
        XCTAssertFalse(limited.fromGitHub)
        XCTAssertEqual(limited.notes.map(\.version), ["0.10.0"])
    }

    func testAnOfferBringsTheNotesOfEverySkippedVersion() async throws {
        try write(#"{"version":"0.10.0","notes":"- appcast copy","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.10.0/AlphaReplica-0.10.0.zip"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.8.0", defaults: nil)
        try useReleasesFixture(m)
        m.check(userInitiated: false)
        await settle(m)
        await settleNotes(m)
        let load = try XCTUnwrap(m.offeredNotes)
        XCTAssertTrue(load.fromGitHub)
        XCTAssertEqual(load.notes.map(\.version), ["0.10.0", "0.9.1", "0.9.0"])
        // Leaving the offer drops them.
        m.phase = .upToDate
        XCTAssertNil(m.offeredNotes)
    }

    func testAnOfferWithoutGitHubShowsTheAppcastsNotes() async throws {
        try write(#"{"version":"0.10.0","notes":"- appcast copy","url":"https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.10.0/AlphaReplica-0.10.0.zip"}"#)
        let m = UpdateManager(feed: feed(), currentVersion: "0.8.0", defaults: nil)
        m.releasesAPI = nil
        m.check(userInitiated: true)
        await settle(m)
        await settleNotes(m)
        let load = try XCTUnwrap(m.offeredNotes)
        XCTAssertFalse(load.fromGitHub)
        XCTAssertEqual(load.notes.map(\.body), ["- appcast copy"])
    }
}
