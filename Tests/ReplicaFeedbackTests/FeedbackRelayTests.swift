import XCTest
@testable import ReplicaFeedback

/// Help › Report a Problem…, without the network: every POST that reached the relay would open a public
/// issue, so these tests build requests and read answers, and the transport is always a stand-in.
final class FeedbackRelayTests: XCTestCase {
    let diagnostics = "AlphaReplica 0.5.0 · macOS 15.2 · arm64"

    // MARK: The request

    func testTheRequestFollowsTheRelaysProtocol() throws {
        let report = FeedbackReport(kind: .bug, summary: "  Verify stops\n at 99 %  ", details: "Second destination is an SMB share.\n")
        let req = FeedbackRelay.request(for: report, appVersion: "0.5.0", diagnostics: diagnostics)
        XCTAssertEqual(req.url?.absoluteString, "https://feedback.cobaltfilms.be/api/feedback")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "the relay needs no token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: String])
        XCTAssertEqual(body, [
            "kind": "bug",
            "summary": "Verify stops at 99 %",
            "details": "Second destination is an SMB share.\n\n" + diagnostics,
            "app_version": "0.5.0",
            "product": "alphareplica",
        ])
    }

    func testAnIdeaIsSentAsAFeature() throws {
        let req = FeedbackRelay.request(for: FeedbackReport(kind: .feature, summary: "Idea"), appVersion: "1", diagnostics: diagnostics)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: String])
        XCTAssertEqual(body["kind"], "feature")
        XCTAssertEqual(body["details"], diagnostics, "no empty paragraph before the diagnostics")
    }

    /// Only the app's version, macOS's and the processor: nothing about the Mac's volumes, user or projects.
    func testDiagnosticsHoldNothingPrivate() {
        let d = FeedbackRelay.diagnostics(appVersion: "0.5.0",
                                          system: OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 1),
                                          architecture: "arm64")
        XCTAssertEqual(d, "AlphaReplica 0.5.0 · macOS 15.2.1 · arm64")
        let here = FeedbackRelay.diagnostics()
        XCTAssertFalse(here.contains("/"), here)
        XCTAssertFalse(here.contains(NSUserName()), here)
        XCTAssertFalse(here.contains(Host.current().localizedName ?? "\u{0}"), here)
    }

    // MARK: Cutting to the relay's limits

    func testTheSummaryIsCutTo200() {
        let report = FeedbackReport(summary: String(repeating: "a", count: 250))
        XCTAssertTrue(report.summaryIsCut)
        XCTAssertEqual(report.sentSummary.utf16.count, 200)
        XCTAssertFalse(FeedbackReport(summary: String(repeating: "a", count: 200)).summaryIsCut)
    }

    /// The relay counts like JavaScript (UTF-16): an emoji is two, and is never cut in half.
    func testCuttingNeverSplitsACharacter() {
        let s = String(repeating: "a", count: 199) + "🎞️" + "b"
        let cut = FeedbackReport.cut(s, to: 200)
        XCTAssertEqual(cut, String(repeating: "a", count: 199))
        XCTAssertEqual(FeedbackReport.cut("é", to: 1), "é")
        XCTAssertEqual(FeedbackReport.cut("abc", to: 0), "")
    }

    /// Details and diagnostics together stay within 8000: the operator's text gives way, never the diagnostics.
    func testTheDetailsLeaveRoomForTheDiagnostics() {
        let report = FeedbackReport(summary: "s", details: String(repeating: "x", count: 9000))
        XCTAssertTrue(report.detailsAreCut(diagnostics: diagnostics))
        let sent = report.sentDetails(diagnostics: diagnostics)
        XCTAssertEqual(sent.utf16.count, FeedbackReport.detailsLimit)
        XCTAssertTrue(sent.hasSuffix("\n\n" + diagnostics))
        XCTAssertFalse(FeedbackReport(details: "short").detailsAreCut(diagnostics: diagnostics))
    }

    func testTheLargestReportFitsTheRelaysBodyLimit() throws {
        let report = FeedbackReport(summary: String(repeating: "\"", count: 400), details: String(repeating: "\"", count: 9000))
        let req = FeedbackRelay.request(for: report, appVersion: "0.5.0", diagnostics: diagnostics)
        let text = try XCTUnwrap(String(data: XCTUnwrap(req.httpBody), encoding: .utf8))
        XCTAssertLessThanOrEqual(text.utf16.count, 32 * 1024)
    }

    // MARK: The answer

    func testAFiledReportOpensItsIssue() {
        let data = Data(#"{"ok":true,"url":"https://github.com/cobaltfilms/AlphaReplica/issues/12","number":12}"#.utf8)
        XCTAssertEqual(FeedbackRelay.outcome(status: 200, data: data),
                       .filed(issue: URL(string: "https://github.com/cobaltfilms/AlphaReplica/issues/12")))
    }

    /// Only an https page on github.com is ever opened from the relay's answer.
    func testNothingButAGitHubPageIsOpened() {
        for url in ["https://example.com/x", "http://github.com/cobaltfilms/AlphaReplica/issues/1",
                    "https://github.com.example.com/x", "https://evil.com/github.com", "https://user@github.com/x",
                    "https://github.com:8443/x", "file:///Applications", "javascript:alert(1)", "github.com/x", ""] {
            let data = Data(#"{"ok":true,"url":"\#(url)"}"#.utf8)
            XCTAssertNil(FeedbackRelay.issueURL(in: data), url)
            XCTAssertEqual(FeedbackRelay.outcome(status: 200, data: data), .filed(issue: nil), url)
        }
        for body in [#"{"ok":true}"#, #"{"url":12}"#, "not json", "[]"] {
            XCTAssertNil(FeedbackRelay.issueURL(in: Data(body.utf8)), body)
        }
        XCTAssertNil(FeedbackRelay.issueURL(in: nil))
        XCTAssertNotNil(FeedbackRelay.issueURL(in: Data(#"{"url":"https://GitHub.com/cobaltfilms/AlphaReplica/issues/3"}"#.utf8)))
    }

    func testEachRefusalIsNamed() {
        XCTAssertEqual(FeedbackRelay.outcome(status: 422, data: nil), .failed(.empty))
        XCTAssertEqual(FeedbackRelay.outcome(status: 413, data: nil), .failed(.tooLarge))
        XCTAssertEqual(FeedbackRelay.outcome(status: 429, data: nil), .failed(.tooMany))
        XCTAssertEqual(FeedbackRelay.outcome(status: 502, data: nil), .failed(.gitHubUnreachable))
        XCTAssertEqual(FeedbackRelay.outcome(status: 500, data: nil), .failed(.other(status: 500)))
        XCTAssertEqual(FeedbackRelay.outcome(status: nil, data: nil), .failed(.unreachable))
        /// An error status with a URL in it opens nothing.
        let data = Data(#"{"url":"https://github.com/cobaltfilms/AlphaReplica/issues/1"}"#.utf8)
        XCTAssertEqual(FeedbackRelay.outcome(status: 429, data: data), .failed(.tooMany))
    }

    // MARK: Sending, through a stand-in

    func testSendGoesThroughTheTransportOnce() async throws {
        let seen = Recorder()
        let outcome = await FeedbackRelay.send(FeedbackReport(summary: "Crash"), appVersion: "0.5.0", diagnostics: diagnostics) { req in
            await seen.add(req)
            return (200, Data(#"{"ok":true,"url":"https://github.com/cobaltfilms/AlphaReplica/issues/4","number":4}"#.utf8))
        }
        XCTAssertEqual(outcome, .filed(issue: URL(string: "https://github.com/cobaltfilms/AlphaReplica/issues/4")))
        let requests = await seen.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testAnEmptyReportIsNotSent() async {
        let outcome = await FeedbackRelay.send(FeedbackReport(summary: "  \n", details: " "), diagnostics: diagnostics) { _ in
            XCTFail("an empty report must not be sent"); return (200, nil)
        }
        XCTAssertEqual(outcome, .failed(.empty))
    }

    /// The real transport refuses to run under tests: a slip would open a public issue.
    func testTheNetworkTransportRefusesUnderTests() async {
        let req = FeedbackRelay.request(for: FeedbackReport(summary: "must never be sent"), appVersion: "0", diagnostics: diagnostics)
        let (status, data) = await FeedbackRelay.network(req)
        XCTAssertNil(status); XCTAssertNil(data)
    }

    // MARK: When the relay fails

    func testThePrefilledIssueIsOnAlphaReplicasGitHub() throws {
        let report = FeedbackReport(kind: .bug, summary: "Eject & retry", details: "Line one\nLine two")
        let (url, cut) = FeedbackRelay.prefilledIssue(for: report, diagnostics: diagnostics)
        XCTAssertFalse(cut)
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "https"); XCTAssertEqual(parts.host, "github.com")
        XCTAssertEqual(parts.path, "/cobaltfilms/AlphaReplica/issues/new")
        let items = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["title"], "[Bug] Eject & retry")
        XCTAssertEqual(items["body"], "Line one\nLine two\n\n" + diagnostics)
        XCTAssertEqual(items["labels"], "bug")
        XCTAssertFalse(url.absoluteString.contains("alpha-sub.com"))
    }

    func testALongReportIsCutInTheAddressAndSaysSo() {
        let report = FeedbackReport(summary: "s", details: String(repeating: "y", count: 7000))
        let (url, cut) = FeedbackRelay.prefilledIssue(for: report, diagnostics: diagnostics)
        XCTAssertTrue(cut)
        XCTAssertLessThan(url.absoluteString.utf8.count, 8192)
    }

    func testTheClipboardTextIsTheWholeReport() {
        let report = FeedbackReport(kind: .feature, summary: "Idea", details: "More")
        XCTAssertEqual(report.plainText(diagnostics: diagnostics), "[Feature] Idea\n\nMore\n\n" + diagnostics)
    }
}

private actor Recorder {
    var requests: [URLRequest] = []
    func add(_ r: URLRequest) { requests.append(r) }
}
