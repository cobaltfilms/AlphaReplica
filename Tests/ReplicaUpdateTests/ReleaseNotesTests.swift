import XCTest
@testable import ReplicaUpdate

/// Release notes: the link rule (AlphaShared's ReleaseNotesTextTests), the Markdown blocks, and which
/// versions Help › Release Notes… and the update window show, in which order — from a releases-API
/// answer kept as a fixture (`Fixtures/releases.json`: a draft, another product's tag, an untagged beta,
/// an empty body, versions out of order).
final class ReleaseNotesTextTests: XCTestCase {

    private func links(_ markdown: String) -> [String] {
        ReleaseNotesText.inline(markdown).runs.compactMap { $0.link?.absoluteString }
    }

    private func text(_ markdown: String) -> String {
        String(ReleaseNotesText.inline(markdown).characters)
    }

    func testAnHTTPSLinkStaysALink() {
        XCTAssertEqual(links("See the [release page](https://github.com/cobaltfilms/AlphaReplica/releases)."),
                       ["https://github.com/cobaltfilms/AlphaReplica/releases"])
        XCTAssertEqual(links("<https://github.com/cobaltfilms/AlphaReplica>"), ["https://github.com/cobaltfilms/AlphaReplica"])
        XCTAssertEqual(links("[x](HTTPS://Example.org/a)"), ["HTTPS://Example.org/a"])
    }

    func testEveryOtherLinkIsOnlyItsText() {
        for target in ["file:///System/Applications/Utilities/Terminal.app",
                       "smb://guest:@files.example.org/share",
                       "afp://files.example.org/share",
                       "vnc://desk.example.org",
                       "ssh://root@host.example.org",
                       "shortcuts://run-shortcut?name=x",
                       "x-apple.systempreferences:com.apple.preference.security",
                       "javascript:alert(1)",
                       "data:text/html,x",
                       "mailto:someone@example.org",
                       "http://example.org/AlphaReplica.zip",
                       "https://user:pw@example.org/a",
                       "https://github.com@example.org/a",
                       "https:///no-host",
                       "//example.org/a",
                       "relative/path"] {
            let markdown = "- **Fixed** a thing. [What\u{2019}s new](\(target)) and `code`."
            XCTAssertEqual(links(markdown), [], target)
            XCTAssertEqual(text(markdown), "- Fixed a thing. What\u{2019}s new and code.", target)
        }
    }

    func testOneRefusedLinkDoesNotTakeTheOthersWithIt() {
        XCTAssertEqual(links("[a](https://example.org/a) [b](file:///b) [c](https://example.org/c)"),
                       ["https://example.org/a", "https://example.org/c"])
    }

    func testAllowsLink() {
        XCTAssertTrue(ReleaseNotesText.allowsLink(URL(string: "https://github.com/cobaltfilms/AlphaReplica")!))
        XCTAssertFalse(ReleaseNotesText.allowsLink(URL(string: "https://a:b@github.com/x")!))
        XCTAssertFalse(ReleaseNotesText.allowsLink(URL(string: "https://me@github.com/x")!))
        XCTAssertFalse(ReleaseNotesText.allowsLink(URL(string: "http://github.com/x")!))
        XCTAssertFalse(ReleaseNotesText.allowsLink(URL(string: "file:///etc/hosts")!))
    }

    func testEmphasisAndCodeSurvive() {
        let rendered = ReleaseNotesText.inline("**bold** and `code` and [gone](smb://x/y)")
        XCTAssertEqual(String(rendered.characters), "bold and code and gone")
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }

    func testTextThatIsNotMarkdownIsShownAsItIs() {
        XCTAssertEqual(text("plain <b>text</b> & more"), "plain <b>text</b> & more")
        XCTAssertEqual(text(""), "")
    }

    func testBlocks() {
        let blocks = ReleaseNotesText.blocks("\n\n## New\n- one\n  - nested\n* two\n\n\n1. first\n---\nPlain **text**.\n2.5 is a number\n\n")
        XCTAssertEqual(blocks, [
            .heading(level: 2, "New"), .bullet(indent: 0, "one"), .bullet(indent: 1, "nested"), .bullet(indent: 0, "two"),
            .blank, .numbered(marker: "1.", "first"), .rule, .paragraph("Plain **text**."), .paragraph("2.5 is a number"),
        ])
        XCTAssertEqual(ReleaseNotesText.blocks(""), [])
        XCTAssertEqual(ReleaseNotesText.blocks(". not a list"), [.paragraph(". not a list")])
    }

    func testTheVersionHeadingIsDroppedSectionsStay() {
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("\n## AlphaReplica 0.2.1\n\n- fix", product: "AlphaReplica"), "- fix")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("# alphareplica\n- fix", product: "AlphaReplica"), "- fix")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("## Fixes\n- fix", product: "AlphaReplica"), "## Fixes\n- fix")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("#### AlphaReplica 1\n- x", product: "AlphaReplica"), "#### AlphaReplica 1\n- x")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("## AlphaReplicas everywhere", product: "AlphaReplica"), "## AlphaReplicas everywhere")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("**Bold** first", product: "AlphaReplica"), "**Bold** first")
        XCTAssertEqual(ReleaseNotesText.droppingVersionHeading("  \n", product: "AlphaReplica"), "")
    }
}

final class ReleaseNotesCatalogTests: XCTestCase {
    private let feed = UpdateFeed.alphaReplica

    private func fixture() throws -> [UpdateFeed.Release] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "releases", withExtension: "json", subdirectory: "Fixtures"))
        return try feed.ownReleases(fromReleasesJSON: Data(contentsOf: url))
    }

    private func offer(_ version: String, notes: String? = "appcast notes") -> UpdateInfo {
        UpdateInfo(version: version, build: version, notes: notes,
                   url: "https://github.com/cobaltfilms/AlphaReplica/releases/download/v\(version)/AlphaReplica-\(version).zip")
    }

    func testTheFixtureParsesWithoutDraftsOrOtherProducts() throws {
        let releases = try fixture()
        XCTAssertEqual(releases.map(\.tag), ["v0.10.0", "v0.10.0b1", "v0.8.0", "v0.9.1", "v0.9.1b2", "V0.9.0"])
        XCTAssertEqual(releases.map(\.version), ["0.10.0", "0.10.0b1", "0.8.0", "0.9.1", "0.9.1b2", "0.9.0"])
        XCTAssertEqual(releases[0].date, "2026-12-20")
        XCTAssertEqual(releases[0].notes, "## AlphaReplica 0.10.0\n\n- Two drives at once")
        XCTAssertEqual(releases[1].title, "v0.10.0b1", "an empty name falls back to the tag")
        XCTAssertEqual(releases[5].title, "V0.9.0")
        XCTAssertTrue(releases[1].prerelease)
        XCTAssertFalse(releases[4].prerelease, "GitHub's flag as it was set")
    }

    func testRateLimitAnswerIsAnError() {
        XCTAssertThrowsError(try feed.ownReleases(fromReleasesJSON: Data(#"{"message":"API rate limit exceeded"}"#.utf8)))
        XCTAssertThrowsError(try feed.ownReleases(fromReleasesJSON: Data("<html>".utf8)))
    }

    func testPrereleaseVersions() {
        XCTAssertTrue(ReleaseNotesCatalog.isPrerelease(version: "0.3.0b1"))
        XCTAssertTrue(ReleaseNotesCatalog.isPrerelease(version: "1.0.0-rc.1"))
        XCTAssertFalse(ReleaseNotesCatalog.isPrerelease(version: "0.10.0"))
        XCTAssertFalse(ReleaseNotesCatalog.isPrerelease(version: ""))
    }

    func testAllOnStableIsNewestFirstWithoutBetas() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.9.1")
        XCTAssertEqual(all.map(\.version), ["0.10.0", "0.9.1", "0.9.0", "0.8.0"], "by version, 0.10 after 0.9; untagged beta out too")
    }

    func testAllOnBetaKeepsBetasFlagged() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: true, running: "0.9.1")
        XCTAssertEqual(all.map(\.version), ["0.10.0", "0.10.0b1", "0.9.1", "0.9.1b2", "0.9.0", "0.8.0"])
        XCTAssertEqual(all.filter(\.prerelease).map(\.version), ["0.10.0b1", "0.9.1b2"],
                       "a b-version is a beta even without GitHub's pre-release box")
    }

    func testTheRunningBetaIsListedOnStable() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.10.0b1")
        XCTAssertEqual(all.map(\.version), ["0.10.0", "0.10.0b1", "0.9.1", "0.9.0", "0.8.0"])
    }

    func testAppcastsAddWhatGitHubDoesNotListYetAndFillEmptyNotes() throws {
        let all = ReleaseNotesCatalog.all(
            releases: try fixture(),
            appcasts: [(offer("0.10.1", notes: "  - just published \n"), false), (offer("0.11.0b1"), true), (offer("0.8.0", notes: "from the appcast"), false)],
            product: "AlphaReplica", includeBetas: false, running: "0.9.1")
        XCTAssertEqual(all.map(\.version), ["0.10.1", "0.10.0", "0.9.1", "0.9.0", "0.8.0"], "the beta appcast stays out on stable")
        XCTAssertEqual(all[0].id, "v0.10.1")
        XCTAssertEqual(all[0].title, "AlphaReplica 0.10.1")
        XCTAssertEqual(all[0].body, "- just published")
        XCTAssertEqual(all[0].date, "")
        XCTAssertEqual(all.last?.body, "from the appcast")
        XCTAssertEqual(all.last?.date, "2026-12-01", "GitHub's entry is kept, only its empty notes are filled")
    }

    func testOfflineIsTheAppcastsAlone() {
        let all = ReleaseNotesCatalog.all(releases: [], appcasts: [(offer("0.2.9"), false), (offer("0.3.0b1"), true)],
                                          product: "AlphaReplica", includeBetas: true, running: "0.2.8")
        XCTAssertEqual(all.map(\.version), ["0.3.0b1", "0.2.9"])
        XCTAssertEqual(all.map(\.prerelease), [true, false])
    }

    // MARK: The update window

    func testEverySkippedVersionUpToTheOffer() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.8.0")
        let since = ReleaseNotesCatalog.since(running: "0.8.0", offered: offer("0.10.0"), from: all,
                                              includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.10.0", "0.9.1", "0.9.0"], "not the running one, nor betas on stable")
        XCTAssertEqual(since[0].body, "## AlphaReplica 0.10.0\n\n- Two drives at once", "GitHub's notes win over the appcast's")
    }

    func testNothingNewerThanTheOffer() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.8.0")
        let since = ReleaseNotesCatalog.since(running: "0.8.0", offered: offer("0.9.1"), from: all,
                                              includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.9.1", "0.9.0"], "0.10.0 is published but not what is offered")
    }

    func testBetaChannelSeesTheBetasInBetween() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: true, running: "0.9.1")
        let since = ReleaseNotesCatalog.since(running: "0.9.1", offered: offer("0.10.0"), from: all,
                                              includeBetas: true, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.10.0", "0.10.0b1"])
    }

    func testAnOfferedBetaIsShownOnStableToo() throws {
        // A channel switch back and forth may offer a beta; it is what will be installed, so its notes show.
        let since = ReleaseNotesCatalog.since(running: "0.9.1", offered: offer("0.10.0b1"),
                                              from: ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                                                            includeBetas: true, running: "0.9.1"),
                                              includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.10.0b1"])
        XCTAssertTrue(since[0].prerelease)
    }

    func testOfflineFallsBackToTheAppcastsNotes() {
        let since = ReleaseNotesCatalog.since(running: "0.8.0", offered: offer("0.10.0", notes: "## AlphaReplica 0.10.0\n- feed notes"),
                                              from: [], includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since, [ReleaseNote(id: "v0.10.0", version: "0.10.0", title: "AlphaReplica 0.10.0",
                                           body: "## AlphaReplica 0.10.0\n- feed notes", date: "", prerelease: false)])
    }

    func testAnOfferGitHubDoesNotListYetIsAddedOnTop() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.9.1")
        let since = ReleaseNotesCatalog.since(running: "0.9.1", offered: offer("0.10.1"), from: all,
                                              includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.10.1", "0.10.0"])
        XCTAssertEqual(since[0].body, "appcast notes")
    }

    func testAChannelSwitchToAnOlderBuildShowsItsNotesOnly() throws {
        let all = ReleaseNotesCatalog.all(releases: try fixture(), appcasts: [], product: "AlphaReplica",
                                          includeBetas: false, running: "0.10.0b1")
        let since = ReleaseNotesCatalog.since(running: "0.10.0b1", offered: offer("0.9.1"), from: all,
                                              includeBetas: false, product: "AlphaReplica")
        XCTAssertEqual(since.map(\.version), ["0.9.1"])
        XCTAssertTrue(since[0].body.hasPrefix("- Fix:"))
    }
}
