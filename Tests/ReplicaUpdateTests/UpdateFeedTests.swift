// From AlphaShared 1.6.2 (Tests/CoreTests), with the updater it tests.
import XCTest
@testable import ReplicaUpdate

/// The update feed is public GitHub, read anonymously (2026-12-01). It used to
/// be a private Gitea repository read with a token compiled into every
/// release; these pin where each product's feed is, which releases are whose,
/// and the only places a download may come from or be redirected to.
final class UpdateFeedTests: XCTestCase {

    // MARK: Where the built-in feeds are

    func testAlphaSubFeedIsPublicGitHub() {
        let feed = UpdateFeed.alphaSub
        XCTAssertEqual(feed.stableAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaSub/main/appcast.json")
        XCTAssertEqual(feed.betaAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaSub/main/appcast-beta.json")
        XCTAssertEqual(feed.releasesAPI?.absoluteString,
                       "https://api.github.com/repos/cobaltfilms/AlphaSub/releases?per_page=100")
        XCTAssertEqual(feed.downloadPrefix.absoluteString,
                       "https://github.com/cobaltfilms/AlphaSub/releases/download/")
        XCTAssertEqual(feed.releasesPage.absoluteString, "https://github.com/cobaltfilms/AlphaSub/releases")
    }

    func testAlphaDCPFeedSharesTheRepositoryWithItsOwnAppcasts() {
        let feed = UpdateFeed.alphaDCP
        XCTAssertEqual(feed.stableAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaSub/main/appcast-dcp.json")
        XCTAssertEqual(feed.betaAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaSub/main/appcast-dcp-beta.json")
        XCTAssertEqual(feed.releasesAPI, UpdateFeed.alphaSub.releasesAPI)
        XCTAssertEqual(feed.downloadPrefix, UpdateFeed.alphaSub.downloadPrefix)
    }

    func testNoBuiltInFeedReachesGitea() {
        for feed in [UpdateFeed.alphaSub, .alphaDCP] {
            let urls = [feed.stableAppcast, feed.betaAppcast, feed.downloadPrefix, feed.releasesPage]
                + [feed.releasesAPI].compactMap { $0 }
            for url in urls {
                XCTAssertEqual(url.scheme, "https", url.absoluteString)
                XCTAssertFalse(url.host!.hasSuffix("cobaltfilms.be"), url.absoluteString)
            }
            XCTAssertFalse(feed.allowsRedirect(to: URL(string: "https://git.example.org/someone/AlphaSub")))
        }
    }

    func testAlphaReplicaFeedIsItsOwnPublicRepository() {
        let feed = UpdateFeed.alphaReplica
        XCTAssertEqual(feed.stableAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaReplica/main/appcast.json")
        XCTAssertEqual(feed.betaAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaReplica/main/appcast-beta.json")
        XCTAssertEqual(feed.downloadPrefix.absoluteString, "https://github.com/cobaltfilms/AlphaReplica/releases/download/")
        XCTAssertEqual(feed.releasesPage.absoluteString, "https://github.com/cobaltfilms/AlphaReplica/releases")
        XCTAssertTrue(feed.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.2.0/AlphaReplica-0.2.0.zip")))
        // Another product's release, even in the same organisation, is not AlphaReplica's.
        XCTAssertFalse(feed.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip")))
        XCTAssertEqual(feed.version(ofReleaseTag: "v0.2.0"), "0.2.0")
    }

    func testEachChannelHasItsAppcast() {
        XCTAssertEqual(UpdateFeed.alphaDCP.appcast(for: .stable), UpdateFeed.alphaDCP.stableAppcast)
        XCTAssertEqual(UpdateFeed.alphaDCP.appcast(for: .beta), UpdateFeed.alphaDCP.betaAppcast)
    }

    // MARK: Whose release is it

    func testReleaseTagsBelongToTheirProduct() {
        let sub = UpdateFeed.alphaSub, dcp = UpdateFeed.alphaDCP
        XCTAssertEqual(sub.version(ofReleaseTag: "v1.8.2"), "1.8.2")
        XCTAssertEqual(sub.version(ofReleaseTag: "v1.7.0b19"), "1.7.0b19")
        XCTAssertEqual(sub.version(ofReleaseTag: "V1.0.0"), "1.0.0")
        XCTAssertEqual(dcp.version(ofReleaseTag: "alphadcp-v1.6.1"), "1.6.1")
        XCTAssertEqual(dcp.version(ofReleaseTag: "dcp-v1.0.0"), "1.0.0")
        XCTAssertEqual(dcp.version(ofReleaseTag: "AlphaDCP-v1.0.0b1"), "1.0.0b1")

        // Releases in the same repository that are nobody's notes, or the
        // other product's.
        for tag in ["alphadcp-v1.6.1", "dcp-v1.0.0", "vendor-asdcplib-20260906", "dictionaries-v1",
                    "model-canary-qwen-2.5b-mlx", "v", "version-2", "vx1", ""] {
            XCTAssertNil(sub.version(ofReleaseTag: tag), tag)
        }
        for tag in ["v1.8.2", "alphadcp-", "alphadcp-vnext", "vendor-asdcplib-20260906", "dictionaries-v1"] {
            XCTAssertNil(dcp.version(ofReleaseTag: tag), tag)
        }
    }

    /// The shape GitHub's releases API answers with (trimmed), mixing both
    /// products, a vendor release, a draft and a release with no name.
    private let releasesJSON = Data("""
    [
      {"tag_name": "v1.8.2", "name": "AlphaSUB 1.8.2", "body": "  ## Notes\\n- fixed  \\n",
       "published_at": "2026-12-01T17:11:37Z", "draft": false, "prerelease": false,
       "assets": [{"browser_download_url": "https://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip"}]},
      {"tag_name": "alphadcp-v1.6.1", "name": "AlphaDCP 1.6.1", "body": "DCP notes",
       "published_at": "2026-12-01T10:54:39Z", "draft": false, "prerelease": false},
      {"tag_name": "v1.7.0b19", "name": null, "body": null,
       "published_at": "2026-11-13T20:54:55Z", "draft": false, "prerelease": true},
      {"tag_name": "v1.9.0", "name": "", "body": "unpublished", "published_at": null,
       "draft": true, "prerelease": false},
      {"tag_name": "vendor-asdcplib-20260906", "name": "asdcplib", "body": "",
       "published_at": "2026-09-06T00:00:00Z", "draft": false, "prerelease": false},
      {"tag_name": "dictionaries-v1", "name": "Dictionaries", "body": "",
       "published_at": "2026-09-01T00:00:00Z", "draft": false, "prerelease": false}
    ]
    """.utf8)

    func testOwnReleasesFromTheReleasesAPI() throws {
        let sub = try UpdateFeed.alphaSub.ownReleases(fromReleasesJSON: releasesJSON)
        XCTAssertEqual(sub, [
            .init(tag: "v1.8.2", version: "1.8.2", title: "AlphaSUB 1.8.2", notes: "## Notes\n- fixed",
                  date: "2026-12-01", prerelease: false),
            .init(tag: "v1.7.0b19", version: "1.7.0b19", title: "v1.7.0b19", notes: "",
                  date: "2026-11-13", prerelease: true),
        ])
        let dcp = try UpdateFeed.alphaDCP.ownReleases(fromReleasesJSON: releasesJSON)
        XCTAssertEqual(dcp.map(\.tag), ["alphadcp-v1.6.1"])
        XCTAssertEqual(dcp.first?.version, "1.6.1")
    }

    func testAnAnswerThatIsNotAListIsAnError() {
        // GitHub's rate-limit answer is an object, not a list.
        let limited = Data(#"{"message": "API rate limit exceeded"}"#.utf8)
        XCTAssertThrowsError(try UpdateFeed.alphaSub.ownReleases(fromReleasesJSON: limited))
    }

    // MARK: Where a download may come from

    func testEveryPublishedAppcastDownloadIsAccepted() {
        // The URLs the four appcasts carried when the feed moved to GitHub.
        XCTAssertTrue(UpdateFeed.alphaSub.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip")))
        XCTAssertTrue(UpdateFeed.alphaDCP.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaSub/releases/download/alphadcp-v1.6.1/AlphaDCP-1.6.1.zip")))
        XCTAssertTrue(UpdateFeed.alphaSub.allowsDownload(URL(string:
            "https://GitHub.com:443/CobaltFilms/alphasub/releases/download/v1.8.2/AlphaSub-1.8.2.zip")))
    }

    func testDownloadsFromAnywhereElseAreRefused() {
        let refused = [
            "http://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip",
            "https://git.example.org/someone/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip",
            "https://github.com/cobaltfilms/AlphaSubX/releases/download/v1/AlphaSub.zip",
            "https://github.com/someone/AlphaSub/releases/download/v1/AlphaSub.zip",
            "https://github.com/cobaltfilms/AlphaSub/archive/refs/tags/v1.zip",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/",
            "https://github.com/cobaltfilms/AlphaSub/releases/download",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/",
            "https://github.com/cobaltfilms/AlphaSub/releases/download//AlphaSub.zip",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/../../../someone/x/releases/download/v1/a.zip",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/%2e%2e/%2e%2e/x.zip",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1%2F..%2F..%2Fx/a.zip",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1/a.zip?redirect=https://evil.example",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1/a.zip#x",
            "https://user@github.com/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://github.com@evil.example/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://github.com:8443/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://github.com.evil.example/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://evil.example/github.com/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://objects.githubusercontent.com/github-production-release-asset-2e65be/1",
            "file:///cobaltfilms/AlphaSub/releases/download/v1/a.zip",
        ]
        for s in refused {
            XCTAssertFalse(UpdateFeed.alphaSub.allowsDownload(URL(string: s)), s)
        }
        XCTAssertFalse(UpdateFeed.alphaSub.allowsDownload(nil))
    }

    // MARK: Where a request may be redirected

    func testRedirectsGoToGitHubOverHTTPSOnly() {
        let feed = UpdateFeed.alphaSub
        let allowed = [
            "https://objects.githubusercontent.com/github-production-release-asset-2e65be/1?X-Amz-Signature=x",
            "https://release-assets.githubusercontent.com/github-production-release-asset/1?sp=r&sig=x",
            "https://raw.githubusercontent.com/cobaltfilms/AlphaSub/main/appcast.json",
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1/a.zip",
            "https://api.github.com/repositories/1/releases?per_page=100",
        ]
        let refused = [
            "http://objects.githubusercontent.com/github-production-release-asset-2e65be/1",
            "https://githubusercontent.com.evil.example/x",
            "https://evilgithubusercontent.com/x",
            "https://notgithub.com/x",
            "https://evil.example/x",
            "https://user:pw@github.com/x",
            "https://github.com:8443/x",
            "https://git.example.org/someone/AlphaSub/raw/branch/main/appcast.json",
            "http://192.0.2.10:3443/x",
        ]
        for s in allowed { XCTAssertTrue(feed.allowsRedirect(to: URL(string: s)), s) }
        for s in refused { XCTAssertFalse(feed.allowsRedirect(to: URL(string: s)), s) }
        XCTAssertFalse(feed.allowsRedirect(to: nil))
    }

    // MARK: Another app's feed

    func testAThirdAppDescribesItsOwnFeed() {
        let feed = UpdateFeed.gitHub(product: "AlphaReplica", repository: "cobaltfilms/AlphaReplica")
        XCTAssertEqual(feed.stableAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaReplica/main/appcast.json")
        XCTAssertEqual(feed.betaAppcast.absoluteString,
                       "https://raw.githubusercontent.com/cobaltfilms/AlphaReplica/main/appcast-beta.json")
        XCTAssertEqual(feed.releasesAPI?.absoluteString,
                       "https://api.github.com/repos/cobaltfilms/AlphaReplica/releases?per_page=100")
        XCTAssertEqual(feed.version(ofReleaseTag: "v0.3.0"), "0.3.0")
        XCTAssertTrue(feed.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.3.0/AlphaReplica-0.3.0.zip")))
        // Its updater cannot be pointed at another product's zips.
        XCTAssertFalse(feed.allowsDownload(URL(string:
            "https://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip")))
    }

    func testAFeedOffGitHub() {
        let feed = UpdateFeed(product: "Example",
                              stableAppcast: URL(string: "https://updates.example.org/stable.json")!,
                              betaAppcast: URL(string: "https://updates.example.org/beta.json")!,
                              releaseNotesRepository: nil,
                              releaseTagPrefixes: ["v"],
                              downloadPrefix: URL(string: "https://updates.example.org/zips/")!,
                              redirectHosts: ["cdn.example.org"])
        XCTAssertNil(feed.releasesAPI)
        XCTAssertEqual(feed.releasesPage, feed.downloadPrefix)
        XCTAssertTrue(feed.allowsDownload(URL(string: "https://updates.example.org/zips/Example-1.0.zip")))
        XCTAssertFalse(feed.allowsDownload(URL(string: "https://updates.example.org/other/Example-1.0.zip")))
        XCTAssertTrue(feed.allowsRedirect(to: URL(string: "https://eu.cdn.example.org/Example-1.0.zip")))
        XCTAssertFalse(feed.allowsRedirect(to: URL(string: "https://github.com/x")))
    }

    func testAnHTTPDownloadPrefixAcceptsNothing() {
        var feed = UpdateFeed.alphaSub
        feed.downloadPrefix = URL(string: "http://github.com/cobaltfilms/AlphaSub/releases/download/")!
        XCTAssertFalse(feed.allowsDownload(URL(string:
            "http://github.com/cobaltfilms/AlphaSub/releases/download/v1.8.2/AlphaSub-1.8.2.zip")))
    }

    // MARK: No credential, anywhere in the updater

    /// The token is revoked and must not come back: no updater source sends an
    /// Authorization header or names the old feed host.
    func testTheUpdaterSourcesCarryNoCredential() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ReplicaUpdate")
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains("Authorization"), file)
            XCTAssertFalse(text.contains("accessToken"), file)
            XCTAssertFalse(text.contains("git.cobaltfilms.be"), file)
        }
    }
}

/// The SUB and DCP feeds as AlphaShared defines them: the tests above, kept as reviewed, exercise
/// the same rules through them.
extension UpdateFeed {
    static let alphaSub = gitHub(product: "AlphaSUB", repository: "cobaltfilms/AlphaSub")
    static let alphaDCP = gitHub(product: "AlphaDCP", repository: "cobaltfilms/AlphaSub",
                                 stableAppcast: "appcast-dcp.json", betaAppcast: "appcast-dcp-beta.json",
                                 releaseTagPrefixes: ["alphadcp-v", "dcp-v"])
}
